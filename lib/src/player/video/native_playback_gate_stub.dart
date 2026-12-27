import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

Future<void> drainNativeVideoOutput(VideoController video) async {}

Future<void> setNativePlayingIfCurrent(
  Player player, {
  required bool playing,
  required bool Function() isCurrent,
}) async {
  if (isCurrent()) await (playing ? player.play() : player.pause());
}

Future<void> seekNativeIfCurrent(
  Player player,
  Duration position, {
  required bool Function() beginSeek,
}) async {
  if (beginSeek()) await player.seek(position);
}
