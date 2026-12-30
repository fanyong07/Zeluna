import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/network/network_http_client.dart';
import 'download_locations.dart';
import 'download_locations_io.dart';
import 'media_download_backend.dart';
import 'media_download_hls_io.dart';
import 'media_download_kind.dart';
import 'media_download_result.dart';
import 'media_download_storage_io.dart';

bool get mediaDownloadsSupported => true;

MediaDownloadBackend createMediaDownloadBackend() => IoMediaDownloadBackend();

class IoMediaDownloadBackend
    implements MediaDownloadBackend, ConfigurableDownloads {
  IoMediaDownloadBackend({
    http.Client Function()? clientFactory,
    Future<Directory> Function()? directoryProvider,
    DownloadAvailableBytesProvider? availableBytesProvider,
  }) : _clientFactory = clientFactory ?? createMediaDownloadHttpClient,
       locations = IoDownloadLocations(
         directoryProvider ?? _defaultDirectory,
         availableBytesProvider ?? platformAvailableDownloadBytes,
       ),
       _availableBytesProvider =
           availableBytesProvider ?? platformAvailableDownloadBytes;

  final http.Client Function() _clientFactory;
  @override
  final IoDownloadLocations locations;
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
    // Freeze the root for this whole attempt, including a late switch to HLS.
    // A resumed task owns its previous directory until it is completed.
    final Directory directory;
    try {
      directory = await locations.forTransfer(
        request.temporaryPath,
        request.targetPath,
      );
    } on FileSystemException {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: '下载目录不可用，请检查磁盘或更改保存位置',
      );
    }
    Future<MediaDownloadResult> asHls([DownloadReply? opening]) =>
        downloadHlsMedia(
          opening: opening,
          request: request,
          control: control,
          onProgress: onProgress,
          clientFactory: _clientFactory,
          directoryProvider: () async => directory,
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

    await directory.create(recursive: true);
    late final replacement = File(
      '${freshDownloadStem(directory, request.taskId)}.part',
    );
    final suppliedTemporary = await managedDownloadFile(
      directory,
      request.temporaryPath,
    );
    var temporary = suppliedTemporary ?? replacement;
    final hadPartial = suppliedTemporary != null && await temporary.exists();
    var existingBytes = hadPartial ? await temporary.length() : 0;
    String getPath() =>
        request.unboundCheckpoint && identical(temporary, suppliedTemporary)
        ? request.temporaryPath!
        : temporary.path;
    final client = _clientFactory();
    DownloadReply? reply;
    var target = await managedDownloadFile(directory, request.targetPath);
    var totalBytes = 0;
    var version = DownloadVersion(request.etag, request.lastModified);

    MediaDownloadResult resultFor(
      String message, {
      MediaDownloadOutcome outcome = MediaDownloadOutcome.failed,
      String? path,
      bool keep = true,
      int? bytes,
      int? total,
    }) => MediaDownloadResult(
      outcome: outcome,
      message: message,
      path: path,
      temporaryPath: keep ? getPath() : null,
      bytes: bytes ?? existingBytes,
      totalBytes: total ?? totalBytes,
      etag: version.etag,
      lastModified: version.lastModified,
    );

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
          temporaryPath: getPath(),
          targetPath: target?.path ?? '',
          etag: version.etag,
          lastModified: version.lastModified,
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
      final cancelled = control.reason == MediaDownloadStopReason.cancel;
      return resultFor(
        cancelled ? '下载已取消' : control.pauseMessage,
        outcome: cancelled
            ? MediaDownloadOutcome.cancelled
            : MediaDownloadOutcome.paused,
        path: target?.path,
        keep: !(conflict && target == null && existingBytes == 0),
      );
    }

    MediaDownloadResult failed(String message) =>
        resultFor(message, path: target?.path);
    MediaDownloadResult wrongMedia() => resultFor(
      conflict ? '该线路返回的媒体格式与下载任务不符' : '该线路返回的是播放清单，无法作为单个视频保存',
      outcome: MediaDownloadOutcome.unsupported,
      path: conflict ? target?.path : null,
      total: 0,
    );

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
      return resultFor(
        '下载完成',
        outcome: MediaDownloadOutcome.completed,
        path: file.path,
        keep: false,
        total: existingBytes,
      );
    }

    try {
      final initiallyStopped = await stoppedIfRequested();
      if (initiallyStopped != null) return initiallyStopped;

      final offset = request.unboundCheckpoint ? 0 : existingBytes;
      reply = await control.sendDownload(
        client,
        uri,
        request.headers,
        offset: offset,
        previous: version,
      );
      final response = reply.response;
      // A 200 after Range starts a new representation. Validate it before
      // opening the old partial for replacement, even for a known file task.
      if (conflict && (offset == 0 || response.statusCode == 200)) {
        // A query can mention HLS on a verified MP4, or a real playlist can
        // hide behind an MP4 path and MIME. Read the root once in either case.
        List<int>? sample;
        final type = response.headers['content-type']
            ?.split(';')
            .first
            .trim()
            .toLowerCase();
        if (reply.reportedUri == uri &&
            (type == 'video/mp4' ||
                (resumeFile &&
                    existingBytes > 0 &&
                    type == 'application/octet-stream')) &&
            (response.statusCode == 200 || response.statusCode == 206)) {
          sample = await reply.sample(mp4: true);
          if (control.isStopped) return (await stoppedIfRequested())!;
        }
        if (sample == null || !hasMp4FileHeader(sample, sample.length)) {
          if (resumeFile) return wrongMedia();
          return await asHls(reply);
        }
      }
      final revision = reply.version.compare(version, hls: false);
      if (offset > 0 && reply.partial && revision == DownloadRevision.changed) {
        if (await temporary.exists()) await temporary.delete();
        existingBytes = 0;
        version = reply.version;
        return failed('远端文件已经更新，将从头重新下载');
      }

      if (offset > 0 &&
          ((reply.partial || reply.unsatisfied) &&
                  revision != DownloadRevision.same ||
              reply.unsatisfied &&
                  (reply.version.total ?? existingBytes) < existingBytes)) {
        await temporary.delete();
        existingBytes = 0;
        emitProgress(force: true);
        control.checkActive();
        await reply.close();
        client.close();
        return download(
          request: request,
          control: control,
          onProgress: onProgress,
        );
      }

      // A 206 continues this file. A matching 416 can commit it as-is.
      if (offset > 0 && (reply.partial || reply.confirms(existingBytes))) {
        await reply.load(temporary, existingBytes);
        if (reply.isPlaylist ||
            conflict && !hasMp4FileHeader(reply.bytes, existingBytes)) {
          return wrongMedia();
        }
        if (reply.confirms(existingBytes)) {
          target ??= _targetFile(directory, request, uri, response.headers);
          await recoverInterruptedFileCommit(target);
          if (await temporary.length() != existingBytes) {
            return resultFor(
              '临时文件大小不一致，请重新下载',
              path: target.path,
              total: existingBytes,
            );
          }
          return await commit(target, recovered: true);
        }
      }

      if (response.statusCode != HttpStatus.ok && !reply.partial) {
        return failed('下载失败：HTTP ${response.statusCode}');
      }
      final contentType = response.headers['content-type']?.toLowerCase() ?? '';
      if (_isSegmentedContentType(contentType)) {
        return resultFor(
          '该线路不支持离线下载',
          outcome: MediaDownloadOutcome.unsupported,
        );
      }
      if (_isUnexpectedDocument(contentType)) {
        return resultFor('该线路返回的不是视频文件');
      }

      if (reply.invalidRange) {
        return resultFor('服务器返回的续传范围不正确，请重新下载');
      }
      final bodyBytes = reply.bodyBytes;
      final append = offset > 0 && reply.partial;
      totalBytes = (append ? existingBytes : 0) + (bodyBytes ?? 0);
      target ??= _targetFile(directory, request, uri, response.headers);
      await recoverInterruptedFileCommit(target);
      await ensureDownloadCapacity(
        directory: directory,
        requiredBytes: bodyBytes ?? 0,
        availableBytesProvider: _availableBytesProvider,
      );
      await reply.sample();
      if (control.isStopped) return (await stoppedIfRequested())!;
      if (reply.isPlaylist) return wrongMedia();
      if (!append && !reply.buffered) {
        return failed('下载中断：文件大小不完整，可稍后继续');
      }
      if (!append) {
        await replacement.create(exclusive: true);
        if (hadPartial) await temporary.delete();
        temporary = replacement;
        existingBytes = 0;
      }
      version = reply.version;
      emitProgress(force: true);
      await reply.writeTo(temporary, existingBytes, (bytes) {
        existingBytes = bytes;
        emitProgress();
      });
      final storedLength = await temporary.length();
      if (storedLength != existingBytes) {
        return resultFor(
          '下载结果大小不一致，可稍后继续下载',
          path: target.path,
          bytes: storedLength,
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
    } on DownloadStopped {
      return (await stoppedIfRequested())!;
    } on InsufficientDownloadSpace catch (error) {
      return failed(
        '磁盘空间不足，至少需要 ${downloadSizeLabel(error.requiredBytes)} 可用空间',
      );
    } on TimeoutException {
      return failed('下载连接超时，可稍后继续');
    } catch (_) {
      if (control.isStopped) return (await stoppedIfRequested())!;
      return failed('下载连接失败，可稍后继续');
    } finally {
      if (publishedBytes != null && publishedBytes != existingBytes) {
        emitProgress(force: true);
      }
      await reply?.close();
      client.close();
    }
  }

  @override
  Future<bool> fileExists(String path) async {
    final file = await locations.managed(path);
    if (file == null) return false;
    return await File(file.path).exists() ||
        await Directory(file.path).exists();
  }

  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    final file = await locations.managed(path);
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
  Future<List<MediaDownloadStorageEntry>> listStorageEntries() async =>
      locations.entries();

  @override
  Future<void> deleteFile(String path) async {
    final file = await locations.managed(path);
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
    value.contains('mpegurl') || value.contains('application/dash+xml');

bool _isUnexpectedDocument(String value) =>
    value.contains('text/html') ||
    value.contains('application/json') ||
    value.contains('text/plain');
