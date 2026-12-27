import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'media_download_backend.dart';
import 'media_download_result.dart';

typedef DownloadAvailableBytesProvider =
    Future<int?> Function(Directory directory);

const int downloadStorageHeadroomBytes = 64 * 1024 * 1024;
const MethodChannel _storageChannel = MethodChannel('app.anime.anime/storage');

/// A response to Range can start a new file (200), continue a short
/// prefix (206), or confirm a complete partial (416). Decide once, before
/// replacing any bytes. Never interpret a continuation as a new file header.
class DownloadPrefix {
  static const _signature = '#EXTM3U';
  static final _limit = 128 + _signature.length;
  final bytes = <int>[];

  Future<void> load(File file, int length) async {
    final end = length.clamp(0, _limit).toInt();
    await for (final chunk in file.openRead(0, end)) {
      bytes.addAll(chunk);
    }
  }

  String get _text => utf8.decode(bytes, allowMalformed: true).trimLeft();
  bool get isPlaylist => _text.startsWith(_signature);

  bool get _ambiguous {
    final head = _text;
    // An incomplete UTF-8 BOM appears as a replacement character.
    return head == '\ufffd' ||
        (head.length < _signature.length && _signature.startsWith(head));
  }

  Future<List<int>?> sample(
    StreamIterator<List<int>> reader,
    MediaDownloadControl control, {
    bool mp4 = false,
    int? length,
  }) async {
    final staged = BytesBuilder(copy: false);
    while (mp4 ? bytes.length < 64 : bytes.length < _limit && _ambiguous) {
      if (await control.untilStopped(reader.moveNext()) != true) {
        // A truncated, undecided replacement cannot supersede an old partial.
        if (staged.length < (length ?? 0)) return null;
        break;
      }
      final chunk = reader.current;
      bytes.addAll(chunk.take(_limit - bytes.length));
      staged.add(chunk);
    }
    return staged.isEmpty ? null : staged.takeBytes();
  }
}

/// Only a matching strong entity tag proves that two byte ranges belong to
/// the same representation. Dates and equal lengths alone are insufficient.
bool downloadRevisionMatches(String? previous, String? current) {
  final tag = strongDownloadTag(previous);
  return tag != null && tag == current?.trim();
}

final _range = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$', caseSensitive: false);
final _unsatisfied = RegExp(r'^bytes\s+\*/(\d+)$', caseSensitive: false);

String? downloadIfRange(String? etag, String? lastModified) {
  final tag = strongDownloadTag(etag);
  if (tag != null) return tag;
  final date = lastModified?.trim();
  return date == null || date.isEmpty ? null : date;
}

/// One worker per scan keeps file stats off the UI isolate without scheduling
/// a separate asynchronous operation and wakeup for every tiny HLS segment.
Future<int> downloadDirectoryBytes(String path) => Isolate.run(() {
  var bytes = 0;
  for (final entry in Directory(
    path,
  ).listSync(recursive: true, followLinks: false)) {
    if (entry is File) bytes += entry.lengthSync();
  }
  return bytes;
});

int? downloadUnsatisfiedLength(String? value) {
  final match = _unsatisfied.firstMatch(value?.trim() ?? '');
  return match == null ? null : int.tryParse(match[1]!);
}

/// An open-ended request needs a known end of the object. An HLS byte range
/// supplies its own end, even if the server does not advertise the object size.
int? downloadRangeBytes(
  String? value, {
  required int offset,
  required int? contentLength,
  int? requestedEnd,
}) {
  final match = _range.firstMatch(value?.trim() ?? '');
  if (match == null || int.tryParse(match[1]!) != offset) return null;
  final end = int.tryParse(match[2]!);
  final total = int.tryParse(match[3]!);
  if (end == null ||
      end < offset ||
      (total == null && (match[3] != '*' || requestedEnd == null)) ||
      (total != null && end >= total) ||
      end != (requestedEnd ?? total! - 1)) {
    return null;
  }
  final count = end - offset + 1;
  return contentLength == null || contentLength == count ? count : null;
}

