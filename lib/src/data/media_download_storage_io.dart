import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'package:http/http.dart' as http;

import '../core/network/media_byte_range.dart';
import 'media_download_backend.dart';
import 'media_download_result.dart';

typedef DownloadAvailableBytesProvider =
    Future<int?> Function(Directory directory);

const int downloadStorageHeadroomBytes = 64 * 1024 * 1024;
const MethodChannel _storageChannel = MethodChannel('app.anime.anime/storage');

class DownloadStopped implements Exception {
  const DownloadStopped(this.reason);
  final MediaDownloadStopReason reason;
}

extension DownloadTransfer on MediaDownloadControl {
  void checkActive() {
    if (reason case final stopped?) throw DownloadStopped(stopped);
    if (isFinished) throw const DownloadStopped(MediaDownloadStopReason.pause);
  }

  Future<DownloadReply> sendDownload(
    http.Client client,
    Uri uri,
    Map<String, String> headers, {
    int offset = 0,
    int? end,
    DownloadVersion? previous,
  }) async {
    checkActive();
    if (networkAllowed != null) {
      // A new change may have arrived between gate completion and this
      // continuation. Never yield again between the last check and send.
      do {
        await checkNetwork();
        checkActive();
      } while (checkingNetwork);
    }
    final request = http.Request('GET', uri);
    request.headers
      ..addAll(headers)
      ..remove('range')
      ..remove('if-range')
      ..remove('content-length')
      ..putIfAbsent('accept-encoding', () => 'identity');
    if (offset > 0 || end != null) {
      request.headers['Range'] = 'bytes=$offset-${end ?? ''}';
      final tag = strongDownloadTag(previous?.etag) ?? previous?.lastModified;
      if (tag != null) request.headers['If-Range'] = tag;
    }
    final result = await untilStopped(
      client.send(request).timeout(const Duration(seconds: 30)),
    );
    if (result is MediaDownloadStopReason) throw DownloadStopped(result);
    return DownloadReply._(
      this,
      client,
      request.url,
      result as http.StreamedResponse,
      offset,
      end,
    );
  }
}

enum DownloadRevision { unknown, changed, same }

String? _nonBlank(String? value) {
  final text = value?.trim();
  return text == null || text.isEmpty ? null : text;
}

final class DownloadVersion {
  DownloadVersion(String? tag, String? date, [this.total])
    : etag = _nonBlank(tag),
      lastModified = _nonBlank(date);

  factory DownloadVersion.response(http.BaseResponse response, [int? total]) =>
      DownloadVersion(
        response.headers['etag'],
        response.headers['last-modified'],
        total,
      );

  final String? etag;
  final String? lastModified;
  final int? total;

  /// Full-resource length is independent of a single range's body length.
  /// A date change invalidates dependent HLS ranges, even with equal tags.
  DownloadRevision compare(DownloadVersion? previous, {bool hls = true}) {
    if (previous == null) return DownloadRevision.unknown;
    final tagged = etag != null && previous.etag != null;
    if ((tagged && previous.etag != etag) ||
        (total != null && previous.total != null && total != previous.total) ||
        ((hls || !tagged) &&
            lastModified != null &&
            previous.lastModified != null &&
            lastModified != previous.lastModified)) {
      return DownloadRevision.changed;
    }
    return tagged && strongDownloadTag(etag) != null
        ? DownloadRevision.same
        : DownloadRevision.unknown;
  }

  DownloadVersion withFallback(DownloadVersion? previous) => DownloadVersion(
    etag ?? previous?.etag,
    lastModified ?? previous?.lastModified,
    total ?? previous?.total,
  );

  Map<String, Object?> toJson() => {
    'etag': etag,
    'lastModified': lastModified,
    if (total != null) 'total': total,
  };
}

final _unsatisfied = RegExp(r'^bytes\s+\*/(\d+)$', caseSensitive: false);

