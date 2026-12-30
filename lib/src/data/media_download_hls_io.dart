import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/network/network_security.dart';
import '../domain/hls_playlist.dart';
import '../playback/hls_byte_range.dart';
import 'media_download_backend.dart';
import 'media_download_kind.dart';
import 'media_download_result.dart';
import 'media_download_storage_io.dart';
import 'offline_segment_io.dart';

Future<MediaDownloadResult> downloadHlsMedia({
  DownloadReply? opening,
  required MediaDownloadRequest request,
  required MediaDownloadControl control,
  required void Function(MediaDownloadProgress progress) onProgress,
  required http.Client Function() clientFactory,
  required Future<Directory> Function() directoryProvider,
  required DownloadAvailableBytesProvider availableBytesProvider,
}) async {
  final sourceUri = Uri.tryParse(request.url.trim());
  if (sourceUri == null ||
      (sourceUri.scheme != 'http' && sourceUri.scheme != 'https')) {
    return const MediaDownloadResult(
      outcome: MediaDownloadOutcome.failed,
      message: 'HLS 下载地址无效',
    );
  }

  final root = await directoryProvider();
  await root.create(recursive: true);
  final safeId = safeDownloadFileName(request.taskId, maxLength: 60);
  final safeTitle = safeDownloadFileName(request.title, maxLength: 80);
  late final replacement = Directory(
    '${freshDownloadStem(root, request.taskId)}.hls.part',
  );
  final prior = await managedDownloadDirectory(root, request.temporaryPath);
  var temporary = prior ?? replacement;
  String currentPath() =>
      request.unboundCheckpoint && identical(prior, temporary)
      ? request.temporaryPath!
      : temporary.path;
  final suppliedTarget = await managedDownloadFile(root, request.targetPath);
  final finalDirectory = suppliedTarget?.parent.path.endsWith('.hls') == true
      ? suppliedTarget!.parent
      : Directory(
          '${root.path}${Platform.pathSeparator}${safeTitle}_$safeId.hls',
        );
  final targetManifest = File(
    '${finalDirectory.path}${Platform.pathSeparator}index.m3u8',
  );
  var downloadedBytes = 0;
  var totalBytes = 0;
  var completedUnits = 0;
  var totalUnits = 0;
  var source = DownloadVersion(request.etag, request.lastModified);
  final progressClock = Stopwatch()..start();
  var finalized = false;
  var openingPlaylist = true;
  _HlsCheckpoint? completedCheckpoint;

  void emitProgress({bool force = false}) {
    if (!force && progressClock.elapsedMilliseconds < 180) return;
    progressClock.reset();
    onProgress(
      MediaDownloadProgress(
        downloadedBytes: downloadedBytes,
        totalBytes: totalBytes,
        temporaryPath: currentPath(),
        targetPath: targetManifest.path,
        etag: source.etag,
        lastModified: source.lastModified,
        completedUnits: completedUnits,
        totalUnits: totalUnits,
      ),
    );
  }

  MediaDownloadResult resultFor(
    String message, {
    MediaDownloadOutcome outcome = MediaDownloadOutcome.failed,
    bool keep = true,
  }) => MediaDownloadResult(
    outcome: outcome,
    message: message,
    checkpointUnchanged:
        (outcome == MediaDownloadOutcome.failed ||
            outcome == MediaDownloadOutcome.paused) &&
        openingPlaylist &&
        prior != null &&
        !request.unboundCheckpoint,
    path: targetManifest.path,
    temporaryPath: keep && outcome != MediaDownloadOutcome.completed
        ? currentPath()
        : null,
    bytes: keep ? downloadedBytes : 0,
    totalBytes: keep ? totalBytes : 0,
    etag: source.etag,
    lastModified: source.lastModified,
    completedUnits: keep ? completedUnits : 0,
    totalUnits: keep ? totalUnits : 0,
  );

  // A single task owns its pool. Every playlist/segment still goes through
  // the usual per-request policy and origin-specific header filtering.
  http.Client? client;
  try {
    control.checkActive();
    client = opening?.client ?? clientFactory();
    final playlistValidators = <String, DownloadVersion>{};
    Future<_FetchedPlaylist> load(
      Uri uri,
      String key, [
      DownloadReply? first,
    ]) async {
      final playlist = await _fetchPlaylist(
        uri,
        opening: first,
        credentialOrigin: sourceUri,
        headers: request.headers,
        control: control,
        client: client!,
      );
      final version = playlist.version;
      if (version.etag != null || version.lastModified != null) {
        playlistValidators[key] = version;
      }
      return playlist;
    }

    final root = await load(sourceUri, 'video:0', opening);
    final requestSourceChanged =
        root.version.compare(source) == DownloadRevision.changed;
    var media = root;
    Map<String, String>? variant;
    _AudioTrack? audio;
    for (var depth = 1; ; depth++) {
      final master = _masterSelection(media);
      if (master == null) break;
      if (depth >= 4) throw const _HlsUnsupported('HLS master 清单嵌套层级过深');
      variant = master.attributes;
      audio = master.audio ?? audio;
      media = await load(master.uri, 'video:$depth');
    }
    final workspace = request.unboundCheckpoint ? replacement : temporary;
    final canResume =
        prior != null && !request.unboundCheckpoint && !requestSourceChanged;
    final tracks = [
      _parseMediaPlaylist(media, 'video', workspace, canResume: canResume),
    ];
    if (audio != null) {
      final fetched = await load(audio.uri, 'audio:0');
      if (_masterSelection(fetched) != null) {
        throw const _HlsUnsupported('暂不支持使用 master 清单的独立 HLS 音轨');
      }
      tracks.add(
        _parseMediaPlaylist(fetched, 'audio', workspace, canResume: canResume),
      );
    }
    final items = tracks.expand((track) => track.items).toList(growable: false);
    final fingerprint = sha256
        .convert(
          utf8.encode(items.map((item) => item.fingerprintPart).join('\n')),
        )
        .toString();
    openingPlaylist = false;
    source = request.unboundCheckpoint
        ? root.version
        : root.version.withFallback(source);
    temporary = workspace;
    final checkpoint = _HlsCheckpoint(
      File('${temporary.path}${Platform.pathSeparator}download.json'),
      fingerprint,
      playlistValidators,
      items,
    );
    final fresh = !canResume || !await checkpoint.restore();
    if (fresh && prior != null && await prior.exists()) {
      await prior.delete(recursive: true);
    }

    for (final track in tracks) {
      await track.items.first.finalFile.parent.create(recursive: true);
    }
    totalUnits = items.length;
    if (items.every((item) => item.rangeLength != null)) {
      totalBytes = items.fold(0, (sum, item) => sum + item.rangeLength!);
    }
    if (!fresh) {
      final stored = await downloadPackageFiles(temporary);
      for (final item in items) {
        control.checkActive();
        await item.restore(stored, checkpoint.canReuse(item));
        if (item.complete) completedUnits++;
        downloadedBytes += item.bytes;
      }
    }
    emitProgress(force: true);
    control.checkActive();
    await checkpoint.write();
    try {
      for (final item in items) {
        if (item.complete) continue;
        await _downloadHlsItem(
          item: item,
          headers: headersForNetworkRedirect(
            sourceUri,
            item.uri,
            request.headers,
          ),
          control: control,
          client: client,
          availableBytesProvider: availableBytesProvider,
          checkpoint: checkpoint,
          onProgress: (delta) {
            downloadedBytes += delta;
            emitProgress();
          },
        );
        completedUnits++;
        emitProgress();
        control.checkActive();
      }
    } catch (_) {
      if (control.reason != MediaDownloadStopReason.cancel) {
        await checkpoint.write(interrupted: true);
      }
      rethrow;
    }

    // A pause can also arrive while writing the local manifests or while
    // notifying the caller after the final rename.
    completedCheckpoint = checkpoint;
    for (final track in tracks) {
      control.checkActive();
      final names = <String, String>{};
      for (final item in track.items) {
        if (item.needsMediaName) {
          control.checkActive();
          names[item.originalName] = await item.prepareMediaName();
        }
      }
      final lines = track.rewrittenLines.map((line) => _mediaLine(line, names));
      await track.manifest.writeAsString(
        '${lines.join('\n')}\n',
        encoding: utf8,
        flush: true,
      );
      control.checkActive();
    }
    final rootManifest = File(
      '${temporary.path}${Platform.pathSeparator}index.m3u8',
    );
    await rootManifest.writeAsString(
      _localMasterPlaylist(variant, audio?.attributes),
      encoding: utf8,
      flush: true,
    );
    control.checkActive();
    final packageBytesBeforeCommit = await _verifyHlsPackage(temporary, {
      for (final item in items) item.finalFile.path: item.bytes,
      for (final track in tracks) track.manifest.path: null,
      rootManifest.path: null,
      checkpoint.file.path: null,
    });
    await recoverInterruptedDirectoryCommit(finalDirectory);
    control.checkActive();
    await atomicReplaceDirectory(temporary, finalDirectory);
    finalized = true;
    control.checkActive();
    downloadedBytes = await downloadDirectoryBytes(finalDirectory.path);
    if (downloadedBytes != packageBytesBeforeCommit ||
        !await targetManifest.exists()) {
      throw const _HlsFailure('HLS 离线包完整性校验失败');
    }
    control.checkActive();
    totalBytes = downloadedBytes;
    completedUnits = totalUnits;
    emitProgress(force: true);
    control.checkActive();
    return resultFor('HLS 离线缓存完成', outcome: MediaDownloadOutcome.completed);
  } on DownloadStopped catch (stopped) {
    final cancelled = stopped.reason == MediaDownloadStopReason.cancel;
    if (finalized && await finalDirectory.exists()) {
      if (cancelled) {
        await finalDirectory.delete(recursive: true);
      } else {
        if (await temporary.exists()) {
          await temporary.delete(recursive: true);
        }
        await finalDirectory.rename(temporary.path);
      }
      finalized = false;
    }
    if (cancelled) {
      if (await temporary.exists()) await temporary.delete(recursive: true);
    } else {
      await completedCheckpoint?.write(interrupted: true);
    }
    return resultFor(
      cancelled ? 'HLS 下载已取消' : control.pauseMessage,
      outcome: cancelled
          ? MediaDownloadOutcome.cancelled
          : MediaDownloadOutcome.paused,
      keep: !cancelled,
    );
  } on _HlsUnsupported catch (error) {
    final exists = await temporary.exists();
    final keep =
        exists &&
        (error.preservePartial ||
            request.unboundCheckpoint && identical(prior, temporary));
    if (exists && !keep) await temporary.delete(recursive: true);
    return resultFor(
      error.message,
      outcome: MediaDownloadOutcome.unsupported,
      keep: keep,
    );
  } on InsufficientDownloadSpace catch (error) {
    return resultFor(
      '磁盘空间不足，至少需要 ${downloadSizeLabel(error.requiredBytes)} 可用空间',
    );
  } catch (error) {
    if (finalized && await finalDirectory.exists()) {
      await finalDirectory.delete(recursive: true);
    }
    return resultFor(error is _HlsFailure ? error.message : 'HLS 下载失败，可稍后重试');
  } finally {
    if (opening == null) client?.close();
  }
}