/// Install a flushed checkpoint in a single commit. The caller restores a
/// previous commit on startup before deciding whether a package is resumable.
Future<void> writeDownloadCheckpoint(
  File file,
  Map<String, Object?> data,
) async {
  await file.parent.create(recursive: true);
  final staging = File('${file.path}.next');
  await staging.writeAsString(jsonEncode(data), encoding: utf8, flush: true);
  await atomicReplaceFile(staging, file);
}

Map<String, String> downloadRequestHeaders(Map<String, String> source) {
  final headers = <String, String>{};
  var hasAcceptEncoding = false;
  for (final entry in source.entries) {
    final lower = entry.key.toLowerCase();
    if (lower == 'range' || lower == 'if-range' || lower == 'content-length') {
      continue;
    }
    if (lower == 'accept-encoding') hasAcceptEncoding = true;
    headers[entry.key] = entry.value;
  }
  if (!hasAcceptEncoding) headers['Accept-Encoding'] = 'identity';
  return headers;
}

Future<File?> managedDownloadFile(Directory directory, String? path) async {
  if (path == null || path.trim().isEmpty) return null;
  if (_containsParentTraversal(path)) return null;
  final rootPath = await _canonicalPath(directory.path);
  final candidatePath = await _canonicalPath(path);
  if (rootPath == null || candidatePath == null) return null;
  var root = rootPath;
  var candidate = candidatePath;
  if (Platform.isWindows) {
    root = root.toLowerCase();
    candidate = candidate.toLowerCase();
  }
  if (candidate == root) return null;
  final prefix = root.endsWith(Platform.pathSeparator)
      ? root
      : '$root${Platform.pathSeparator}';
  return candidate.startsWith(prefix) ? File(candidatePath) : null;
}

bool _containsParentTraversal(String path) =>
    path.split(RegExp(r'[\\/]+')).any((part) => part == '..');

Future<String?> _canonicalPath(String path) async {
  try {
    var current = _normalizedAbsolutePath(path);
    final missingParts = <String>[];
    var type = await FileSystemEntity.type(current, followLinks: false);
    while (type == FileSystemEntityType.notFound) {
      final parent = FileSystemEntity.parentOf(current);
      if (_samePath(parent, current)) return null;
      missingParts.insert(0, _baseName(current));
      current = parent;
      type = await FileSystemEntity.type(current, followLinks: false);
    }
    final resolved = switch (type) {
      FileSystemEntityType.directory => await Directory(
        current,
      ).resolveSymbolicLinks(),
      FileSystemEntityType.file => await File(current).resolveSymbolicLinks(),
      FileSystemEntityType.link => await Link(current).resolveSymbolicLinks(),
      _ => null,
    };
    if (resolved == null) return null;
    var result = _normalizedAbsolutePath(resolved);
    for (final part in missingParts) {
      result = '$result${Platform.pathSeparator}$part';
    }
    return _normalizedAbsolutePath(result);
  } on FileSystemException {
    return null;
  } on ArgumentError {
    return null;
  }
}

String _normalizedAbsolutePath(String path) => File(
  path,
).absolute.uri.normalizePath().toFilePath(windows: Platform.isWindows);

bool _samePath(String left, String right) => Platform.isWindows
    ? left.toLowerCase() == right.toLowerCase()
    : left == right;

String _baseName(String path) {
  final parent = FileSystemEntity.parentOf(path);
  return path
      .substring(parent.length)
      .replaceFirst(RegExp(r'^[\\/]+'), '')
      .replaceFirst(RegExp(r'[\\/]+$'), '');
}

String safeDownloadFileName(String value, {required int maxLength}) {
  final cleaned = value.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
  final safe = cleaned.isEmpty ? 'video' : cleaned;
  return safe.length <= maxLength ? safe : safe.substring(0, maxLength);
}