/// One worker per scan keeps file stats off the UI isolate without scheduling
/// a separate asynchronous operation and wakeup for every tiny HLS segment.
Iterable<File> _files(Directory folder) =>
    folder.listSync(recursive: true, followLinks: false).whereType<File>();

int _directoryBytes(Directory folder) =>
    _files(folder).fold(0, (sum, file) => sum + file.lengthSync());

Future<int> downloadDirectoryBytes(String path) =>
    Isolate.run(() => _directoryBytes(Directory(path)));

Future<Map<String, int>> downloadPackageFiles(Directory folder) => Isolate.run(
  () => {for (final file in _files(folder)) file.path: file.lengthSync()},
);

Future<List<MediaDownloadStorageEntry>> downloadStorageEntries(
  Directory root,
) => Isolate.run(() {
  final entries = <MediaDownloadStorageEntry>[];
  if (!root.existsSync()) return entries;
  for (final entry in root.listSync(followLinks: false)) {
    if (entry is! File && entry is! Directory) continue;
    final stat = entry.statSync();
    entries.add(
      MediaDownloadStorageEntry(
        path: entry.path,
        bytes: entry is Directory ? _directoryBytes(entry) : stat.size,
        modifiedAt: stat.modified,
      ),
    );
  }
  entries.sort((a, b) => a.path.compareTo(b.path));
  return entries;
});

/// Distinguish the body transferred now from the entire remote resource.
/// A bounded HLS request has a known end even for a total reported as '*'.
final class DownloadReply {
  DownloadReply._(
    this.control,
    this.client,
    this.uri,
    this.response,
    int offset,
    int? end,
  ) {
    final raw = response.headers['content-range'];
    int? total = response.contentLength;
    bodyBytes = total;
    if (unsatisfied) {
      final length = _unsatisfied.firstMatch(raw?.trim() ?? '')?[1];
      total = int.tryParse(length ?? '');
    } else if (partial || raw != null) {
      final range = mediaRange(response, download: true);
      total = range?.total;
      final start = partial ? offset : 0;
      if (range == null ||
          range.first != start ||
          range.last != (end ?? (total ?? 0) - 1)) {
        invalidRange = true;
      } else {
        bodyBytes = range.last - start + 1;
      }
    }
    version = DownloadVersion.response(response, total);
  }

  final MediaDownloadControl control;
  final http.Client client;
  final Uri uri;
  final http.StreamedResponse response;
  Uri get reportedUri => switch (response) {
    http.BaseResponseWithUrl(:final url) => url,
    _ => response.request?.url ?? uri,
  };
  late final DownloadVersion version;
  int? bodyBytes;
  bool invalidRange = false;
  bool get partial => response.statusCode == HttpStatus.partialContent;
  bool get unsatisfied =>
      response.statusCode == HttpStatus.requestedRangeNotSatisfiable;
  bool confirms(int bytes) => unsatisfied && version.total == bytes;

  // The same stream can turn out to be an MP4 or a playlist. Replay its
  // sampled chunks once, then consume the rest through one stop-aware reader.
  StreamIterator<List<int>>? _reader;
  Future<void>? _closing;
  List<int>? _first;
  bool get buffered => _first != null;
  Future<void> close() =>
      _closing ??= _reader?.cancel() ?? response.stream.listen(null).cancel();

  // Changes normally stop a transfer via the Android subscription. Recheck
  // on long bodies as well for older Android and live setting changes.
  final _networkAge = Stopwatch()..start();
  int _bytesSinceCheck = 0;

