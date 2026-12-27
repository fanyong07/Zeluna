import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/network/network_security.dart';
import '../playback/hls_byte_range.dart';
import 'media_download_backend.dart';
import 'media_download_kind.dart';
import 'media_download_result.dart';
import 'media_download_storage_io.dart';

/// Root response already opened under the same request policy. The caller
/// owns the client and supplies the unconsumed reader plus the sampled bytes.
typedef HlsDownloadOpening = ({
  http.Client client,
  http.StreamedResponse response,
  StreamIterator<List<int>> reader,
  List<int> prefix,
});

Future<MediaDownloadResult> downloadHlsMedia({
  HlsDownloadOpening? opening,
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
  var temporary =
      await managedDownloadDirectory(root, request.temporaryPath) ??
      Directory('${root.path}${Platform.pathSeparator}$safeId.hls.part');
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
  String? sourceEtag = request.etag;
  String? sourceLastModified = request.lastModified;
  final progressClock = Stopwatch()..start();
  var finalized = false;

  void emitProgress({bool force = false}) {
    if (!force && progressClock.elapsedMilliseconds < 180) return;
    progressClock.reset();
    onProgress(
      MediaDownloadProgress(
        downloadedBytes: downloadedBytes,
        totalBytes: totalBytes,
        temporaryPath: temporary.path,
        targetPath: targetManifest.path,
        etag: sourceEtag,
        lastModified: sourceLastModified,
        completedUnits: completedUnits,
        totalUnits: totalUnits,
      ),
    );
  }

  MediaDownloadResult incomplete(
    String message, {
    MediaDownloadOutcome outcome = MediaDownloadOutcome.failed,
    bool keep = true,
  }) => MediaDownloadResult(
    outcome: outcome,
    message: message,
    path: targetManifest.path,
    temporaryPath: keep ? temporary.path : null,
    bytes: keep ? downloadedBytes : 0,
    totalBytes: keep ? totalBytes : 0,
    etag: sourceEtag,
    lastModified: sourceLastModified,
    completedUnits: keep ? completedUnits : 0,
    totalUnits: keep ? totalUnits : 0,
  );

  void throwIfStopped() {
    if (control.isStopped) throw _HlsStopped(control.reason!);
  }

  // A single task owns its pool. Every playlist/segment still goes through
  // the usual per-request policy and origin-specific header filtering.
  http.Client? client;
  try {
    throwIfStopped();
    client = opening?.client ?? clientFactory();
    final selection = await _resolveHlsSelection(
      sourceUri,
      opening: opening,
      credentialOrigin: sourceUri,
      headers: request.headers,
      control: control,
      client: client,
    );
    final requestSourceValidator = _validatorOrNull(
      request.etag,
      request.lastModified,
    );
    final currentSourceValidator = _validatorOrNull(
      selection.sourceEtag,
      selection.sourceLastModified,
    );
    final requestSourceChanged = _validatorChanged(
      requestSourceValidator,
      currentSourceValidator,
    );
    sourceEtag = selection.sourceEtag ?? sourceEtag;
    sourceLastModified = selection.sourceLastModified ?? sourceLastModified;
    final video = _parseMediaPlaylist(
      selection.video.text,
      selection.video.uri,
      trackName: 'video',
    );
    _HlsTrack? audio;
    final playlistValidators = <String, _HlsValidator>{
      ...selection.playlistValidators,
    };
    if (selection.audio != null) {
      final fetchedAudio = await _fetchPlaylist(
        selection.audio!.uri!,
        credentialOrigin: sourceUri,
        headers: request.headers,
        control: control,
        client: client,
      );
      final audioValidator = _validatorOrNull(
        fetchedAudio.etag,
        fetchedAudio.lastModified,
      );
      if (audioValidator != null) {
        playlistValidators['audio:0'] = audioValidator;
      }
      if (_parseMaster(fetchedAudio.text, fetchedAudio.uri) != null) {
        throw const _HlsUnsupported('暂不支持使用 master 清单的独立 HLS 音轨');
      }
      audio = _parseMediaPlaylist(
        fetchedAudio.text,
        fetchedAudio.uri,
        trackName: 'audio',
      );
    }
    final tracks = [video, ?audio];
    final fingerprint = sha256
        .convert(
          utf8.encode(
            tracks
                .expand((track) => track.items)
                .map((item) => item.fingerprintPart)
                .join('\n'),
          ),
        )
        .toString();
    final metadataFile = File(
      '${temporary.path}${Platform.pathSeparator}download.json',
    );
    var metadata = await _readMetadata(metadataFile);
    final playlistValidatorChanged =
        metadata != null &&
        _playlistValidatorsChanged(
          metadata.playlistValidators,
          playlistValidators,
        );
    final fresh =
        metadata == null ||
        metadata.fingerprint != fingerprint ||
        requestSourceChanged ||
        playlistValidatorChanged;
    if (fresh) {
      if (await temporary.exists()) await temporary.delete(recursive: true);
      temporary = Directory(temporary.path);
      await temporary.create(recursive: true);
      metadata = _HlsMetadata(
        fingerprint: fingerprint,
        playlistValidators: playlistValidators,
      );
    } else {
      metadata = metadata.withPlaylistValidators(playlistValidators);
    }
    // Final segments are already atomically renamed. Only the interrupted
    // segment needs a revision for a future range request. Clear the previous
    // checkpoint before writing new bytes. A hard crash then restarts that
    // segment without splicing new bytes onto an unverified prefix.
    final previousValidators = metadata.validators;
    final checkpoint = _HlsMetadata(
      fingerprint: fingerprint,
      playlistValidators: metadata.playlistValidators,
    );

    final itemFiles = <_HlsItem, ({File finalFile, File partialFile})>{};
    for (final track in tracks) {
      final trackDirectory = Directory(
        '${temporary.path}${Platform.pathSeparator}${track.name}',
      );
      final segmentDirectory = Directory(
        '${trackDirectory.path}${Platform.pathSeparator}segments',
      );
      await segmentDirectory.create(recursive: true);
      for (final item in track.items) {
        final finalFile = File(
          '${trackDirectory.path}${Platform.pathSeparator}${item.localPath.replaceAll('/', Platform.pathSeparator)}',
        );
        itemFiles[item] = (
          finalFile: finalFile,
          partialFile: File('${finalFile.path}.part'),
        );
      }
    }

    totalUnits = itemFiles.length;
    final knownLengths = itemFiles.keys
        .map((item) => item.rangeLength)
        .toList();
    totalBytes = knownLengths.every((length) => length != null)
        ? knownLengths.whereType<int>().fold(0, (sum, length) => sum + length)
        : 0;
    final completed = <_HlsItem, int>{};
    final partials = <_HlsItem, int>{};
    if (!fresh) {
      for (final entry in itemFiles.entries) {
        throwIfStopped();
        final item = entry.key;
        final files = entry.value;
        if (await files.finalFile.exists()) {
          final bytes = await files.finalFile.length();
          if (bytes > 0 &&
              (item.rangeLength == null || item.rangeLength == bytes)) {
            completed[item] = bytes;
            completedUnits++;
            downloadedBytes += bytes;
            continue;
          }
          await files.finalFile.delete();
        }
        if (await files.partialFile.exists()) {
          final bytes = await files.partialFile.length();
          partials[item] = bytes;
          downloadedBytes += bytes;
        }
      }
    }
    emitProgress(force: true);
    throwIfStopped();
    await writeDownloadCheckpoint(metadataFile, checkpoint.toJson());

    for (final entry in itemFiles.entries) {
      final item = entry.key;
      final files = entry.value;
      if (completed.containsKey(item)) continue;
      var recordedForItem = partials[item] ?? 0;
      final validator = previousValidators[item.key];
      final result = await _downloadHlsItem(
        item: item,
        finalFile: files.finalFile,
        partialFile: files.partialFile,
        existing: recordedForItem,
        headers: headersForNetworkRedirect(
          sourceUri,
          item.uri,
          request.headers,
        ),
        control: control,
        client: client,
        availableBytesProvider: availableBytesProvider,
        validator: validator,
        onInterrupted: (next) => writeDownloadCheckpoint(
          metadataFile,
          checkpoint.withValidator(item.key, next).toJson(),
        ),
        onBytes: (bytes) {
          downloadedBytes += bytes - recordedForItem;
          recordedForItem = bytes;
          emitProgress();
        },
      );
      downloadedBytes += result.bytes - recordedForItem;
      completed[item] = result.bytes;
      completedUnits++;
      emitProgress();
      throwIfStopped();
    }

    for (final track in tracks) {
      throwIfStopped();
      final playlist = File(
        '${temporary.path}${Platform.pathSeparator}${track.name}${Platform.pathSeparator}index.m3u8',
      );
      await playlist.writeAsString(
        '${track.rewrittenLines.join('\n')}\n',
        encoding: utf8,
        flush: true,
      );
      throwIfStopped();
    }
    final rootManifest = File(
      '${temporary.path}${Platform.pathSeparator}index.m3u8',
    );
    await rootManifest.writeAsString(
      _localMasterPlaylist(selection, hasAudio: audio != null),
      encoding: utf8,
      flush: true,
    );
    throwIfStopped();
    final packageBytesBeforeCommit = await _verifyHlsPackage(temporary, {
      for (final entry in itemFiles.entries)
        entry.value.finalFile.path: completed[entry.key]!,
    });
    await recoverInterruptedDirectoryCommit(finalDirectory);
    throwIfStopped();
    await atomicReplaceDirectory(temporary, finalDirectory);
    finalized = true;
    throwIfStopped();
    downloadedBytes = await downloadDirectoryBytes(finalDirectory.path);
    if (downloadedBytes != packageBytesBeforeCommit ||
        !await targetManifest.exists()) {
      throw const _HlsFailure('HLS 离线包完整性校验失败');
    }
    throwIfStopped();
    totalBytes = downloadedBytes;
    completedUnits = totalUnits;
    emitProgress(force: true);
    throwIfStopped();
    return MediaDownloadResult(
      outcome: MediaDownloadOutcome.completed,
      message: 'HLS 离线缓存完成',
      path: targetManifest.path,
      temporaryPath: null,
      bytes: downloadedBytes,
      totalBytes: totalBytes,
      etag: sourceEtag,
      lastModified: sourceLastModified,
      completedUnits: completedUnits,
      totalUnits: totalUnits,
    );
  } on _HlsStopped catch (stopped) {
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
    if (cancelled && await temporary.exists()) {
      await temporary.delete(recursive: true);
    }
    return incomplete(
      cancelled ? 'HLS 下载已取消' : 'HLS 下载已暂停',
      outcome: cancelled
          ? MediaDownloadOutcome.cancelled
          : MediaDownloadOutcome.paused,
      keep: !cancelled,
    );
  } on _HlsUnsupported catch (error) {
    final exists = await temporary.exists();
    final keep = error.preservePartial && exists;
    if (exists && !keep) await temporary.delete(recursive: true);
    return incomplete(
      error.message,
      outcome: MediaDownloadOutcome.unsupported,
      keep: keep,
    );
  } on InsufficientDownloadSpace catch (error) {
    return incomplete(
      '磁盘空间不足，至少需要 ${downloadSizeLabel(error.requiredBytes)} 可用空间',
    );
  } on _HlsFailure catch (error) {
    if (finalized && await finalDirectory.exists()) {
      await finalDirectory.delete(recursive: true);
      finalized = false;
    }
    return incomplete(error.message);
  } catch (_) {
    if (finalized && await finalDirectory.exists()) {
      await finalDirectory.delete(recursive: true);
      finalized = false;
    }
    return incomplete('HLS 下载失败，可稍后重试');
  } finally {
    if (opening == null) client?.close();
  }
}

Future<_HlsSelection> _resolveHlsSelection(
  Uri source, {
  HlsDownloadOpening? opening,
  required Uri credentialOrigin,
  required Map<String, String> headers,
  required MediaDownloadControl control,
  required http.Client client,
}) async {
  var fetched = await _fetchPlaylist(
    source,
    opening: opening,
    credentialOrigin: credentialOrigin,
    headers: headers,
    control: control,
    client: client,
  );
  final sourceEtag = fetched.etag;
  final sourceLastModified = fetched.lastModified;
  final playlistValidators = <String, _HlsValidator>{};
  var playlistIndex = 0;

  void recordPlaylistValidator(_FetchedPlaylist playlist) {
    final validator = _validatorOrNull(playlist.etag, playlist.lastModified);
    if (validator != null) {
      playlistValidators['video:$playlistIndex'] = validator;
    }
    playlistIndex++;
  }

  recordPlaylistValidator(fetched);
  Map<String, String>? variantAttributes;
  _HlsRendition? audio;
  for (var depth = 0; depth < 4; depth++) {
    final master = _parseMaster(fetched.text, fetched.uri);
    if (master == null) {
      return _HlsSelection(
        video: fetched,
        variantAttributes: variantAttributes,
        audio: audio,
        sourceEtag: sourceEtag,
        sourceLastModified: sourceLastModified,
        playlistValidators: playlistValidators,
      );
    }
    final variant = master.variants.reduce(
      (left, right) => left.score >= right.score ? left : right,
    );
    variantAttributes = variant.attributes;
    final audioGroup = variant.attributes['AUDIO'];
    if (audioGroup != null) {
      final matching = master.renditions
          .where(
            (item) =>
                item.type == 'AUDIO' &&
                item.groupId == audioGroup &&
                item.uri != null,
          )
          .toList();
      if (matching.isNotEmpty) {
        audio = matching.firstWhere(
          (item) => item.attributes['DEFAULT'] == 'YES',
          orElse: () => matching.first,
        );
      }
    }
    fetched = await _fetchPlaylist(
      variant.uri,
      credentialOrigin: credentialOrigin,
      headers: headers,
      control: control,
      client: client,
    );
    recordPlaylistValidator(fetched);
  }
  throw const _HlsUnsupported('HLS master 清单嵌套层级过深');
}

Future<_FetchedPlaylist> _fetchPlaylist(
  Uri uri, {
  HlsDownloadOpening? opening,
  required Uri credentialOrigin,
  required Map<String, String> headers,
  required MediaDownloadControl control,
  required http.Client client,
}) async {
  StreamIterator<List<int>>? iterator;
  try {
    if (control.isStopped) throw _HlsStopped(control.reason!);
    final request = http.Request('GET', uri)
      ..headers.addAll(
        downloadRequestHeaders(
          headersForNetworkRedirect(credentialOrigin, uri, headers),
        ),
      );
    final responseOrStop =
        opening?.response ??
        await control.untilStopped(
          client.send(request).timeout(const Duration(seconds: 30)),
        );
    if (responseOrStop is MediaDownloadStopReason) {
      throw _HlsStopped(responseOrStop);
    }
    final response = responseOrStop as http.StreamedResponse;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const _HlsFailure('无法连接该线路，可稍后重试');
    }
    final bytes = <int>[];
    iterator =
        opening?.reader ??
        StreamIterator<List<int>>(
          response.stream.timeout(const Duration(seconds: 30)),
        );
    List<int>? first = opening?.prefix;
    while (true) {
      final nextOrStop = first == null
          ? await control.untilStopped(iterator.moveNext())
          : true;
      if (nextOrStop is MediaDownloadStopReason) {
        throw _HlsStopped(nextOrStop);
      }
      if (nextOrStop == false) break;
      bytes.addAll(first ?? iterator.current);
      first = null;
      if (bytes.length > 2 * 1024 * 1024) {
        throw _HlsUnsupported(
          '该线路数据异常，已停止下载',
          preservePartial: hasMp4FileHeader(bytes, bytes.length),
        );
      }
    }
    final text = utf8
        .decode(bytes, allowMalformed: true)
        .replaceFirst('\ufeff', '');
    if (!text.trimLeft().startsWith('#EXTM3U')) {
      throw const _HlsFailure('该线路无法离线下载');
    }
    final reportedUri = switch (response) {
      http.BaseResponseWithUrl(:final url) => url,
      _ => response.request?.url ?? uri,
    };
    final effectiveUri = reportedUri.hasScheme
        ? reportedUri
        : (response.request?.url ?? uri).resolveUri(reportedUri);
    return _FetchedPlaylist(
      text: text,
      uri: effectiveUri,
      etag: response.headers['etag'],
      lastModified: response.headers['last-modified'],
    );
  } finally {
    await iterator?.cancel();
  }
}

