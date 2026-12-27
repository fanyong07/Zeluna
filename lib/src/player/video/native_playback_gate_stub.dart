import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

Future<void> drainNativeVideoOutput(VideoController video) async {}

Future<void> playNativeIfCurrent(
  Player player, {
  required bool Function() isCurrent,
}) async {
  if (isCurrent()) await player.play();
}

Future<void> seekNativeIfCurrent(
  Player player,
  Duration position, {
  required bool Function() beginSeek,
}) async {
  if (beginSeek()) await player.seek(position);
}
