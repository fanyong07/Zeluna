/// One successful version per media open. Count wall time, but only while
/// the decoder advances normally. A seek must never stand in for watching.
final class AnimeVersionWindow {
  static const minimum = Duration(seconds: 30);
  Duration? _lastTick;
  Duration _position = Duration.zero;
  Duration _continuous = Duration.zero;
  bool _armed = false;

  void start(Duration position, Duration elapsed) {
    _armed = true;
    _continuous = Duration.zero;
    _lastTick = elapsed;
    _position = position;
  }

  void interrupt() {
    _lastTick = null;
    _continuous = Duration.zero;
  }

  bool progress(Duration position, Duration elapsed, {double rate = 1}) {
    if (!_armed) return false;
    final previous = _lastTick;
    if (previous == null) {
      start(position, elapsed);
      return false;
    }
    final delta = elapsed - previous;
    final advanced = position - _position;
    if (advanced == Duration.zero && delta < const Duration(seconds: 2)) {
      return false;
    }
    _lastTick = elapsed;
    _position = position;
    if (delta <= Duration.zero ||
        delta > const Duration(seconds: 4) ||
        advanced <= Duration.zero ||
        !rate.isFinite ||
        rate <= 0 ||
        advanced.inMilliseconds > delta.inMilliseconds * rate + 1200) {
      _continuous = Duration.zero;
      return false;
    }
    _continuous += delta;
    if (_continuous < minimum) return false;
    _armed = false;
    return true;
  }
}