_HlsMaster? _parseMaster(String text, Uri baseUri) {
  final lines = const LineSplitter().convert(text);
  final variants = <_HlsVariant>[];
  final renditions = <_HlsRendition>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.startsWith('#EXT-X-SESSION-KEY:')) {
      _validateKey(line.substring(line.indexOf(':') + 1));
    }
    if (line.startsWith('#EXT-X-MEDIA:')) {
      final attributes = _parseAttributes(
        line.substring(line.indexOf(':') + 1),
      );
      final uriText = attributes['URI'];
      renditions.add(
        _HlsRendition(
          type: attributes['TYPE'] ?? '',
          groupId: attributes['GROUP-ID'] ?? '',
          uri: uriText == null ? null : baseUri.resolve(uriText),
          attributes: attributes,
        ),
      );
    }
    if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
    final attributes = _parseAttributes(line.substring(line.indexOf(':') + 1));
    String? uriText;
    for (var j = i + 1; j < lines.length; j++) {
      final candidate = lines[j].trim();
      if (candidate.isEmpty) continue;
      if (candidate.startsWith('#')) break;
      uriText = candidate;
      i = j;
      break;
    }
    if (uriText == null) continue;
    variants.add(
      _HlsVariant(uri: baseUri.resolve(uriText), attributes: attributes),
    );
  }
  if (variants.isEmpty) return null;
  return _HlsMaster(variants: variants, renditions: renditions);
}