Future<_FetchedPlaylist> _fetchPlaylist(
  Uri uri, {
  DownloadReply? opening,
  required Uri credentialOrigin,
  required Map<String, String> headers,
  required MediaDownloadControl control,
  required http.Client client,
}) async {
  final reply =
      opening ??
      await control.sendDownload(
        client,
        uri,
        headersForNetworkRedirect(credentialOrigin, uri, headers),
      );
  try {
    final response = reply.response;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const _HlsFailure('无法连接该线路，可稍后重试');
    }
    final bytes = <int>[];
    while (true) {
      final chunk = await reply.take();
      if (chunk == null) break;
      final length = bytes.length + chunk.length;
      if (length > 2 * 1024 * 1024) {
        if (bytes.length < 8) bytes.addAll(chunk.take(8 - bytes.length));
        throw _HlsUnsupported(
          '该线路数据异常，已停止下载',
          preservePartial: hasMp4FileHeader(bytes, length),
        );
      }
      bytes.addAll(chunk);
    }
    final text = utf8
        .decode(bytes, allowMalformed: true)
        .replaceFirst('\ufeff', '');
    if (!text.trimLeft().startsWith('#EXTM3U')) {
      throw const _HlsFailure('该线路无法离线下载');
    }
    final reportedUri = reply.reportedUri;
    final effectiveUri = reportedUri.hasScheme
        ? reportedUri
        : (response.request?.url ?? uri).resolveUri(reportedUri);
    return (
      lines: hlsLines(text),
      master: text.contains('#EXT-X-STREAM-INF:'),
      sessionKey: text.contains('#EXT-X-SESSION-KEY:'),
      uri: effectiveUri,
      version: DownloadVersion.response(response),
    );
  } finally {
    await reply.close();
  }
}

