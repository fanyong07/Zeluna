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

final _windowsPath = RegExp(r'^[A-Za-z]:[/\\]|^\\\\');

String downloadStorageKey(String path) {
  final storagePath = downloadStoragePath(path);
  if (_windowsPath.hasMatch(storagePath)) {
    return storagePath.replaceAll('\\', '/').toLowerCase();
  }
  return storagePath;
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
      if (note is String && note.startsWith('已下载') && note.contains('\n'))
        note.split('\n').last,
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

  bool get success => outcome == MediaDownloadOutcome.completed;
  bool get paused => outcome == MediaDownloadOutcome.paused;
  bool get cancelled => outcome == MediaDownloadOutcome.cancelled;

  // Reuse is scoped to the same line and request. HLS revalidates its
  // playlist fingerprint and any unfinished range on the next attempt.
  bool get canRetryInPlace =>
      outcome == MediaDownloadOutcome.failed &&
      temporaryPath != null &&
      bytes > 0 &&
      (totalUnits > 0
          ? completedUnits < totalUnits
          : strongDownloadTag(etag) != null &&
                (totalBytes <= 0 || bytes <= totalBytes));
}