_HlsTrack _parseMediaPlaylist(
  String text,
  Uri baseUri, {
  required String trackName,
}) {
  final lines = const LineSplitter().convert(text);
  final output = <String>[];
  final items = <_HlsItem>[];
  final ranges = HlsByteRanges(_HlsFailure.new);
  String? pendingByteRange;
  var hasEndList = false;
  var segmentIndex = 0;
  var mapIndex = 0;
  for (final rawLine in lines) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      output.add('');
      continue;
    }
    if (line == '#EXT-X-ENDLIST') hasEndList = true;
    if (line.startsWith('#EXT-X-KEY:')) {
      _validateKey(line.substring(line.indexOf(':') + 1));
      output.add(line);
      continue;
    }
    if (line.startsWith('#EXT-X-SESSION-KEY:')) {
      _validateKey(line.substring(line.indexOf(':') + 1));
      output.add(line);
      continue;
    }
    if (line.startsWith('#EXT-X-PART:') ||
        line.startsWith('#EXT-X-PRELOAD-HINT:')) {
      throw const _HlsUnsupported('暂不支持 Low-Latency HLS 离线缓存');
    }
    if (line.startsWith('#EXT-X-BYTERANGE:')) {
      pendingByteRange = line.substring(line.indexOf(':') + 1).trim();
      continue;
    }
    if (line.startsWith('#EXT-X-MAP:')) {
      final attributes = _parseAttributes(
        line.substring(line.indexOf(':') + 1),
      );
      final uriText = attributes['URI'];
      if (uriText == null || uriText.trim().isEmpty) {
        throw const _HlsFailure('EXT-X-MAP 缺少 URI');
      }
      final uri = baseUri.resolve(uriText);
      final range = ranges.read(attributes['BYTERANGE'], uri);
      final localPath =
          'segments/init_${mapIndex.toString().padLeft(5, '0')}${_extension(uri, fallback: '.mp4')}';
      mapIndex++;
      items.add(
        _HlsItem(
          key: '$trackName:$localPath',
          uri: uri,
          localPath: localPath,
          rangeStart: range?.start,
          rangeLength: range?.length,
        ),
      );
      attributes['URI'] = localPath;
      attributes.remove('BYTERANGE');
      output.add('#EXT-X-MAP:${_serializeAttributes(attributes)}');
      continue;
    }
    if (!line.startsWith('#')) {
      final uri = baseUri.resolve(line);
      final range = ranges.read(pendingByteRange, uri);
      pendingByteRange = null;
      final localPath =
          'segments/segment_${segmentIndex.toString().padLeft(6, '0')}${_extension(uri, fallback: '.ts')}';
      segmentIndex++;
      items.add(
        _HlsItem(
          key: '$trackName:$localPath',
          uri: uri,
          localPath: localPath,
          rangeStart: range?.start,
          rangeLength: range?.length,
        ),
      );
      output.add(localPath);
      continue;
    }
    output.add(line);
  }
  if (!hasEndList) {
    throw const _HlsUnsupported('直播内容无法离线下载');
  }
  if (items.isEmpty) throw const _HlsFailure('该线路无法离线下载');
  return _HlsTrack(name: trackName, rewrittenLines: output, items: items);
}

