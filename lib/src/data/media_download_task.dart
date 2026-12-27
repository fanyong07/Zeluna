import 'dart:convert';

import '../core/identity/stable_identity.dart';
import '../domain/anime_models.dart';

enum MediaDownloadTaskStatus {
  queued('等待下载'),
  resolving('正在查找线路'),
  downloading('正在下载'),
  verifying('正在校验文件'),
  paused('已暂停', '下载已暂停'),
  completed('已完成', '下载完成'),
  failed('下载失败', '下载失败，可稍后重试'),
  cancelled('已取消', '下载已取消'),
  missing('本地文件缺失', '本地文件缺失，请重新下载'),
  corrupt('本地文件损坏', '本地文件损坏，请重新下载');

  const MediaDownloadTaskStatus(this.label, [String? fallback])
    : safeMessage = fallback ?? label;

  final String label;
  final String safeMessage;

  bool get retiresSource =>
      this == completed ||
      this == cancelled ||
      this == missing ||
      this == corrupt;
}

class MediaDownloadTask {
  const MediaDownloadTask({
    required this.id,
    required this.subject,
    required this.episode,
    required this.createdAt,
    required this.updatedAt,
    this.status = MediaDownloadTaskStatus.queued,
    this.verificationPending = false,
    this.lineId,
    this.providerName,
    this.format,
    this.url,
    this.headers = const {},
    this.requestIdentity,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.temporaryPath,
    this.localPath,
    this.etag,
    this.lastModified,
    this.completedUnits = 0,
    this.totalUnits = 0,
    this.message = '',
    this.legacyId,
    this.legacyIds = const [],
    this.legacyLocalPaths = const [],
  });

  final String id;
  final AnimeSubject subject;
  final AnimeEpisode episode;
  final DateTime createdAt;
  final DateTime updatedAt;
  final MediaDownloadTaskStatus status;

  /// In-memory only. Every restore must check the files on this device.
  final bool verificationPending;
  final String? lineId;
  final String? providerName;
  final String? format;
  final String? url;
  final Map<String, String> headers;

  /// The request that produced the bytes, not the latest attempted request.
  final String? requestIdentity;
  bool get hasUnboundCheckpoint =>
      temporaryPath != null && !_isRequestIdentity(requestIdentity);

  final int downloadedBytes;
  final int totalBytes;
  final String? temporaryPath;
  final String? localPath;
  final String? etag;
  final String? lastModified;
  final int completedUnits;
  final int totalUnits;
  final String message;
  final String? legacyId;
  final List<String> legacyIds;
  final List<String> legacyLocalPaths;

  String get title => '${subject.title} · ${episode.displayTitle}';

  bool get isActive =>
      status == MediaDownloadTaskStatus.queued ||
      status == MediaDownloadTaskStatus.resolving ||
      status == MediaDownloadTaskStatus.downloading ||
      status == MediaDownloadTaskStatus.verifying;

  bool get hasLocalDownload =>
      status == MediaDownloadTaskStatus.completed &&
      (localPath?.trim().isNotEmpty ?? false);

  bool get isPlayable => hasLocalDownload && !verificationPending;

  double? get progress {
    if (totalBytes > 0) {
      return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
    }
    return totalUnits <= 0
        ? null
        : (completedUnits / totalUnits).clamp(0.0, 1.0);
  }

  String get statusLabel =>
      verificationPending && status == MediaDownloadTaskStatus.completed
      ? '待校验'
      : status.label;