typedef _AudioTrack = ({Uri uri, Map<String, String> attributes});

({Uri uri, Map<String, String> attributes, _AudioTrack? audio})?
_masterSelection(_FetchedPlaylist playlist) {
  final lines = playlist.lines;
  if (playlist.sessionKey) {
    for (final line in lines) {
      if (line.startsWith('#EXT-X-SESSION-KEY:')) _validateKey(line);
    }
  }
  if (!playlist.master) return null;
  // Preserve the download preference and the manifest order on equal scores.
  int? best;
  Uri? selected;
  late Map<String, String> chosen;
  for (final (tag, index) in hlsVariants(lines, skipOrphans: true)) {
    final attributes = hlsAttributes(lines[tag]);
    final resolution = attributes['RESOLUTION']?.split('x');
    final width = resolution == null ? 0 : int.tryParse(resolution.first) ?? 0;
    final height = resolution == null || resolution.length < 2
        ? 0
        : int.tryParse(resolution[1]) ?? 0;
    final bandwidth =
        int.tryParse(attributes['AVERAGE-BANDWIDTH'] ?? '') ??
        int.tryParse(attributes['BANDWIDTH'] ?? '') ??
        0;

    final score = width * height * 1000000 + bandwidth;
    if (best == null || score > best) {
      best = score;
      selected = playlist.uri.resolve(lines[index]);
      chosen = attributes;
    }
  }
  if (selected == null) return null;
  _AudioTrack? audio;
  final group = chosen['AUDIO'];
  if (group != null) {
    for (final line in lines) {
      if (!line.startsWith('#EXT-X-MEDIA:')) continue;
      final attrs = hlsAttributes(line);
      final raw = attrs['URI'];
      if (attrs['TYPE'] != 'AUDIO' ||
          (attrs['GROUP-ID'] ?? '') != group ||
          raw == null) {
        continue;
      }
      final track = (uri: playlist.uri.resolve(raw), attributes: attrs);
      if (attrs['DEFAULT'] == 'YES') {
        audio = track;
        break;
      }
      audio ??= track;
    }
  }
  return (uri: selected, attributes: chosen, audio: audio);
}

