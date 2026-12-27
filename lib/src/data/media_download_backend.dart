import 'dart:async';

import 'media_download_result.dart';

enum MediaDownloadStopReason { pause, cancel }

class MediaDownloadControl {
  final Completer<MediaDownloadStopReason> _stopCompleter =
      Completer<MediaDownloadStopReason>();

  MediaDownloadStopReason? _reason;

  bool get isStopped => _reason != null;
  MediaDownloadStopReason? get reason => _reason;
  Future<MediaDownloadStopReason> get whenStopped => _stopCompleter.future;

  // The download may receive hundreds of thousands of chunks. Attaching a
  // then() to a single unfinished whenStopped for each would keep all their
  // callbacks alive until the user cancels. Retire the previous waiter on
  // every path, including transport exceptions.
  final _waiters = <Completer<Object>>{};

  Future<Object> untilStopped(Future<Object> work) {
    final waiter = Completer<Object>();
    _waiters.add(waiter);
    work.then(
      (value) {
        if (_waiters.remove(waiter)) waiter.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (_waiters.remove(waiter)) waiter.completeError(error, stack);
      },
    );
    if (isStopped && _waiters.remove(waiter)) waiter.complete(_reason!);
    return waiter.future;
  }

  void pause() => _stop(MediaDownloadStopReason.pause);

  void cancel() => _stop(MediaDownloadStopReason.cancel);

  void _stop(MediaDownloadStopReason reason) {
    if (_reason != null) return;
    _reason = reason;
    for (final waiter in _waiters) {
      waiter.complete(reason);
    }
    _waiters.clear();
    _stopCompleter.complete(reason);
  }
}

class MediaDownloadRequest {
  const MediaDownloadRequest({
    required this.taskId,
    required this.url,
    required this.title,
    required this.headers,
    required this.format,
    this.temporaryPath,
    this.targetPath,
    this.etag,
    this.lastModified,
    this.unboundCheckpoint = false,
  });

  final String taskId;
  final String url;
  final String title;
  final Map<String, String> headers;
  final String format;
  final String? temporaryPath;
  final String? targetPath;
  final String? etag;
  final String? lastModified;

  /// A legacy checkpoint may identify a file but not the request that wrote
  /// it. Keep it until a fresh response takes ownership of a different path.
  final bool unboundCheckpoint;
}

abstract interface class MediaDownloadBackend {
  Future<MediaDownloadResult> download({
    required MediaDownloadRequest request,
    required MediaDownloadControl control,
    required void Function(MediaDownloadProgress progress) onProgress,
  });

  Future<bool> fileExists(String path);

  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  });

  Future<List<MediaDownloadStorageEntry>> listStorageEntries();

  Future<void> deleteFile(String path);
}
