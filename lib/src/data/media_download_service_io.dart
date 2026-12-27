import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/network/network_http_client.dart';
import 'media_download_backend.dart';
import 'media_download_hls_io.dart';
import 'media_download_kind.dart';
import 'media_download_result.dart';
import 'media_download_storage_io.dart';

bool get mediaDownloadsSupported => true;

MediaDownloadBackend createMediaDownloadBackend() => IoMediaDownloadBackend();

class IoMediaDownloadBackend implements MediaDownloadBackend {
  IoMediaDownloadBackend({
    http.Client Function()? clientFactory,
    Future<Directory> Function()? directoryProvider,
    DownloadAvailableBytesProvider? availableBytesProvider,
  }) : _clientFactory = clientFactory ?? createMediaDownloadHttpClient,
       _directoryProvider = directoryProvider ?? _defaultDirectory,
       _availableBytesProvider =
           availableBytesProvider ?? platformAvailableDownloadBytes;

  final http.Client Function() _clientFactory;
  final Future<Directory> Function() _directoryProvider;
  final DownloadAvailableBytesProvider _availableBytesProvider;

  @override
  Future<MediaDownloadResult> download({
    required MediaDownloadRequest request,
    required MediaDownloadControl control,
    required void Function(MediaDownloadProgress progress) onProgress,
  }) async {
    final uri = Uri.tryParse(request.url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: '下载地址无效',
      );
    }
    final kind = downloadMediaKind(uri, request.format);
    if (kind == DownloadMediaKind.dash) {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.unsupported,
        message: '该线路不支持离线下载',
      );
    }
    Future<MediaDownloadResult> asHls([HlsDownloadOpening? opening]) =>
        downloadHlsMedia(
          opening: opening,
          request: request,
          control: control,
          onProgress: onProgress,
          clientFactory: _clientFactory,
          directoryProvider: _directoryProvider,
          availableBytesProvider: _availableBytesProvider,
        );
    final conflict = kind == DownloadMediaKind.checkMp4;
    final hasPaths =
        request.temporaryPath != null || request.targetPath != null;
    final resumeFile =
        request.targetPath?.endsWith('.mp4') == true &&
        request.temporaryPath?.endsWith('.part') == true &&
        request.temporaryPath?.endsWith('.hls.part') == false;
    if (kind == DownloadMediaKind.hls ||
        (conflict && hasPaths && !resumeFile)) {
      return asHls();
    }
    final progressClock = Stopwatch()..start();
    int? publishedBytes;

    final directory = await _directoryProvider();
    await directory.create(recursive: true);
    final safeId = safeDownloadFileName(request.taskId, maxLength: 60);
    final suppliedTemporary = await managedDownloadFile(
      directory,
      request.temporaryPath,
    );
    final temporary =
        suppliedTemporary ??
        File('${directory.path}${Platform.pathSeparator}$safeId.part');
    var existingBytes = await temporary.exists() ? await temporary.length() : 0;
    if (conflict && !resumeFile && existingBytes > 0) return asHls();
    final client = _clientFactory();
    IOSink? sink;
    StreamIterator<List<int>>? iterator;
    var target = await managedDownloadFile(directory, request.targetPath);
    var totalBytes = 0;
    String? etag = request.etag;
    String? lastModified = request.lastModified;

    MediaDownloadResult stoppedResult() {
      final outcome = control.reason == MediaDownloadStopReason.cancel
          ? MediaDownloadOutcome.cancelled
          : MediaDownloadOutcome.paused;
      return MediaDownloadResult(
        outcome: outcome,
        message: outcome == MediaDownloadOutcome.cancelled ? '下载已取消' : '下载已暂停',
        path: target?.path,
        temporaryPath: conflict && target == null && existingBytes == 0
            ? null
            : temporary.path,
        bytes: existingBytes,
        totalBytes: totalBytes,
        etag: etag,
        lastModified: lastModified,
      );
    }

    void emitProgress({bool force = false}) {
      if (!force) {
        final elapsed = progressClock.elapsedMilliseconds;
        if ((totalBytes > 0 && existingBytes >= totalBytes) ||
            elapsed < 500 ||
            (elapsed < 2000 &&
                existingBytes - (publishedBytes ?? 0) < 32 * 1024)) {
          return;
        }
      }
      progressClock.reset();
      publishedBytes = existingBytes;
      onProgress(
        MediaDownloadProgress(
          downloadedBytes: existingBytes,
          totalBytes: totalBytes,
          temporaryPath: temporary.path,
          targetPath: target?.path ?? '',
          etag: etag,
          lastModified: lastModified,
        ),
      );
    }

    Future<MediaDownloadResult?> stoppedIfRequested({
      File? finalizedFile,
    }) async {
      if (!control.isStopped) return null;
      if (control.reason == MediaDownloadStopReason.cancel) {
        if (await temporary.exists()) await temporary.delete();
        if (finalizedFile != null && await finalizedFile.exists()) {
          await finalizedFile.delete();
        }
        existingBytes = 0;
      } else if (finalizedFile != null && await finalizedFile.exists()) {
        if (await temporary.exists()) await temporary.delete();
        await finalizedFile.rename(temporary.path);
      }
      emitProgress(force: true);
      return stoppedResult();
    }

    MediaDownloadResult failed(String message) => MediaDownloadResult(
      outcome: MediaDownloadOutcome.failed,
      message: message,
      path: target?.path,
      temporaryPath: temporary.path,
      bytes: existingBytes,
      totalBytes: totalBytes,
      etag: etag,
      lastModified: lastModified,
    );

    MediaDownloadResult wrongMedia() => MediaDownloadResult(
      outcome: MediaDownloadOutcome.unsupported,
      message: conflict ? '该线路返回的媒体格式与下载任务不符' : '该线路返回的是播放清单，无法作为单个视频保存',
      path: conflict ? target?.path : null,
      temporaryPath: temporary.path,
      bytes: existingBytes,
      etag: etag,
      lastModified: lastModified,
    );

    final prefix = DownloadPrefix();
    Future<MediaDownloadResult> commit(
      File file, {
      bool recovered = false,
    }) async {
      final stopped = await stoppedIfRequested();
      if (stopped != null) return stopped;
      await atomicReplaceFile(temporary, file);
      if (recovered) emitProgress(force: true);
      final after = await stoppedIfRequested(finalizedFile: file);
      if (after != null) return after;
      return MediaDownloadResult(
        outcome: MediaDownloadOutcome.completed,
        message: '下载完成',
        path: file.path,
        bytes: existingBytes,
        totalBytes: existingBytes,
        etag: etag,
        lastModified: lastModified,
      );
    }

    try {
      final initiallyStopped = await stoppedIfRequested();
      if (initiallyStopped != null) return initiallyStopped;

      final headers = downloadRequestHeaders(request.headers);
      if (existingBytes > 0) {
        headers['Range'] = 'bytes=$existingBytes-';
        final validator = downloadIfRange(request.etag, request.lastModified);
        if (validator != null) headers['If-Range'] = validator;
      }
      final httpRequest = http.Request('GET', uri)..headers.addAll(headers);
      final sendFuture = client
          .send(httpRequest)
          .timeout(const Duration(seconds: 30));
      final responseOrStop = await control.untilStopped(sendFuture);
      if (responseOrStop is MediaDownloadStopReason) {
        client.close();
        if (responseOrStop == MediaDownloadStopReason.cancel &&
            await temporary.exists()) {
          await temporary.delete();
          existingBytes = 0;
        }
        return stoppedResult();
      }
      final response = responseOrStop as http.StreamedResponse;
      List<int>? first;
      // A 200 after Range starts a new representation. Validate it before
      // opening the old partial for replacement, even for a known file task.
      if (conflict && (existingBytes == 0 || response.statusCode == 200)) {
        // A query can mention HLS on a verified MP4, or a real playlist can
        // hide behind an MP4 path and MIME. Read the root once in either case.
        iterator = StreamIterator(
          response.stream.timeout(const Duration(seconds: 30)),
        );
        final type = response.headers['content-type']
            ?.split(';')
            .first
            .trim()
            .toLowerCase();
        final reported = switch (response) {
          http.BaseResponseWithUrl(:final url) => url,
          _ => response.request?.url ?? uri,
        };
        if (reported == uri &&
            (type == 'video/mp4' ||
                (resumeFile &&
                    existingBytes > 0 &&
                    type == 'application/octet-stream')) &&
            (response.statusCode == 200 || response.statusCode == 206)) {
          first = await prefix.sample(iterator, control, mp4: true);
          if (control.isStopped) return (await stoppedIfRequested())!;
        }
        final sample = first ?? const <int>[];
        if (!hasMp4FileHeader(sample, sample.length)) {
          if (resumeFile) return wrongMedia();
          return await asHls((
            client: client,
            response: response,
            reader: iterator,
            prefix: sample,
          ));
        }
      }
      final responseEtag = response.headers['etag'];
      final responseLastModified = response.headers['last-modified'];
      final validatorChanged =
          existingBytes > 0 &&
          response.statusCode == HttpStatus.partialContent &&
          _resumeValidatorChanged(
            requestEtag: request.etag,
            requestLastModified: request.lastModified,
            responseEtag: responseEtag,
            responseLastModified: responseLastModified,
          );
      final sameRevision = downloadRevisionMatches(request.etag, responseEtag);
      if (validatorChanged) {
        if (await temporary.exists()) await temporary.delete();
        existingBytes = 0;
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: '远端文件已经更新，将从头重新下载',
          path: target?.path,
          temporaryPath: temporary.path,
          bytes: 0,
          totalBytes: 0,
          etag: responseEtag,
          lastModified: responseLastModified,
        );
      }

      if (existingBytes > 0 &&
          !sameRevision &&
          (response.statusCode == HttpStatus.partialContent ||
              response.statusCode == HttpStatus.requestedRangeNotSatisfiable)) {
        await temporary.delete();
        existingBytes = 0;
        emitProgress(force: true);
        client.close();
        return download(
          request: request,
          control: control,
          onProgress: onProgress,
        );
      }

      final remoteLength =
          response.statusCode == HttpStatus.requestedRangeNotSatisfiable
          ? downloadUnsatisfiedLength(response.headers['content-range'])
          : null;
      // A 206 continues this file. A matching 416 can commit it as-is.
      if (existingBytes > 0 &&
          (response.statusCode == HttpStatus.partialContent ||
              remoteLength == existingBytes)) {
        await prefix.load(temporary, existingBytes);
        if (prefix.isPlaylist ||
            conflict && !hasMp4FileHeader(prefix.bytes, existingBytes)) {
          return wrongMedia();
        }
      }
      if (remoteLength != null && existingBytes > 0) {
        if (remoteLength == existingBytes) {
          target ??= _targetFile(directory, request, uri, response.headers);
          await recoverInterruptedFileCommit(target);
          if (await temporary.length() != existingBytes) {
            return MediaDownloadResult(
              outcome: MediaDownloadOutcome.failed,
              message: '临时文件大小不一致，请重新下载',
              path: target.path,
              temporaryPath: temporary.path,
              bytes: existingBytes,
              totalBytes: existingBytes,
              etag: etag,
              lastModified: lastModified,
            );
          }
          return await commit(target, recovered: true);
        }
        if (remoteLength < existingBytes) {
          if (await temporary.exists()) await temporary.delete();
          existingBytes = 0;
          emitProgress(force: true);
          final stoppedBeforeRestart = await stoppedIfRequested();
          if (stoppedBeforeRestart != null) return stoppedBeforeRestart;
          client.close();
          return await download(
            request: request,
            control: control,
            onProgress: onProgress,
          );
        }
      }

      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        return failed('下载失败：HTTP ${response.statusCode}');
      }

      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if (_isSegmentedContentType(contentType)) {
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.unsupported,
          message: '该线路不支持离线下载',
          temporaryPath: temporary.path,
          bytes: existingBytes,
          etag: etag,
          lastModified: lastModified,
        );
      }
      if (_isUnexpectedDocument(contentType)) {
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: '该线路返回的不是视频文件',
          temporaryPath: temporary.path,
          bytes: existingBytes,
          etag: etag,
          lastModified: lastModified,
        );
      }

      final partialResponse = response.statusCode == HttpStatus.partialContent;
      var bodyBytes = response.contentLength;
      if (partialResponse) {
        bodyBytes = downloadRangeBytes(
          response.headers['content-range'],
          offset: existingBytes,
          contentLength: bodyBytes,
        );
        if (bodyBytes == null) {
          return MediaDownloadResult(
            outcome: MediaDownloadOutcome.failed,
            message: '服务器返回的续传范围不正确，请重新下载',
            temporaryPath: temporary.path,
            bytes: existingBytes,
            etag: etag,
            lastModified: lastModified,
          );
        }
      }
      final append = existingBytes > 0 && partialResponse;
      totalBytes = (append ? existingBytes : 0) + (bodyBytes ?? 0);
      target ??= _targetFile(directory, request, uri, response.headers);
      await recoverInterruptedFileCommit(target);
      await ensureDownloadCapacity(
        directory: directory,
        requiredBytes: bodyBytes ?? 0,
        availableBytesProvider: _availableBytesProvider,
      );
      iterator ??= StreamIterator<List<int>>(
        response.stream.timeout(const Duration(seconds: 30)),
      );
      first ??= await prefix.sample(iterator, control, length: bodyBytes);
      if (control.isStopped) return (await stoppedIfRequested())!;
      if (prefix.isPlaylist) return wrongMedia();
      if (!append && first == null) {
        return failed('下载中断：文件大小不完整，可稍后继续');
      }
      if (!append) existingBytes = 0;
      final outputSink = temporary.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      sink = outputSink;
      etag = responseEtag;
      lastModified = responseLastModified;
      emitProgress(force: true);
      while (true) {
        final nextOrStop = first == null
            ? await control.untilStopped(iterator.moveNext())
            : control.reason ?? true;
        if (nextOrStop is MediaDownloadStopReason) {
          await iterator.cancel();
          await outputSink.flush();
          await outputSink.close();
          sink = null;
          if (nextOrStop == MediaDownloadStopReason.cancel &&
              await temporary.exists()) {
            await temporary.delete();
            existingBytes = 0;
          }
          emitProgress(force: true);
          return stoppedResult();
        }
        if (nextOrStop == false) break;
        final chunk = first ?? iterator.current;
        first = null;
        outputSink.add(chunk);
        existingBytes += chunk.length;
        emitProgress();
      }
      await outputSink.flush();
      await outputSink.close();
      sink = null;
      final storedLength = await temporary.length();
      if (storedLength != existingBytes) {
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: '下载结果大小不一致，可稍后继续下载',
          path: target.path,
          temporaryPath: temporary.path,
          bytes: storedLength,
          totalBytes: totalBytes,
          etag: etag,
          lastModified: lastModified,
        );
      }
      emitProgress(force: true);
      final stoppedAfterStream = await stoppedIfRequested();
      if (stoppedAfterStream != null) return stoppedAfterStream;

      if (existingBytes == 0 ||
          (bodyBytes != null && existingBytes != totalBytes)) {
        return failed('下载中断：文件大小不完整，可稍后继续');
      }
      return await commit(target);
    } on InsufficientDownloadSpace catch (error) {
      return failed(
        '磁盘空间不足，至少需要 ${downloadSizeLabel(error.requiredBytes)} 可用空间',
      );
    } on TimeoutException {
      return failed('下载连接超时，可稍后继续');
    } catch (_) {
      if (control.reason == MediaDownloadStopReason.cancel) {
        if (await temporary.exists()) await temporary.delete();
        existingBytes = 0;
        return stoppedResult();
      }
      if (control.reason == MediaDownloadStopReason.pause) {
        return stoppedResult();
      }
      return failed('下载连接失败，可稍后继续');
    } finally {
      if (publishedBytes != null && publishedBytes != existingBytes) {
        emitProgress(force: true);
      }
      await iterator?.cancel();
      await sink?.close();
      client.close();
    }
  }

  @override
  Future<bool> fileExists(String path) async {
    final directory = await _directoryProvider();
    final file = await managedDownloadFile(directory, path);
    if (file == null) return false;
    return await File(file.path).exists() ||
        await Directory(file.path).exists();
  }

  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    final directory = await _directoryProvider();
    final file = await managedDownloadFile(directory, path);
    if (file == null) {
      return const MediaDownloadVerification(
        status: MediaDownloadFileStatus.missing,
      );
    }
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return const MediaDownloadVerification(
        status: MediaDownloadFileStatus.missing,
      );
    }
    final storagePath = downloadStoragePath(file.path);
    final isManifest = storagePath != file.path;
    if (isManifest &&
        (type != FileSystemEntityType.file || await file.length() == 0)) {
      return const MediaDownloadVerification(
        status: MediaDownloadFileStatus.corrupt,
      );
    }
    final bytes = isManifest || type == FileSystemEntityType.directory
        ? await downloadDirectoryBytes(storagePath)
        : type == FileSystemEntityType.file
        ? await file.length()
        : 0;
    final valid = expectedBytes == null || expectedBytes <= 0
        ? bytes > 0
        : bytes == expectedBytes;
    return MediaDownloadVerification(
      status: valid
          ? MediaDownloadFileStatus.valid
          : MediaDownloadFileStatus.corrupt,
      bytes: bytes,
    );
  }

  @override
  Future<List<MediaDownloadStorageEntry>> listStorageEntries() async {
    final directory = await _directoryProvider();
    if (!await directory.exists()) return const [];
    final entries = <MediaDownloadStorageEntry>[];
    await for (final entity in directory.list(
      recursive: false,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.directory) {
        continue;
      }
      final bytes = type == FileSystemEntityType.directory
          ? await downloadDirectoryBytes(entity.path)
          : await File(entity.path).length();
      final modifiedAt = (await FileStat.stat(entity.path)).modified;
      entries.add(
        MediaDownloadStorageEntry(
          path: entity.path,
          bytes: bytes,
          modifiedAt: modifiedAt,
        ),
      );
    }
    entries.sort((left, right) => left.path.compareTo(right.path));
    return entries;
  }

  @override
  Future<void> deleteFile(String path) async {
    final directory = await _directoryProvider();
    final file = await managedDownloadFile(directory, path);
    if (file == null) return;
    final packageDirectory = file.parent.path.endsWith('.hls')
        ? file.parent
        : null;
    if (packageDirectory != null && await packageDirectory.exists()) {
      await packageDirectory.delete(recursive: true);
      return;
    }
    final entityType = await FileSystemEntity.type(file.path);
    if (entityType == FileSystemEntityType.directory) {
      await Directory(file.path).delete(recursive: true);
    } else if (entityType == FileSystemEntityType.file) {
      await file.delete();
    }
  }
}