_HlsTrack _parseMediaPlaylist(
  _FetchedPlaylist playlist,
  String trackName,
  Directory workspace, {
  required bool canResume,
}) {
  final segments = workspace.uri.resolve('$trackName/segments/');
  final output = <String>[];
  final items = <_HlsItem>[];
  final ranges = HlsByteRanges(_HlsFailure.new);
  String? pendingByteRange;
  var hasEndList = false;
  var segmentIndex = 0;
  var mapIndex = 0;
  String addItem(String raw, String? rangeText, {required bool init}) {
    final uri = playlist.uri.resolve(raw);
    final range = ranges.read(rangeText, uri);
    final stem = init
        ? 'init_${(mapIndex++).toString().padLeft(5, '0')}'
        : 'segment_${(segmentIndex++).toString().padLeft(6, '0')}';
    final extension = _extension(uri, fallback: init ? '.mp4' : '.ts');
    final path = 'segments/$stem$extension';
    items.add(
      _HlsItem(
        key: '$trackName:$path',
        needsMediaName: !offlineMediaExtensions.contains(extension),
        uri: uri,
        finalFile: File.fromUri(segments.resolve('$stem$extension')),
        range: range,
      ),
    );
    return path;
  }

  for (final line in playlist.lines) {
    if (line == '#EXT-X-ENDLIST') hasEndList = true;
    if (line.startsWith('#EXT-X-KEY:')) _validateKey(line);
    if (line.startsWith('#EXT-X-PART:') ||
        line.startsWith('#EXT-X-PRELOAD-HINT:')) {
      throw const _HlsUnsupported('暂不支持 Low-Latency HLS 离线缓存');
    }
    if (line.startsWith('#EXT-X-BYTERANGE:')) {
      pendingByteRange = line.substring(line.indexOf(':') + 1).trim();
      continue;
    }
    if (line.startsWith('#EXT-X-MAP:')) {
      final attributes = hlsAttributes(line);
      final raw = attributes['URI'];
      if (raw == null || raw.trim().isEmpty) {
        throw const _HlsFailure('EXT-X-MAP 缺少 URI');
      }
      attributes['URI'] = addItem(
        raw,
        attributes.remove('BYTERANGE'),
        init: true,
      );
      output.add('#EXT-X-MAP:${_serializeAttributes(attributes)}');
    } else if (line.isNotEmpty && !line.startsWith('#')) {
      output.add(addItem(line, pendingByteRange, init: false));
      pendingByteRange = null;
    } else {
      output.add(line);
    }
  }
  if (!hasEndList) {
    // A truncated response may look live. Never append its bytes, and keep
    // the old checkpoint until a complete manifest can validate the revision.
    if (canResume) {
      throw const _HlsFailure('播放清单暂不完整，请稍后重试');
    }
    throw const _HlsUnsupported('直播内容无法离线下载');
  }
  if (items.isEmpty) throw const _HlsFailure('该线路无法离线下载');
  return (
    manifest: File.fromUri(workspace.uri.resolve('$trackName/index.m3u8')),
    rewrittenLines: output,
    items: items,
  );
}

