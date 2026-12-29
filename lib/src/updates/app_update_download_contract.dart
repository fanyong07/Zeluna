import 'app_update_models.dart';

abstract interface class AppUpdateDownloader {
  Future<String> download(
    UpdateRelease release, {
    required String directory,
    required UpdateCancellation cancellation,
    required void Function(UpdateProgress) onProgress,
  });

  Future<void> discard(String path, {String? directory});
}