void _validateKey(String rawAttributes) {
  final attributes = _parseAttributes(rawAttributes);
  final method = (attributes['METHOD'] ?? '').toUpperCase();
  if (method.isEmpty || method == 'NONE') return;
  if (method == 'AES-128') {
    throw const _HlsUnsupported('该线路已加密，暂不支持离线下载');
  }
  if (method.startsWith('SAMPLE-AES')) {
    throw const _HlsUnsupported('该线路受版权保护，无法离线下载');
  }
  throw const _HlsUnsupported('该线路已加密，暂不支持离线下载');
}

Future<_HlsItemResult> _downloadHlsItem({
  required _HlsItem item,
  required File finalFile,
  required File partialFile,
  required int existing,
  required Map<String, String> headers,
  required MediaDownloadControl control,
  required http.Client client,
  required DownloadAvailableBytesProvider availableBytesProvider,
  required _HlsValidator? validator,
  required Future<void> Function(_HlsValidator validator) onInterrupted,
  required void Function(int bytes) onBytes,
  int attempt = 0,
}) async {
  if (item.rangeLength != null && existing >= item.rangeLength!) {
    await partialFile.delete();
    existing = 0;
    onBytes(0);
  }
  final requestHeaders = downloadRequestHeaders(headers);
  final absoluteStart = (item.rangeStart ?? 0) + existing;
  final needsRange = item.rangeLength != null || existing > 0;
  if (needsRange) {
    final end = item.rangeLength == null
        ? ''
        : '${item.rangeStart! + item.rangeLength! - 1}';
    requestHeaders['Range'] = 'bytes=$absoluteStart-$end';
    final ifRange = downloadIfRange(validator?.etag, validator?.lastModified);
    if (ifRange != null) requestHeaders['If-Range'] = ifRange;
  }

  StreamIterator<List<int>>? iterator;
  IOSink? sink;
  var writing = existing > 0 ? validator : null;
  final prefix = DownloadPrefix();

  void requireMedia() {
    if (prefix.isPlaylist) {
      throw const _HlsUnsupported(
        '该线路返回的是播放清单，无法作为视频分片保存',
        preservePartial: true,
      );
    }
  }

  try {
    if (control.isStopped) throw _HlsStopped(control.reason!);
    final request = http.Request('GET', item.uri)
      ..headers.addAll(requestHeaders);
    final responseOrStop = await control.untilStopped(
      client.send(request).timeout(const Duration(seconds: 30)),
    );
    if (responseOrStop is MediaDownloadStopReason) {
      throw _HlsStopped(responseOrStop);
    }
    final response = responseOrStop as http.StreamedResponse;
    final responseValidator = _HlsValidator(
      etag: response.headers['etag'],
      lastModified: response.headers['last-modified'],
    );
    final sameRevision =
        downloadRevisionMatches(validator?.etag, responseValidator.etag) &&
        !_validatorChanged(validator, responseValidator);
    if (existing > 0 &&
        (response.statusCode == HttpStatus.requestedRangeNotSatisfiable ||
            (response.statusCode == HttpStatus.partialContent &&
                !sameRevision))) {
      await response.stream.listen(null).cancel();
      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          item.rangeLength == null &&
          sameRevision &&
          downloadUnsatisfiedLength(response.headers['content-range']) ==
              existing) {
        await prefix.load(partialFile, existing);
        requireMedia();
        onBytes(existing);
        if (control.isStopped) throw _HlsStopped(control.reason!);
        await atomicReplaceFile(partialFile, finalFile);
        return _HlsItemResult(bytes: existing);
      }
      if (attempt >= 1) throw const _HlsFailure('该线路无法完成下载');
      await partialFile.delete();
      writing = null;
      onBytes(0);
      if (control.isStopped) throw _HlsStopped(control.reason!);
      return _downloadHlsItem(
        item: item,
        finalFile: finalFile,
        partialFile: partialFile,
        existing: 0,
        headers: headers,
        control: control,
        client: client,
        availableBytesProvider: availableBytesProvider,
        validator: null,
        onInterrupted: onInterrupted,
        onBytes: onBytes,
        attempt: attempt + 1,
      );
    }
    var bodyBytes = response.contentLength;
    if (response.statusCode == HttpStatus.partialContent) {
      bodyBytes = downloadRangeBytes(
        response.headers['content-range'],
        offset: absoluteStart,
        contentLength: bodyBytes,
        requestedEnd: item.rangeLength == null
            ? null
            : item.rangeStart! + item.rangeLength! - 1,
      );
      if (bodyBytes == null) {
        throw const _HlsFailure('该线路无法完成下载');
      }
    } else if (needsRange && response.statusCode == HttpStatus.ok) {
      if (item.rangeLength != null) {
        throw const _HlsUnsupported('该线路不支持断点续传');
      }
      existing = 0;
    } else if (response.statusCode != HttpStatus.ok &&
        response.statusCode != HttpStatus.partialContent) {
      throw const _HlsFailure('下载中断，可稍后继续');
    }
    if (_isUnexpectedHlsItemContentType(response.headers['content-type'])) {
      throw const _HlsFailure('该线路无法完成下载');
    }
    final append =
        existing > 0 && response.statusCode == HttpStatus.partialContent;
    final expected = bodyBytes == null ? null : existing + bodyBytes;
    await ensureDownloadCapacity(
      directory: finalFile.parent,
      requiredBytes: bodyBytes ?? 0,
      availableBytesProvider: availableBytesProvider,
    );
    if (append) await prefix.load(partialFile, existing);
    iterator = StreamIterator<List<int>>(
      response.stream.timeout(const Duration(seconds: 30)),
    );
    var first = await prefix.sample(iterator, control, length: bodyBytes);
    if (control.isStopped) throw _HlsStopped(control.reason!);
    requireMedia();
    if (!append && first == null) throw const _HlsFailure('下载中断，可稍后继续');
    if (!append) writing = null;
    final output = partialFile.openWrite(
      mode: append ? FileMode.append : FileMode.write,
    );
    sink = output;
    var downloaded = existing;
    onBytes(downloaded);
    while (true) {
      final nextOrStop = first == null
          ? await control.untilStopped(iterator.moveNext())
          : control.reason ?? true;
      if (nextOrStop is MediaDownloadStopReason) {
        await iterator.cancel();
        await output.flush();
        await output.close();
        sink = null;
        if (nextOrStop == MediaDownloadStopReason.cancel &&
            await partialFile.exists()) {
          await partialFile.delete();
        }
        throw _HlsStopped(nextOrStop);
      }
      if (nextOrStop == false) break;
      final chunk = first ?? iterator.current;
      first = null;
      output.add(chunk);
      writing = responseValidator;
      downloaded += chunk.length;
      onBytes(downloaded);
    }
    await output.flush();
    await output.close();
    sink = null;
    if (control.isStopped) throw _HlsStopped(control.reason!);
    if (downloaded == 0 || (expected != null && downloaded != expected)) {
      throw const _HlsFailure('下载中断，可稍后继续');
    }
    if (control.isStopped) throw _HlsStopped(control.reason!);
    await atomicReplaceFile(partialFile, finalFile);
    return _HlsItemResult(bytes: downloaded);
  } catch (_) {
    if (writing != null && control.reason != MediaDownloadStopReason.cancel) {
      await onInterrupted(writing);
    }
    rethrow;
  } finally {
    await iterator?.cancel();
    await sink?.close();
  }
}