void _validateKey(String line) {
  final attributes = hlsAttributes(line);
  final method = (attributes['METHOD'] ?? '').toUpperCase();
  if (method.isEmpty || method == 'NONE') return;
  if (method.startsWith('SAMPLE-AES')) {
    throw const _HlsUnsupported('该线路受版权保护，无法离线下载');
  }
  throw const _HlsUnsupported('该线路已加密，暂不支持离线下载');
}

Future<void> _downloadHlsItem({
  required _HlsItem item,
  required Map<String, String> headers,
  required MediaDownloadControl control,
  required http.Client client,
  required DownloadAvailableBytesProvider availableBytesProvider,
  required _HlsCheckpoint checkpoint,
  required void Function(int delta) onProgress,
}) async {
  void onBytes(int bytes) {
    final delta = bytes - item.bytes;
    item.bytes = bytes;
    onProgress(delta);
  }

  final finalFile = item.finalFile;
  final partialFile = item.partialFile;
  var existing = item.bytes;
  if (item.rangeLength != null && existing >= item.rangeLength!) {
    await partialFile.delete();
    existing = 0;
    onBytes(0);
  }
  var validator = existing > 0 ? checkpoint.partials[item.key] : null;
  final end = item.rangeLength == null
      ? null
      : item.range!.start + item.rangeLength! - 1;
  Future<DownloadReply> fetch() => control.sendDownload(
    client,
    item.uri,
    headers,
    offset: (item.range?.start ?? 0) + existing,
    end: end,
    previous: validator,
  );

  DownloadReply? reply;
  var writing = validator;

  void requireMedia(DownloadReply prefix) {
    if (prefix.isPlaylist) {
      throw const _HlsUnsupported(
        '该线路返回的是播放清单，无法作为视频分片保存',
        preservePartial: true,
      );
    }
  }

  try {
    reply = await fetch();
    final sameRevision =
        reply.version.compare(validator) == DownloadRevision.same;
    if (existing > 0 &&
        (reply.unsatisfied || (reply.partial && !sameRevision))) {
      await reply.close();
      if (item.rangeLength == null &&
          sameRevision &&
          reply.confirms(existing)) {
        await reply.load(partialFile, existing);
        requireMedia(reply);
        onBytes(existing);
        control.checkActive();
        await atomicReplaceFile(partialFile, finalFile);
        return;
      }
      // A single retry from the start cannot append to an older file.
      await partialFile.delete();
      writing = null;
      existing = 0;
      validator = null;
      onBytes(0);
      reply = await fetch();
    }
    final wasPartial = existing > 0;
    final response = reply.response;
    if (!reply.partial) {
      if (response.statusCode != HttpStatus.ok) {
        throw const _HlsFailure('下载中断，可稍后继续');
      }
      if (end != null) throw const _HlsUnsupported('该线路不支持断点续传');
      existing = 0;
    }
    if (reply.invalidRange) throw const _HlsFailure('该线路无法完成下载');
    final bodyBytes = reply.bodyBytes;
    if (_isUnexpectedHlsItemContentType(response.headers['content-type'])) {
      throw const _HlsFailure('该线路无法完成下载');
    }
    final append = existing > 0;
    final expected = bodyBytes == null ? null : existing + bodyBytes;
    await ensureDownloadCapacity(
      directory: finalFile.parent,
      requiredBytes: bodyBytes ?? 0,
      availableBytesProvider: availableBytesProvider,
    );
    if (append) await reply.load(partialFile, existing);
    await reply.sample();
    control.checkActive();
    requireMedia(reply);
    if (!append && !reply.buffered) throw const _HlsFailure('下载中断，可稍后继续');
    final responseValidator = append
        ? reply.version.withFallback(validator)
        : reply.version;
    checkpoint.observe(item, responseValidator);
    if (!append) {
      if (wasPartial) await partialFile.delete();
      writing = null;
    }
    onBytes(existing);
    await reply.writeTo(partialFile, existing, (bytes) {
      writing = responseValidator;
      onBytes(bytes);
    });
    control.checkActive();
    if (item.bytes == 0 || (expected != null && item.bytes != expected)) {
      throw const _HlsFailure('下载中断，可稍后继续');
    }
    await atomicReplaceFile(partialFile, finalFile);
  } catch (_) {
    if (writing case final version?) checkpoint.pending[item.key] = version;
    rethrow;
  } finally {
    await reply?.close();
  }
}

