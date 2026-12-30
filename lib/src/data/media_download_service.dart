import 'download_locations.dart';
import 'media_download_backend.dart';
import 'media_download_result.dart';
import 'media_download_service_stub.dart'
    if (dart.library.io) 'media_download_service_io.dart'
    as implementation;

class MediaDownloadService {
  MediaDownloadService({MediaDownloadBackend? backend})
    : _backend = backend ?? implementation.createMediaDownloadBackend();

  final MediaDownloadBackend _backend;
  final Map<String, MediaDownloadControl> _active = {};

  bool get supportsDownloads => implementation.mediaDownloadsSupported;

  DownloadLocations? get locations => switch (_backend) {
    ConfigurableDownloads(:final locations) => locations,
    _ => null,
  };

  Future<MediaDownloadResult> download({
    required String taskId,
    String? controlId,
    required String url,
    required String title,
    required Map<String, String> headers,
    required String format,
    MediaDownloadControl? runControl,
    Future<bool> Function()? networkAllowed,
    Stream<void>? networkChanges,
    String? temporaryPath,
    String? targetPath,
    String? etag,
    String? lastModified,
    bool unboundCheckpoint = false,
    void Function(MediaDownloadProgress progress)? onProgress,
  }) async {
    final activeId = controlId ?? taskId;
    if (_active.containsKey(activeId)) {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: '该任务已经在下载中',
      );
    }
    // The controller owns a single network listener across line discovery,
    // retries and transfers. A standalone transfer owns only its local control.
    assert(
      runControl == null || (networkAllowed == null && networkChanges == null),
    );
    final control =
        runControl ??
        MediaDownloadControl(
          networkAllowed: networkAllowed,
          networkChanges: networkChanges,
        );
    _active[activeId] = control;
    try {
      return await _backend.download(
        request: MediaDownloadRequest(
          taskId: taskId,
          url: url,
          title: title,
          headers: headers,
          format: format,
          temporaryPath: temporaryPath,
          targetPath: targetPath,
          etag: etag,
          lastModified: lastModified,
          unboundCheckpoint: unboundCheckpoint,
        ),
        control: control,
        onProgress: onProgress ?? (_) {},
      );
    } finally {
      if (runControl == null) control.finish();
      if (identical(_active[activeId], control)) {
        _active.remove(activeId);
      }
    }
  }

  bool pause(String taskId, {String? controlId}) {
    final control = _active[controlId ?? taskId];
    if (control == null) return false;
    control.pause();
    return true;
  }

  bool cancel(String taskId, {String? controlId}) {
    final control = _active[controlId ?? taskId];
    if (control == null) return false;
    control.cancel();
    return true;
  }

  bool isActive(String taskId, {String? controlId}) =>
      _active.containsKey(controlId ?? taskId);

  Future<bool> fileExists(String? path) {
    if (path == null || path.trim().isEmpty) return Future.value(false);
    return _backend.fileExists(path);
  }

  Future<MediaDownloadVerification> verifyFile(
    String? path, {
    int? expectedBytes,
  }) {
    if (path == null || path.trim().isEmpty) {
      return Future.value(
        const MediaDownloadVerification(
          status: MediaDownloadFileStatus.missing,
        ),
      );
    }
    return _backend.verifyFile(path, expectedBytes: expectedBytes);
  }

  Future<List<MediaDownloadStorageEntry>> listStorageEntries() =>
      _backend.listStorageEntries();

  Future<void> deleteFiles(Iterable<String?> paths) async {
    for (final path in paths) {
      if (path == null || path.trim().isEmpty) continue;
      await _backend.deleteFile(path);
    }
  }

  void dispose() {
    for (final control in _active.values) {
      control.pause();
    }
    _active.clear();
  }
}
