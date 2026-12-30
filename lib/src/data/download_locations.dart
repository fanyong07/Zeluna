import '../core/local_store.dart';
import 'media_download_task.dart';

// Device-local only. Lives beside the offline task lists so Hive can commit
// the selected folder and the corresponding paths in one batch.
const downloadLocationsKey = 'device.downloadLocations.v1';

class DownloadLocationError implements Exception {
  const DownloadLocationError(this.message);
  final String message;
}

class DownloadLocation {
  const DownloadLocation({
    required this.path,
    required this.defaultPath,
    this.canBrowse = false,
    this.canReveal = false,
    this.storageParents = const [],
  });

  final String path;
  final String defaultPath;
  final bool canBrowse;
  final bool canReveal;
  final List<String> storageParents;
}

class PreparedDownloads {
  const PreparedDownloads({
    required this.settings,
    required this.paths,
    required this.rollback,
    required this.retire,
  });

  final Map<String, Object?> settings;
  final Map<String, String> paths;
  final Future<void> Function() rollback;
  final Future<bool> Function(String source) retire;
}

abstract interface class DownloadLocations {
  void attach(EnumerableStore storage);
  Future<DownloadLocation> current();
  Future<String> target(String? parent);
  Future<void> reveal(String path);
  Future<PreparedDownloads> prepare(
    String path,
    List<MediaDownloadTask> tasks, {
    required void Function(int done, int total) onProgress,
  });
}

abstract interface class ConfigurableDownloads {
  DownloadLocations get locations;
}