/// Verify the entire staged directory before it replaces a working package.
/// Null sizes mark generated manifests and metadata which must be nonempty.
Future<int> _verifyHlsPackage(
  Directory folder,
  Map<String, int?> expected,
) async {
  final files = await downloadPackageFiles(folder);
  if (files.length != expected.length) {
    throw const _HlsFailure('HLS 离线包完整性校验失败');
  }
  var total = 0;
  for (final entry in expected.entries) {
    final length = files[entry.key] ?? 0;
    if (length <= 0 || entry.value != null && length != entry.value) {
      throw const _HlsFailure('HLS 离线包完整性校验失败');
    }
    total += length;
  }
  return total;
}

String _localMasterPlaylist(
  Map<String, String>? variant,
  Map<String, String>? audio,
) {
  final attributes = <String, String>{
    ...?variant,
    if (variant?['BANDWIDTH'] == null) 'BANDWIDTH': '1',
  };
  attributes.remove('SUBTITLES');
  if (attributes['CLOSED-CAPTIONS'] != 'NONE') {
    attributes.remove('CLOSED-CAPTIONS');
  }
  if (audio == null) attributes.remove('AUDIO');
  final lines = <String>['#EXTM3U', '#EXT-X-VERSION:3'];
  if (audio != null) {
    final audioAttributes = <String, String>{
      ...audio,
      'URI': 'audio/index.m3u8',
    };
    lines.add('#EXT-X-MEDIA:${_serializeAttributes(audioAttributes)}');
  }
  lines.add('#EXT-X-STREAM-INF:${_serializeAttributes(attributes)}');
  lines.add('video/index.m3u8');
  return '${lines.join('\n')}\n';
}