  PlaybackLine? get localPlaybackLine {
    final path = localPath?.trim();
    if (!isPlayable || path == null || path.isEmpty) return null;
    final isWindowsPath = RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path);
    return PlaybackLine(
      id: 'offline:$id',
      episodeId: episode.id,
      providerId: 'offline',
      providerName: '本地下载',
      title: '本地 · ${episode.displayTitle}',
      quality: '离线',
      format: format?.trim().isNotEmpty == true
          ? format!.trim()
          : _formatFromPath(path),
      url: Uri.file(path, windows: isWindowsPath).toString(),
      sizeLabel: _byteSizeLabel(totalBytes > 0 ? totalBytes : downloadedBytes),
      available: true,
    );
  }

  MediaDownloadTask copyWith({
    String? id,
    AnimeSubject? subject,
    AnimeEpisode? episode,
    DateTime? createdAt,
    DateTime? updatedAt,
    MediaDownloadTaskStatus? status,
    bool? verificationPending,
    Object? lineId = _unset,
    Object? providerName = _unset,
    Object? format = _unset,
    Object? url = _unset,
    Map<String, String>? headers,
    Object? requestIdentity = _unset,
    int? downloadedBytes,
    int? totalBytes,
    Object? temporaryPath = _unset,
    Object? localPath = _unset,
    Object? etag = _unset,
    Object? lastModified = _unset,
    int? completedUnits,
    int? totalUnits,
    String? message,
    Object? legacyId = _unset,
    List<String>? legacyIds,
    List<String>? legacyLocalPaths,
  }) {
    return MediaDownloadTask(
      id: id ?? this.id,
      subject: subject ?? this.subject,
      episode: episode ?? this.episode,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      verificationPending:
          verificationPending ??
          (this.verificationPending &&
              (status == null || status == this.status)),
      lineId: identical(lineId, _unset) ? this.lineId : lineId as String?,
      providerName: identical(providerName, _unset)
          ? this.providerName
          : providerName as String?,
      format: identical(format, _unset) ? this.format : format as String?,
      url: identical(url, _unset) ? this.url : url as String?,
      headers: headers ?? this.headers,
      requestIdentity: identical(requestIdentity, _unset)
          ? this.requestIdentity
          : requestIdentity as String?,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      temporaryPath: identical(temporaryPath, _unset)
          ? this.temporaryPath
          : temporaryPath as String?,
      localPath: identical(localPath, _unset)
          ? this.localPath
          : localPath as String?,
      etag: identical(etag, _unset) ? this.etag : etag as String?,
      lastModified: identical(lastModified, _unset)
          ? this.lastModified
          : lastModified as String?,
      completedUnits: completedUnits ?? this.completedUnits,
      totalUnits: totalUnits ?? this.totalUnits,
      message: message ?? this.message,
      legacyId: identical(legacyId, _unset)
          ? this.legacyId
          : legacyId as String?,
      legacyIds: legacyIds ?? this.legacyIds,
      legacyLocalPaths: legacyLocalPaths ?? this.legacyLocalPaths,
    );
  }

  Map<String, dynamic> toJson() => {
    'version': 3,
    'id': id,
    'subject': subject.toJson(),
    'episode': episode.toJson(subjectKey: subject.identityKey),
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'status': status.name,
    'lineId': lineId,
    'providerName': providerName,
    'format': format,
    // Remote URLs and headers can carry short-lived credentials. Persisted
    // tasks resolve a fresh playback line instead of storing either value.
    'url': null,
    'headers': const <String, String>{},
    if (temporaryPath != null && _isRequestIdentity(requestIdentity))
      'requestIdentity': requestIdentity,
    'downloadedBytes': downloadedBytes,
    'totalBytes': totalBytes,
    'temporaryPath': temporaryPath,
    'localPath': localPath,
    'etag': etag,
    'lastModified': lastModified,
    'completedUnits': completedUnits,
    'totalUnits': totalUnits,
    'message': _persistableMessage(message, status),
    if (legacyId != null) 'legacyId': legacyId,
    if (legacyIds.isNotEmpty) 'legacyIds': legacyIds,
    if (legacyLocalPaths.isNotEmpty) 'legacyLocalPaths': legacyLocalPaths,
  };

  factory MediaDownloadTask.fromJson(Map<String, dynamic> json) {
    final subjectJson = json['subject'];
    final episodeJson = json['episode'];
    final status = MediaDownloadTaskStatus.values.firstWhere(
      (item) => item.name == json['status'],
      orElse: () => MediaDownloadTaskStatus.failed,
    );
    return MediaDownloadTask(
      id: json['id']?.toString() ?? '',
      subject: subjectJson is Map
          ? AnimeSubject.fromJson(subjectJson.cast<String, dynamic>())
          : AnimeSubject.fromJson(const {}),
      episode: episodeJson is Map
          ? AnimeEpisode.fromJson(episodeJson.cast<String, dynamic>())
          : AnimeEpisode.fromJson(const {}),
      createdAt:
          DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      updatedAt:
          DateTime.tryParse(json['updatedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      status: status,
      lineId: _blankToNull(json['lineId']),
      providerName: _blankToNull(json['providerName']),
      format: _blankToNull(json['format']),
      requestIdentity: _checkpointIdentity(json),
      downloadedBytes: _intValue(json['downloadedBytes']),
      totalBytes: _intValue(json['totalBytes']),
      temporaryPath: _blankToNull(json['temporaryPath']),
      localPath: _blankToNull(json['localPath']),
      etag: _blankToNull(json['etag']),
      lastModified: _blankToNull(json['lastModified']),
      completedUnits: _intValue(json['completedUnits']),
      totalUnits: _intValue(json['totalUnits']),
      message: _persistableMessage(json['message']?.toString() ?? '', status),
      legacyId: _blankToNull(json['legacyId']),
      legacyIds: _stringList(json['legacyIds']),
      legacyLocalPaths: _stringList(json['legacyLocalPaths']),
    );
  }

  // Already-upgraded v3 boxes can contain the old unscoped generated id.
  // Preserve custom ids and the physical paths, even for partial files.
  MediaDownloadTask withScopedId() {
    if ((episode.seasonNumber ?? 0) <= 0 || !id.startsWith('download:')) {
      return this;
    }
    final key = subject.identityKey;
    final old = episode.identityKey(subjectKey: key);
    if (id != stableDownloadTaskKey(subjectKey: key, episodeKey: old)) {
      return this;
    }
    return copyWith(
      id: stableDownloadTaskKey(
        subjectKey: key,
        episodeKey: episode.scopedKey(subjectKey: key),
      ),
      legacyId: legacyId ?? id,
      legacyIds: {...legacyIds, id}.toList(),
    );
  }

  factory MediaDownloadTask.fromLegacy(LibraryEntry entry) {
    final lines = const LineSplitter().convert(entry.note);
    final path = lines.length > 1 ? _blankToNull(lines.last) : null;
    final completed = entry.note.startsWith('已下载') && path != null;
    final subjectKey = entry.subject.identityKey;
    final source = entry.episode;
    final key =
        source?.identityKey(subjectKey: subjectKey) ??
        stableEpisodeKey(subjectKey: subjectKey, normalizedNumber: 1);
    final episode = source != null && source.id != 0
        ? source
        : AnimeEpisode.fromJson({
            'subjectId': entry.subject.id,
            'number': 1,
            ...?source?.toJson(subjectKey: subjectKey),
            'id': stableInt63(key),
            'legacyId': source?.legacyId ?? 0,
            'stableKey': key,
          });
    final legacyId =
        'legacy-${entry.subject.source}-${entry.subject.id}-${entry.episode?.id ?? 0}';
    return MediaDownloadTask(
      id: stableDownloadTaskKey(
        subjectKey: subjectKey,
        episodeKey: episode.scopedKey(subjectKey: subjectKey),
      ),
      subject: entry.subject,
      episode: episode,
      createdAt: entry.updatedAt,
      updatedAt: entry.updatedAt,
      status: completed
          ? MediaDownloadTaskStatus.completed
          : MediaDownloadTaskStatus.failed,
      localPath: path,
      completedUnits: completed ? 1 : 0,
      totalUnits: completed ? 1 : 0,
      message: completed ? '旧版本的下载' : '旧下载记录无法继续，请重新下载',
      legacyId: legacyId,
      legacyIds: [legacyId],
    );
  }
}

String downloadRequestIdentity(String url, Map<String, String> headers) {
  final names = headers.keys.toList();
  // Preserve order when the same HTTP field occurs with different casing.
  if (names.map((name) => name.toLowerCase()).toSet().length == names.length) {
    names.sort();
  }
  return stableDigest(
    jsonEncode([
      url,
      for (final name in names) [name, headers[name]],
    ]),
  );
}

final _identityPattern = RegExp(r'^[a-f0-9]{64}$');
bool _isRequestIdentity(Object? key) =>
    key is String && _identityPattern.hasMatch(key);

String? _checkpointIdentity(Map<String, dynamic> json) {
  if (json['temporaryPath'] == null) return null;
  final key = json['requestIdentity'];
  if (_isRequestIdentity(key)) return key as String;
  // Older rows sometimes carry the complete request. Scrub it on migration.
  final url = json['url'];
  final headers = json['headers'];
  if (url is! String ||
      url.isEmpty ||
      headers is! Map ||
      headers.entries.any(
        (entry) => entry.key is! String || entry.value is! String,
      )) {
    return null;
  }
  return downloadRequestIdentity(url, headers.cast<String, String>());
}

const _unset = Object();

final _sensitiveMessage = RegExp(
  r'https?://|authorization|bearer |cookie|credential|signature|token=|secret=',
  caseSensitive: false,
);

String _persistableMessage(String message, MediaDownloadTaskStatus status) {
  final text = message.trim();
  if (text.isEmpty) return '';
  if (_sensitiveMessage.hasMatch(text)) return status.safeMessage;
  return text.length <= 240 ? text : '${text.substring(0, 240)}…';
}

String? _blankToNull(Object? value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}

int _intValue(Object? value) => switch (value) {
  final int number => number,
  final num number => number.toInt(),
  _ => int.tryParse(value?.toString() ?? '') ?? 0,
};

List<String> _stringList(Object? value) {
  if (value is! List) return const [];
  return value
      .map((item) => item.toString().trim())
      .where((item) => item.isNotEmpty)
      .toSet()
      .toList(growable: false);
}

String _formatFromPath(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.webm')) return 'WebM';
  if (lower.endsWith('.mkv')) return 'MKV';
  if (lower.endsWith('.mov')) return 'MOV';
  if (lower.endsWith('.m4v')) return 'M4V';
  return 'MP4';
}

String? _byteSizeLabel(int bytes) {
  if (bytes <= 0) return null;
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024).toStringAsFixed(1)} KB';
}