Future<Directory> _defaultDirectory() async {
  final root = await getApplicationDocumentsDirectory();
  return Directory('${root.path}${Platform.pathSeparator}anime_downloads');
}

File _targetFile(
  Directory directory,
  MediaDownloadRequest request,
  Uri uri,
  Map<String, String> responseHeaders,
) {
  final extension = _extensionOf(
    uri.path,
    responseHeaders['content-type'],
    request.format,
  );
  final safeTitle = safeDownloadFileName(request.title, maxLength: 80);
  final safeId = safeDownloadFileName(request.taskId, maxLength: 60);
  return File(
    '${directory.path}${Platform.pathSeparator}${safeTitle}_$safeId$extension',
  );
}

String _extensionOf(String path, String? contentType, String format) {
  final match = RegExp(
    r'\.(mp4|webm|mkv|mov|m4v|flv)$',
    caseSensitive: false,
  ).firstMatch(path);
  if (match != null) return '.${match.group(1)!.toLowerCase()}';
  final type = contentType?.toLowerCase() ?? '';
  if (type.contains('webm')) return '.webm';
  if (type.contains('matroska')) return '.mkv';
  if (type.contains('quicktime')) return '.mov';
  final lowerFormat = format.toLowerCase();
  if (lowerFormat.contains('webm')) return '.webm';
  if (lowerFormat.contains('mkv') || lowerFormat.contains('matroska')) {
    return '.mkv';
  }
  return '.mp4';
}

bool _isSegmentedContentType(String value) =>
    value.contains('mpegurl') ||
    value.contains('application/dash+xml') ||
    value.contains('application/vnd.apple.mpegurl');

bool _isUnexpectedDocument(String value) =>
    value.contains('text/html') ||
    value.contains('application/json') ||
    value.contains('text/plain');

bool _resumeValidatorChanged({
  required String? requestEtag,
  required String? requestLastModified,
  required String? responseEtag,
  required String? responseLastModified,
}) {
  final previousEtag = requestEtag?.trim();
  final currentEtag = responseEtag?.trim();
  if (previousEtag?.isNotEmpty == true && currentEtag?.isNotEmpty == true) {
    return previousEtag != currentEtag;
  }
  final previousModified = requestLastModified?.trim();
  final currentModified = responseLastModified?.trim();
  return previousModified?.isNotEmpty == true &&
      currentModified?.isNotEmpty == true &&
      previousModified != currentModified;
}
