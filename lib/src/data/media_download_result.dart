import 'dart:convert' show LineSplitter;

import '../core/network/media_byte_range.dart';

enum MediaDownloadOutcome { completed, paused, cancelled, failed, unsupported }

enum MediaDownloadFileStatus { valid, missing, corrupt }

String? strongDownloadTag(String? raw) => strongMediaTag(raw, checkpoint: true);

// Playback opens the root manifest; storage and byte counts refer to its package.
final _hlsRootManifest = RegExp(
  r'\.hls[/\\]index\.m3u8$',
  caseSensitive: false,
);

String downloadStoragePath(String path) {
  final value = path.trim();
  final match = _hlsRootManifest.firstMatch(value);
  return match == null
      ? value
      : value.substring(0, match.start + '.hls'.length);
}

final _windowsPath = RegExp(r'^(?:[A-Za-z]:[/\\]|[/\\]{2}[^/\\])');
final _hlsDirectory = RegExp(r'\.hls(?:\.part)?$', caseSensitive: false);

const downloadNetworkPause = '网络已变化或无法确认，下载已暂停，请检查网络后继续';

// IO resolves duplicate separators and "." when it opens the file. Use the
// same ownership key across account records and directory enumeration.
// Only this key is normalized. Destructive IO still validates the actual path.
String downloadStorageKey(String path) {
  var value = path.trim();
  final windows = _windowsPath.hasMatch(value);
  if (windows) {
    value = value.replaceAll('\\', '/').toLowerCase();
    if (value.startsWith('//?/unc/')) {
      value = '//${value.substring(8)}';
    } else if (value.startsWith('//?/')) {
      value = value.substring(4);
    }
  }
  final unc = windows && value.startsWith('//');
  final prefix = unc
      ? '//'
      : value.startsWith('/')
      ? '/'
      : '';
  final parts = [
    for (final part in value.split('/'))
      if (part.isNotEmpty && part != '.') part,
  ];

  // Removing the root manifest or a track can remove the entire package.
  // A user directory with a .hls suffix above the library isn't a package.
  final root = unc
      ? 2
      : windows
      ? 1
      : 0;
  for (var i = parts.length - 1; i >= root; i--) {
    if (!_hlsDirectory.hasMatch(parts[i])) continue;
    if (i + 2 >= parts.length ||
        const {'audio', 'video', 'segments'}.contains(parts[i + 1])) {
      return prefix + parts.take(i + 1).join('/');
    }
    break;
  }
  return prefix + parts.join('/');
}

// A scan lists directories, but a task can own any file inside one. Recovery
// can also move or replace an entire backup, including its descendants.
final _replacementSuffix = RegExp(r'\.zeluna-replace(?=/|$)');

String _ownershipPath(String key) => key.contains('.zeluna-replace')
    ? key.replaceAll(_replacementSuffix, '')
    : key;

// Index a complete scan once, keeping the cost proportional to path depth
// per entry. Two siblings may be cleaned independently of each other.
final class DownloadStorageOwners {
  DownloadStorageOwners(Iterable<String> keys) {
    for (final key in keys) {
      final path = _ownershipPath(key);
      if (_owners.add(path)) _directories.addAll(_parents(path));
    }
  }

  final _owners = <String>{};
  final _directories = <String>{};

  static Iterable<String> _parents(String path) sync* {
    var end = path.lastIndexOf('/');
    while (end > 0) {
      yield path.substring(0, end);
      end = path.lastIndexOf('/', end - 1);
    }
  }

  bool protects(String path) => _overlapsKey(downloadStorageKey(path));

  bool _overlapsKey(String key) {
    final path = _ownershipPath(key);
    return _owners.contains(path) ||
        _directories.contains(path) ||
        _parents(path).any(_owners.contains);
  }
}

// A destructive operation needs live ownership on every call. Index only
// its target and check fresh records lazily, stopping at the first owner.
bool downloadStorageOverlaps(String path, Iterable<String> retainedKeys) {
  final target = DownloadStorageOwners([downloadStorageKey(path)]);
  return retainedKeys.any(target._overlapsKey);
}

bool isDownloadTaskKey(String key) =>
    key == 'offlineTasks' || key.endsWith('.offlineTasks');