Future<int> _verifyHlsPackage(
  Directory temporary,
  Map<String, int> segmentLengths,
) => Isolate.run(() {
  var total = 0;
  for (final entry in segmentLengths.entries) {
    final file = File(entry.key);
    if (!file.existsSync() || File('${entry.key}.part').existsSync()) {
      throw const _HlsFailure('下载中断，可稍后继续');
    }
    final length = file.lengthSync();
    if (length <= 0 || length != entry.value) {
      throw const _HlsFailure('该线路无法完成下载');
    }
    total += length;
  }
  for (final track in const ['video', 'audio']) {
    final manifest = File(
      '${temporary.path}${Platform.pathSeparator}$track${Platform.pathSeparator}index.m3u8',
    );
    if (manifest.existsSync()) total += manifest.lengthSync();
  }
  final rootManifest = File(
    '${temporary.path}${Platform.pathSeparator}index.m3u8',
  );
  if (!rootManifest.existsSync()) {
    throw const _HlsFailure('HLS 离线包缺少主清单');
  }
  total += rootManifest.lengthSync();
  final metadata = File(
    '${temporary.path}${Platform.pathSeparator}download.json',
  );
  if (metadata.existsSync()) total += metadata.lengthSync();
  return total;
});

String _localMasterPlaylist(_HlsSelection selection, {required bool hasAudio}) {
  final attributes = <String, String>{
    ...?selection.variantAttributes,
    if (selection.variantAttributes?['BANDWIDTH'] == null) 'BANDWIDTH': '1',
  };
  attributes.remove('SUBTITLES');
  if (attributes['CLOSED-CAPTIONS'] != 'NONE') {
    attributes.remove('CLOSED-CAPTIONS');
  }
  if (!hasAudio) attributes.remove('AUDIO');
  final lines = <String>['#EXTM3U', '#EXT-X-VERSION:3'];
  if (hasAudio && selection.audio != null) {
    final audioAttributes = <String, String>{
      ...selection.audio!.attributes,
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

Map<String, String> _parseAttributes(String value) {
  final result = <String, String>{};
  final parts = <String>[];
  var quoted = false;
  var start = 0;
  for (var index = 0; index < value.length; index++) {
    final char = value[index];
    if (char == '"') quoted = !quoted;
    if (char == ',' && !quoted) {
      parts.add(value.substring(start, index));
      start = index + 1;
    }
  }
  parts.add(value.substring(start));
  for (final part in parts) {
    final equals = part.indexOf('=');
    if (equals <= 0) continue;
    final key = part.substring(0, equals).trim().toUpperCase();
    var item = part.substring(equals + 1).trim();
    if (item.length >= 2 && item.startsWith('"') && item.endsWith('"')) {
      item = item.substring(1, item.length - 1);
    }
    result[key] = item;
  }
  return result;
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

String _extension(Uri uri, {required String fallback}) {
  final match = RegExp(r'\.[a-zA-Z0-9]{2,5}$').firstMatch(uri.path);
  return match?.group(0)?.toLowerCase() ?? fallback;
}

bool _validatorChanged(_HlsValidator? previous, _HlsValidator? current) {
  if (previous == null || current == null) return false;
  final previousEtag = _nonBlank(previous.etag);
  final currentEtag = _nonBlank(current.etag);
  final previousModified = _nonBlank(previous.lastModified);
  final currentModified = _nonBlank(current.lastModified);
  return (previousEtag != null &&
          currentEtag != null &&
          previousEtag != currentEtag) ||
      (previousModified != null &&
          currentModified != null &&
          previousModified != currentModified);
}

bool _playlistValidatorsChanged(
  Map<String, _HlsValidator> previous,
  Map<String, _HlsValidator> current,
) {
  for (final entry in current.entries) {
    if (_validatorChanged(previous[entry.key], entry.value)) return true;
  }
  return false;
}

_HlsValidator? _validatorOrNull(String? etag, String? lastModified) {
  final normalizedEtag = _nonBlank(etag);
  final normalizedModified = _nonBlank(lastModified);
  if (normalizedEtag == null && normalizedModified == null) return null;
  return _HlsValidator(etag: normalizedEtag, lastModified: normalizedModified);
}

String? _nonBlank(String? value) {
  final normalized = value?.trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
}

Future<_HlsMetadata?> _readMetadata(File file) async {
  await recoverInterruptedFileCommit(file);
  if (!await file.exists()) return null;
  try {
    final decoded = jsonDecode(await file.readAsString());
    return decoded is Map
        ? _HlsMetadata.fromJson(decoded.cast<String, dynamic>())
        : null;
  } on FormatException {
    return null;
  }
}

class _FetchedPlaylist {
  const _FetchedPlaylist({
    required this.text,
    required this.uri,
    this.etag,
    this.lastModified,
  });

  final String text;
  final Uri uri;
  final String? etag;
  final String? lastModified;
}

class _HlsSelection {
  const _HlsSelection({
    required this.video,
    required this.variantAttributes,
    required this.audio,
    required this.sourceEtag,
    required this.sourceLastModified,
    required this.playlistValidators,
  });

  final _FetchedPlaylist video;
  final Map<String, String>? variantAttributes;
  final _HlsRendition? audio;
  final String? sourceEtag;
  final String? sourceLastModified;
  final Map<String, _HlsValidator> playlistValidators;
}

class _HlsMaster {
  const _HlsMaster({required this.variants, required this.renditions});

  final List<_HlsVariant> variants;
  final List<_HlsRendition> renditions;
}

class _HlsVariant {
  const _HlsVariant({required this.uri, required this.attributes});

  final Uri uri;
  final Map<String, String> attributes;

  int get score {
    final resolution = attributes['RESOLUTION']?.split('x');
    final width = resolution == null ? 0 : int.tryParse(resolution.first) ?? 0;
    final height = resolution == null || resolution.length < 2
        ? 0
        : int.tryParse(resolution[1]) ?? 0;
    final bandwidth =
        int.tryParse(attributes['AVERAGE-BANDWIDTH'] ?? '') ??
        int.tryParse(attributes['BANDWIDTH'] ?? '') ??
        0;
    return width * height * 1000000 + bandwidth;
  }
}

class _HlsRendition {
  const _HlsRendition({
    required this.type,
    required this.groupId,
    required this.uri,
    required this.attributes,
  });

  final String type;
  final String groupId;
  final Uri? uri;
  final Map<String, String> attributes;
}

class _HlsTrack {
  const _HlsTrack({
    required this.name,
    required this.rewrittenLines,
    required this.items,
  });

  final String name;
  final List<String> rewrittenLines;
  final List<_HlsItem> items;
}

class _HlsItem {
  const _HlsItem({
    required this.key,
    required this.uri,
    required this.localPath,
    required this.rangeStart,
    required this.rangeLength,
  });

  final String key;
  final Uri uri;
  final String localPath;
  final int? rangeStart;
  final int? rangeLength;

  String get fingerprintPart =>
      '$key|$uri|${rangeStart ?? ''}|${rangeLength ?? ''}';
}

class _HlsItemResult {
  const _HlsItemResult({required this.bytes});

  final int bytes;
}

class _HlsValidator {
  const _HlsValidator({this.etag, this.lastModified});

  final String? etag;
  final String? lastModified;

  _HlsValidator mergedWith(_HlsValidator other) => _HlsValidator(
    etag: _nonBlank(other.etag) ?? etag,
    lastModified: _nonBlank(other.lastModified) ?? lastModified,
  );

  Map<String, dynamic> toJson() => {'etag': etag, 'lastModified': lastModified};

  factory _HlsValidator.fromJson(Map<String, dynamic> json) => _HlsValidator(
    etag: json['etag']?.toString(),
    lastModified: json['lastModified']?.toString(),
  );
}

class _HlsMetadata {
  const _HlsMetadata({
    required this.fingerprint,
    this.playlistValidators = const {},
    this.validators = const {},
  });

  final String fingerprint;
  final Map<String, _HlsValidator> playlistValidators;
  final Map<String, _HlsValidator> validators;

  _HlsMetadata withPlaylistValidators(Map<String, _HlsValidator> current) =>
      _HlsMetadata(
        fingerprint: fingerprint,
        playlistValidators: {
          ...playlistValidators,
          for (final entry in current.entries)
            entry.key:
                playlistValidators[entry.key]?.mergedWith(entry.value) ??
                entry.value,
        },
        validators: validators,
      );

  _HlsMetadata withValidator(String key, _HlsValidator validator) =>
      _HlsMetadata(
        fingerprint: fingerprint,
        playlistValidators: playlistValidators,
        validators: {...validators, key: validator},
      );

  Map<String, dynamic> toJson() => {
    'version': 2,
    'fingerprint': fingerprint,
    'playlistValidators': {
      for (final entry in playlistValidators.entries)
        entry.key: entry.value.toJson(),
    },
    'validators': {
      for (final entry in validators.entries) entry.key: entry.value.toJson(),
    },
  };

  factory _HlsMetadata.fromJson(Map<String, dynamic> json) {
    final rawPlaylistValidators = json['playlistValidators'];
    final rawValidators = json['validators'];
    return _HlsMetadata(
      fingerprint: json['fingerprint']?.toString() ?? '',
      playlistValidators: rawPlaylistValidators is Map
          ? {
              for (final entry in rawPlaylistValidators.entries)
                if (entry.value is Map)
                  entry.key.toString(): _HlsValidator.fromJson(
                    (entry.value as Map).cast<String, dynamic>(),
                  ),
            }
          : const {},
      validators: rawValidators is Map
          ? {
              for (final entry in rawValidators.entries)
                if (entry.value is Map)
                  entry.key.toString(): _HlsValidator.fromJson(
                    (entry.value as Map).cast<String, dynamic>(),
                  ),
            }
          : const {},
    );
  }
}

class _HlsStopped implements Exception {
  const _HlsStopped(this.reason);

  final MediaDownloadStopReason reason;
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