bool _isUnexpectedHlsItemContentType(String? rawContentType) {
  final contentType = rawContentType?.split(';').first.trim().toLowerCase();
  if (contentType == null || contentType.isEmpty) return false;
  return contentType.startsWith('text/') ||
      contentType.contains('json') ||
      contentType.contains('xml') ||
      contentType.contains('mpegurl');
}

String _serializeAttributes(Map<String, String> attributes) {
  const unquotedKeys = {
    'BANDWIDTH',
    'AVERAGE-BANDWIDTH',
    'RESOLUTION',
    'FRAME-RATE',
    'TYPE',
    'VIDEO-RANGE',
    'HDCP-LEVEL',
    'DEFAULT',
    'AUTOSELECT',
    'FORCED',
    'METHOD',
  };
  return attributes.entries
      .map((entry) {
        final value = entry.value;
        if (unquotedKeys.contains(entry.key) ||
            (entry.key == 'CLOSED-CAPTIONS' && value == 'NONE') ||
            RegExp(r'^\d+(?:\.\d+)?$').hasMatch(value)) {
          return '${entry.key}=$value';
        }
        return '${entry.key}="${value.replaceAll('"', '')}"';
      })
      .join(',');
}

String _mediaLine(String line, Map<String, String> names) {
  if (names.isEmpty) return line;
  if (line.startsWith('#EXT-X-MAP:')) {
    final attributes = hlsAttributes(line);
    final name = names[attributes['URI']];
    if (name != null) {
      attributes['URI'] = name;
      return '#EXT-X-MAP:${_serializeAttributes(attributes)}';
    }
  }
  return names[line] ?? line;
}

String _extension(Uri uri, {required String fallback}) {
  final match = RegExp(r'\.[a-zA-Z0-9]{2,5}$').firstMatch(uri.path);
  return match?.group(0)?.toLowerCase() ?? fallback;
}

typedef _FetchedPlaylist = ({
  List<String> lines,
  Uri uri,
  bool master,
  bool sessionKey,
  DownloadVersion version,
});

typedef _HlsTrack = ({
  File manifest,
  List<String> rewrittenLines,
  List<_HlsItem> items,
});

class _HlsItem {
  _HlsItem({
    required this.key,
    required this.needsMediaName,
    required this.uri,
    required this.finalFile,
    required this.range,
  });
  final String key;
  final bool needsMediaName;
  final Uri uri;
  final HlsByteRange? range;
  File finalFile;
  late final partialFile = File('${finalFile.path}.part');
  int bytes = 0;
  bool complete = false;

  String get originalName => key.substring(key.indexOf(':') + 1);
  String get _stem =>
      finalFile.path.substring(0, finalFile.path.lastIndexOf('.'));

  Future<String> prepareMediaName() async {
    final suffix = await offlineSegmentType(finalFile);
    if (suffix == null) throw const _HlsUnsupported('离线分片不是可识别的媒体文件');
    finalFile = await finalFile.rename('$_stem$suffix');
    return '${originalName.substring(0, originalName.lastIndexOf('.'))}$suffix';
  }

  Future<void> restore(Map<String, int> files, bool reusable) async {
    // A pause or process exit during finalization can leave a mix of old
    // and normalized names. Resume with the original fingerprint and bytes.
    if (needsMediaName && !files.containsKey(finalFile.path)) {
      for (final suffix in const ['.ts', '.mp4', '.aac']) {
        final saved = '$_stem$suffix';
        if (files[saved] case final length?) {
          await File(saved).rename(finalFile.path);
          files[finalFile.path] = length;
          break;
        }
      }
    }
    if (files[finalFile.path] case final length?) {
      if (reusable &&
          length > 0 &&
          (rangeLength == null || rangeLength == length)) {
        complete = true;
        bytes = length;
        return;
      }
      await finalFile.delete();
    }
    if (files[partialFile.path] case final length?) {
      if (reusable) {
        bytes = length;
      } else {
        await partialFile.delete();
      }
    }
  }