String downloadSizeLabel(int bytes) {
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024).ceil()} KB';
}

Future<Directory?> managedDownloadDirectory(
  Directory root,
  String? path,
) async {
  final file = await managedDownloadFile(root, path);
  return file == null ? null : Directory(file.path);
}

final class InsufficientDownloadSpace implements Exception {
  const InsufficientDownloadSpace({
    required this.availableBytes,
    required this.requiredBytes,
  });

  final int availableBytes;
  final int requiredBytes;

  @override
  String toString() => 'InsufficientDownloadSpace';
}

Future<int?> platformAvailableDownloadBytes(Directory directory) async {
  if (!Platform.isAndroid && !Platform.isWindows) return null;
  try {
    final value = await _storageChannel.invokeMethod<num>(
      'getAvailableBytes',
      <String, Object?>{'path': directory.path},
    );
    final bytes = value?.toInt();
    return bytes == null || bytes < 0 ? null : bytes;
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  } catch (_) {
    return null;
  }
}

Future<void> ensureDownloadCapacity({
  required Directory directory,
  required int requiredBytes,
  required DownloadAvailableBytesProvider availableBytesProvider,
}) async {
  if (requiredBytes <= 0) return;
  final availableBytes = await availableBytesProvider(directory);
  if (availableBytes == null) return;
  final requiredWithHeadroom = requiredBytes + downloadStorageHeadroomBytes;
  if (availableBytes < requiredWithHeadroom) {
    throw InsufficientDownloadSpace(
      availableBytes: availableBytes,
      requiredBytes: requiredWithHeadroom,
    );
  }
}

Future<void> recoverInterruptedFileCommit(File target) async {
  final backup = File(_backupPath(target.path));
  if (!await backup.exists()) return;
  if (await target.exists()) {
    await _deleteFileBestEffort(backup);
    return;
  }
  await backup.rename(target.path);
}

Future<void> atomicReplaceFile(File temporary, File target) async {
  await target.parent.create(recursive: true);
  await recoverInterruptedFileCommit(target);
  final backup = File(_backupPath(target.path));
  var movedExisting = false;
  if (await target.exists()) {
    await target.rename(backup.path);
    movedExisting = true;
  }
  try {
    await temporary.rename(target.path);
  } catch (_) {
    if (movedExisting && await backup.exists() && !await target.exists()) {
      await backup.rename(target.path);
    }
    rethrow;
  }
  await _deleteFileBestEffort(backup);
}

Future<void> recoverInterruptedDirectoryCommit(Directory target) async {
  final backup = Directory(_backupPath(target.path));
  if (!await backup.exists()) return;
  if (await target.exists()) {
    await _deleteDirectoryBestEffort(backup);
    return;
  }
  await backup.rename(target.path);
}

Future<void> atomicReplaceDirectory(
  Directory temporary,
  Directory target,
) async {
  await target.parent.create(recursive: true);
  await recoverInterruptedDirectoryCommit(target);
  final backup = Directory(_backupPath(target.path));
  var movedExisting = false;
  if (await target.exists()) {
    await target.rename(backup.path);
    movedExisting = true;
  }
  try {
    await temporary.rename(target.path);
  } catch (_) {
    if (movedExisting && await backup.exists() && !await target.exists()) {
      await backup.rename(target.path);
    }
    rethrow;
  }
  await _deleteDirectoryBestEffort(backup);
}

String _backupPath(String targetPath) => '$targetPath.zeluna-replace';

Future<void> _deleteFileBestEffort(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // The new target is already committed. A later recovery/cleanup pass can
    // remove the stale backup without invalidating the completed download.
  }
}

Future<void> _deleteDirectoryBestEffort(Directory directory) async {
  try {
    if (await directory.exists()) await directory.delete(recursive: true);
  } on FileSystemException {
    // See _deleteFileBestEffort.
  }
}
