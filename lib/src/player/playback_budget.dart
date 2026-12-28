/// All speculative work uses seconds of *viewing*, independent of media time.
const healthyPlaybackReserve = Duration(seconds: 40);

// mpv counts media seconds. At faster sustained speeds a fixed 60 s window
// cannot cover the viewing reserve, even with plenty of available bandwidth.
// This is a ceiling on read-ahead, still subject to the native byte limit.
int networkCacheSeconds(double rate) =>
    (60 * (rate.isFinite ? rate.clamp(1.0, 4.0) : 1.0)).ceil();

Duration playbackWallTime(Duration media, double rate) {
  if (rate == 1 || !rate.isFinite || rate <= 0) return media;
  return Duration(microseconds: (media.inMicroseconds / rate).ceil());
}
