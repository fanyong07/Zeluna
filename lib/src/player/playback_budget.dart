/// All speculative work uses seconds of *viewing*, independent of media time.
const healthyPlaybackReserve = Duration(seconds: 40);

Duration playbackWallTime(Duration media, double rate) {
  if (rate == 1 || !rate.isFinite || rate <= 0) return media;
  return Duration(microseconds: (media.inMicroseconds / rate).ceil());
}