// Ask for fresh keys on each traversal. The next file can acquire an owner
// while an earlier deletion is awaiting the operating system.
Iterable<String> registeredDownloadKeys(
  Iterable<String> Function() keys,
  Object? Function(String key) read, {
  String? owner,
  String? skipTaskId,
}) sync* {
  for (final key in keys().where(isDownloadTaskKey)) {
    if (key == owner && skipTaskId == null) continue;
    yield* storedDownloadKeys(
      read(key),
      skipTaskId: key == owner ? skipTaskId : null,
    );
  }
}

// Migration and cleanup must agree on the final line, including CRLF and
// a trailing line break in records written by older clients.
String? legacyDownloadPath(String note) {
  final lines = const LineSplitter().convert(note);
  if (lines.length < 2) return null;
  final path = lines.last.trim();
  return path.isEmpty ? null : path;
}

// Recover ownership even before download controllers are initialized.
// Read only path fields, including old versions that stored paths in notes.
Iterable<String> storedDownloadKeys(Object? rows, {String? skipTaskId}) sync* {
  if (rows is! List) return;
  for (final row in rows.whereType<Map>()) {
    if (skipTaskId != null && row['id'] == skipTaskId) continue;
    final legacy = row['legacyLocalPaths'];
    final note = row['note'];
    for (final path in [
      row['localPath'],
      row['temporaryPath'],
      if (legacy is List) ...legacy,
      if (note is String && note.startsWith('已下载')) legacyDownloadPath(note),
    ].whereType<String>()) {
      if (path.trim().isNotEmpty) yield downloadStorageKey(path);
    }
  }
}

class MediaDownloadVerification {
  const MediaDownloadVerification({required this.status, this.bytes = 0});

  final MediaDownloadFileStatus status;
  final int bytes;

  bool get isValid => status == MediaDownloadFileStatus.valid;
}

class MediaDownloadStorageEntry {
  const MediaDownloadStorageEntry({
    required this.path,
    required this.bytes,
    required this.modifiedAt,
  });

  final String path;
  final int bytes;
  final DateTime modifiedAt;
}

class MediaDownloadProgress {
  const MediaDownloadProgress({
    required this.downloadedBytes,
    required this.totalBytes,
    required this.temporaryPath,
    required this.targetPath,
    this.etag,
    this.lastModified,
    this.completedUnits = 0,
    this.totalUnits = 0,
  });

  final int downloadedBytes;
  final int totalBytes;
  final String temporaryPath;
  final String targetPath;
  final String? etag;
  final String? lastModified;
  final int completedUnits;
  final int totalUnits;

  double? get fraction {
    if (totalBytes > 0) {
      return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
    }
    return totalUnits <= 0
        ? null
        : (completedUnits / totalUnits).clamp(0.0, 1.0);
  }
}

class MediaDownloadResult {
  const MediaDownloadResult({
    required this.outcome,
    required this.message,
    this.checkpointUnchanged = false,
    this.path,
    this.temporaryPath,
    this.bytes = 0,
    this.totalBytes = 0,
    this.etag,
    this.lastModified,
    this.completedUnits = 0,
    this.totalUnits = 0,
  });

  final MediaDownloadOutcome outcome;
  final String message;
  final String? path;
  final String? temporaryPath;
  final int bytes;
  final int totalBytes;
  final String? etag;
  final String? lastModified;
  final int completedUnits;
  final int totalUnits;

  /// The request failed before opening the existing HLS checkpoint.
  /// Its previous counts and validators still belong to the original bytes.
  final bool checkpointUnchanged;

  bool get success => outcome == MediaDownloadOutcome.completed;
  bool get paused => outcome == MediaDownloadOutcome.paused;
  bool get cancelled => outcome == MediaDownloadOutcome.cancelled;

  // Reuse is scoped to the same line and request. HLS revalidates its
  // playlist fingerprint and any unfinished range on the next attempt.
  bool get canRetryInPlace =>
      outcome == MediaDownloadOutcome.failed &&
      temporaryPath != null &&
      (checkpointUnchanged ||
          bytes > 0 &&
              (totalUnits > 0
                  ? completedUnits < totalUnits
                  : strongDownloadTag(etag) != null &&
                        (totalBytes <= 0 || bytes <= totalBytes)));
}