  int? get rangeLength => range?.length;
  String get fingerprintPart =>
      '$key|$uri|${range?.start ?? ''}|${rangeLength ?? ''}';
}

/// Within one package, equal source URIs use the same filtered request
/// headers. Use a local item key in metadata so signed URLs stay private.
final class _HlsCheckpoint {
  _HlsCheckpoint(
    this.file,
    this.fingerprint,
    this.playlists,
    Iterable<_HlsItem> items,
  ) {
    final ranged = <Uri, String>{};
    for (final item in items) {
      if (item.range != null) ranged[item.uri] = item.key;
    }
    if (ranged.isNotEmpty) {
      for (final item in items) {
        if (ranged[item.uri] case final key? when key != item.key) {
          _shared[item.uri] = key;
        }
      }
    }
  }

  final File file;
  final String fingerprint;
  final Map<String, DownloadVersion> playlists;
  final _shared = <Uri, String>{};
  final _resources = <String, DownloadVersion>{};
  final partials = <String, DownloadVersion>{};
  final pending = <String, DownloadVersion>{};

  bool canReuse(_HlsItem item) {
    final key = _shared[item.uri];
    return key == null || _resources.containsKey(key);
  }

  void observe(_HlsItem item, DownloadVersion current) {
    final key = _shared[item.uri];
    if (key == null) return;
    final prior = _resources[key];
    if (current.compare(prior) == DownloadRevision.changed) {
      _resources.remove(key);
      throw const _HlsFailure('分片所属文件已更新，请重新下载');
    }
    _resources[key] = current.withFallback(prior);
  }

  static Map<String, DownloadVersion> _versions(Object? json) => {
    if (json is Map)
      for (final entry in json.entries)
        if (entry.value case final Map value)
          entry.key.toString(): DownloadVersion(
            value['etag']?.toString(),
            value['lastModified']?.toString(),
            int.tryParse(value['total']?.toString() ?? ''),
          ),
  };

  Future<bool> restore() async {
    await recoverInterruptedFileCommit(file);
    if (!await file.exists()) return false;
    try {
      final saved = jsonDecode(await file.readAsString());
      if (saved is! Map || saved['fingerprint'] != fingerprint) return false;
      final previous = _versions(saved['playlistValidators']);
      for (final entry in playlists.entries) {
        if (entry.value.compare(previous[entry.key]) ==
            DownloadRevision.changed) {
          return false;
        }
      }
      for (final entry in previous.entries) {
        playlists[entry.key] =
            playlists[entry.key]?.withFallback(entry.value) ?? entry.value;
      }
      partials.addAll(_versions(saved['validators']));
      _resources.addAll(_versions(saved['rangeValidators']));
      return true;
    } on FormatException {
      return false;
    }
  }

  // Clear resume claims before mutating files. On interruption retain
  // one partial and the versions shared by adjacent byte ranges. No disk
  // write per segment. An abrupt exit restarts only unproven ranges.
  Future<void> write({bool interrupted = false}) async {
    if (interrupted && pending.isEmpty && _resources.isEmpty) return;
    await writeDownloadCheckpoint(file, {
      'version': 2,
      'fingerprint': fingerprint,
      'playlistValidators': playlists,
      'validators': interrupted ? pending : const <String, DownloadVersion>{},
      if (interrupted && _resources.isNotEmpty) 'rangeValidators': _resources,
    });
  }
}

class _HlsUnsupported implements Exception {
  const _HlsUnsupported(this.message, {this.preservePartial = false});
  final bool preservePartial;

  final String message;
}

class _HlsFailure implements Exception {
  const _HlsFailure(this.message);

  final String message;

  @override
  String toString() => message;
}