  Future<List<int>?> take() async {
    control.checkActive();
    if (control.networkAllowed != null &&
        (control.checkingNetwork ||
            _networkAge.elapsedMilliseconds >= 1000 ||
            _bytesSinceCheck >= 256 * 1024)) {
      do {
        await control.checkNetwork();
        control.checkActive();
      } while (control.checkingNetwork);
      _networkAge.reset();
      _bytesSinceCheck = 0;
    }
    if (_first case final bytes?) {
      _first = null;
      return bytes;
    }
    final reader = _reader ??= StreamIterator(
      response.stream.timeout(const Duration(seconds: 30)),
    );
    final next = await control.untilStopped(reader.moveNext());
    if (next is MediaDownloadStopReason) throw DownloadStopped(next);
    if (next != true) return null;
    while (control.checkingNetwork) {
      await control.checkNetwork();
    }
    control.checkActive();
    _bytesSinceCheck += reader.current.length;
    return reader.current;
  }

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

  Future<List<int>?> sample({bool mp4 = false}) async {
    if (buffered) return _first;
    final staged = BytesBuilder(copy: false);
    while (mp4 ? bytes.length < 64 : bytes.length < _limit && _ambiguous) {
      final chunk = await take();
      if (chunk == null) {
        // A truncated, undecided replacement cannot supersede an old partial.
        if (!mp4 && staged.length < (bodyBytes ?? 0)) return null;
        break;
      }
      bytes.addAll(chunk.take(_limit - bytes.length));
      staged.add(chunk);
    }
    return _first = staged.isEmpty ? null : staged.takeBytes();
  }

  Future<void> writeTo(
    File file,
    int existing,
    void Function(int) onBytes,
  ) async {
    final output = await file.open(
      mode: existing > 0 ? FileMode.append : FileMode.write,
    );
    // Bound outstanding writes, including small network chunks. Preserve
    // the exact tail on pause or transport errors before returning control.
    final pending = BytesBuilder(copy: false);
    try {
      while (true) {
        final chunk = await take();
        if (chunk == null) break;
        pending.add(chunk);
        if (pending.length >= 64 * 1024) {
          await output.writeFrom(pending.takeBytes());
        }
        existing += chunk.length;
        onBytes(existing);
      }
    } finally {
      try {
        if (pending.isNotEmpty) await output.writeFrom(pending.takeBytes());
      } finally {
        await output.close();
      }
    }
  }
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

// A task ID can recur after restart. Only an explicit checkpoint may
// select an existing generation; fresh responses own independent paths.
String freshDownloadStem(Directory root, String taskId) {
  final id = safeDownloadFileName(taskId, maxLength: 60);
  final nonce = Random.secure().nextInt(1 << 32).toRadixString(16);
  return '${root.path}${Platform.pathSeparator}$id.${DateTime.now().microsecondsSinceEpoch}.$nonce';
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

Future<void> recoverInterruptedFileCommit(File target) =>
    _recover(target, File(_backupPath(target.path)));

Future<void> recoverInterruptedDirectoryCommit(Directory target) =>
    _recover(target, Directory(_backupPath(target.path)));

Future<void> atomicReplaceFile(File temporary, File target) =>
    _replace(temporary, target, File(_backupPath(target.path)));

Future<void> atomicReplaceDirectory(Directory temporary, Directory target) =>
    _replace(temporary, target, Directory(_backupPath(target.path)));

String _backupPath(String targetPath) => '$targetPath.zeluna-replace';

Future<void> _recover(FileSystemEntity target, FileSystemEntity backup) async {
  if (!await backup.exists()) return;
  if (!await target.exists()) {
    await backup.rename(target.path);
    return;
  }
  try {
    await backup.delete(recursive: backup is Directory);
  } on FileSystemException {
    // The new target is already committed. A future recovery can clear this backup.
  }
}

Future<void> _replace(
  FileSystemEntity temporary,
  FileSystemEntity target,
  FileSystemEntity backup,
) async {
  await target.parent.create(recursive: true);
  await _recover(target, backup);
  final moved = await target.exists();
  if (moved) await target.rename(backup.path);
  try {
    await temporary.rename(target.path);
  } catch (_) {
    if (moved && await backup.exists() && !await target.exists()) {
      await backup.rename(target.path);
    }
    rethrow;
  }
  if (moved) await _recover(target, backup);
}
