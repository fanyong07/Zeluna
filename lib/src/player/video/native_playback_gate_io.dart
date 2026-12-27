import 'dart:io';

import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
// media_kit_video 2.0.1 exposes no public teardown fence. Keep this one
// implementation dependency scoped to the native adapter, not the page.
// ignore: implementation_imports
import 'package:media_kit_video/src/video_controller/android_video_controller/android_video_controller.dart';

/// Detach producers first, then drain any in-flight resize/seek BEFORE the
/// player command lock is acquired for disposal. The Android wid listener
/// seeks after a surface change and may itself be waiting for that lock.
Future<void> drainNativeVideoOutput(VideoController video) async {
  if (!Platform.isAndroid || video.player.platform is! NativePlayer) return;
  final PlatformVideoController controller;
  try {
    controller = await video.platform.future;
  } catch (_) {
    // Initialization failed before an output was attached.
    return;
  }
  if (controller is! AndroidVideoController) return;
  controller.wid.removeListener(controller.widListener);
  await controller.videoParamsSubscription?.cancel();
  await controller.lock.synchronized(() {});
  // Player.dispose still owns freeing the texture and the native handle.
}

/// Rechecks playback ownership after acquiring media-kit's native command lock.
Future<void> setNativePlayingIfCurrent(
  Player player, {
  required bool playing,
  required bool Function() isCurrent,
}) => _commandIfCurrent(
  player,
  isCurrent,
  (native) => playing
      ? native?.play(synchronized: false) ?? player.play()
      : native?.pause(synchronized: false) ?? player.pause(),
);

Future<void> seekNativeIfCurrent(
  Player player,
  Duration position, {
  required bool Function() beginSeek,
}) => _commandIfCurrent(
  player,
  beginSeek,
  (native) =>
      native?.seek(position, synchronized: false) ?? player.seek(position),
);

Future<void> _commandIfCurrent(
  Player player,
  bool Function() begin,
  Future<void> Function(NativePlayer? native) command,
) async {
  final platform = player.platform;
  if (platform is! NativePlayer) {
    if (begin()) await command(null);
    return;
  }
  await NativePlayer.lock.synchronized(() async {
    await platform.waitForPlayerInitialization;
    await platform.waitForVideoControllerInitializationIfAttached;
    if (!begin()) return;
    // We already own the non-reentrant native lock.
    await command(platform);
  });
}
