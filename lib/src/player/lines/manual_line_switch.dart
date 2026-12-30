import '../../domain/anime_models.dart';
import '../../playback/playback_request_identity.dart';
import '../playback_line_display.dart';

enum ManualLineSwitchOutcome { target, previous, alternative }

/// Contains only the observed outcome and short public labels. The selected
/// request may differ from the open that eventually resumed video.
final class ManualLineSwitchResult {
  ManualLineSwitchResult._(
    this.outcome,
    PlaybackLine target,
    PlaybackLine actual,
  ) : _selected = publicLabel(target),
      _actual = publicLabel(actual);

  final ManualLineSwitchOutcome outcome;
  final String? _selected;
  final String? _actual;

  // Check before shortening so a host, path or query cannot leak a prefix.
  static final _address = RegExp(r'[:/\\@?#=&.]');
  static String? publicLabel(PlaybackLine line) {
    if (_address.hasMatch(playbackLineProviderLabel(line))) return null;
    final label = playbackLineShortLabel(line);
    return label == '线路' ? null : label;
  }

  bool get targetPlayed => outcome == ManualLineSwitchOutcome.target;

  String get message {
    final failed = _selected == null ? '所选线路未能续播' : '$_selected 未能续播';
    final sameName = _actual != null && _selected == _actual;
    return switch (outcome) {
      ManualLineSwitchOutcome.target => '已切换至 ${_actual ?? '所选线路'}',
      ManualLineSwitchOutcome.previous =>
        '$failed，已回到${sameName ? '原线路 $_actual' : _actual ?? '原线路'}',
      ManualLineSwitchOutcome.alternative =>
        '$failed，已改用${sameName ? '另一条$_actual' : _actual ?? '备线'}',
    };
  }
}

/// One tap may own several native opens. This observer never opens media or
/// grants a route eligibility. It only confirms a landing on its own episode,
/// after the corresponding decoder has produced a frame and moved steadily.
final class ManualLineSwitch {
  ManualLineSwitch({DateTime Function()? now}) : _now = now ?? DateTime.now;

  static const _deadline = Duration(seconds: 90);
  static const _tolerance = Duration(milliseconds: 2500);
  static const _sustain = Duration(seconds: 2);
  final DateTime Function() _now;
  int? _lastIntent;
  _Switch? _active;

  _Switch? get _current {
    final active = _active;
    if (active == null) return null;
    final age = _now().difference(active.started);
    if (!age.isNegative && age < _deadline) return active;
    cancel();
    return null;
  }

  bool get pending => _current != null;
  PlaybackLine? get previous => _current?.previous;
  Duration? get previousDuration => _current?.previousDuration;
  PlaybackLine? get target => _current?.target;

  void cancel() => _active = null;

  /// Called at handoff, after any preflight. Never resurrect a completed or
  /// cancelled tap when an older network callback returns.
  void begin({
    required PlaybackLine? previous,
    Duration? previousDuration,
    required PlaybackLine target,
    required int intent,
    required Duration position,
  }) {
    if (_lastIntent != null && intent <= _lastIntent!) return;
    _lastIntent = intent;
    cancel();
    if ((previous != null && previous.episodeId != target.episodeId) ||
        samePlaybackRoute(previous, target)) {
      return;
    }
    // The failed decoder may publish a different edit before its first frame.
    // Preserve the cut the user actually watched until the handoff settles.
    final reference =
        previous != null &&
            previousDuration != null &&
            previousDuration > Duration.zero
        ? previousDuration
        : null;
    _active = _Switch(previous, target, intent, position, _now(), reference);
  }

  _Switch? _forIntent(int intent) {
    final current = _current;
    if (current == null || intent < current.intent) return null;
    if (intent == current.intent) return current;
    cancel();
    return null;
  }

  void opened({
    required PlaybackLine line,
    required int intent,
    required int serial,
    required Duration position,
  }) {
    final current = _forIntent(intent);
    if (current == null || serial <= current.serial) return;
    if (line.episodeId != current.target.episodeId) {
      cancel();
      return;
    }
    current.serial = serial;
    current.decoded = false;
    current.landed = false;
    current.interrupt();
    if (!samePlaybackRoute(current.target, line)) current.leftTarget = true;
    // A jump to the beginning or an unrelated seek cannot prove resumption.
    current.open = (position - current.position).abs() < _tolerance
        ? line
        : null;
  }

  void firstFrame({
    required PlaybackLine line,
    required int intent,
    required int serial,
    required Duration position,
  }) {
    final current = _forIntent(intent);
    if (current == null || current.decoded || !current.owns(serial, line)) {
      return;
    }
    current.decoded = true;
    current.observeLanding(_now(), position);
  }

  ManualLineSwitchResult? progress({
    required PlaybackLine? line,
    required int intent,
    required int serial,
    required Duration position,
    required bool playing,
    bool buffering = false,
    bool seeking = false,
    double rate = 1,
  }) {
    final current = _forIntent(intent);
    if (current == null ||
        line == null ||
        !current.decoded ||
        !current.owns(serial, line)) {
      return null;
    }
    final now = _now();
    if (!playing ||
        buffering ||
        seeking ||
        !rate.isFinite ||
        rate <= 0 ||
        current.open?.expiresAt?.isAfter(now) == false ||
        line.expiresAt?.isAfter(now) == false) {
      if (seeking) current.landed = false;
      current.interrupt();
      return null;
    }
    if (!current.advanced(now, position, rate)) return null;
    final outcome = !current.leftTarget
        ? ManualLineSwitchOutcome.target
        : samePlaybackRoute(current.previous, line)
        ? ManualLineSwitchOutcome.previous
        : ManualLineSwitchOutcome.alternative;
    cancel();
    return ManualLineSwitchResult._(outcome, current.target, line);
  }
}

final class _Switch {
  _Switch(
    this.previous,
    this.target,
    this.intent,
    this.position,
    this.started,
    this.previousDuration,
  );

  final PlaybackLine? previous;
  final Duration? previousDuration;
  final PlaybackLine target;
  final int intent;
  final Duration position;
  final DateTime started;
  int serial = -1;
  PlaybackLine? open;
  bool decoded = false;
  bool landed = false;
  bool leftTarget = false;

  DateTime? _lastTick;
  Duration _lastPosition = Duration.zero;
  Duration _played = Duration.zero;
  int _advances = 0;

  bool owns(int id, PlaybackLine line) =>
      serial == id && samePlaybackRoute(open, line);

  void interrupt() {
    _lastTick = null;
    _played = Duration.zero;
    _advances = 0;
  }

  void observeLanding(DateTime now, Duration value) {
    // A brief stall resets the two-second observation, but the first decoded
    // position may already be more than two seconds in the past.
    final continuous =
        landed &&
        value >= _lastPosition &&
        value - _lastPosition <= const Duration(milliseconds: 500);
    if (!continuous &&
        (position - value).abs() >= ManualLineSwitch._tolerance) {
      return;
    }
    landed = true;
    _lastTick = now;
    _lastPosition = value;
  }

  bool advanced(DateTime now, Duration value, double rate) {
    final last = _lastTick;
    if (last == null) {
      observeLanding(now, value);
      return false;
    }
    final elapsed = now.difference(last);
    final movement = value - _lastPosition;
    if (elapsed.isNegative ||
        elapsed > ManualLineSwitch._sustain ||
        movement.isNegative ||
        movement.inMicroseconds > elapsed.inMicroseconds * rate + 500000) {
      interrupt();
      observeLanding(now, value);
      return false;
    }
    if (movement == Duration.zero || elapsed == Duration.zero) return false;
    _lastTick = now;
    _lastPosition = value;
    // Do not credit time spent frozen, a seek, or a burst of late callbacks.
    final played = movement.inMicroseconds / rate;
    _played += played < elapsed.inMicroseconds
        ? Duration(microseconds: played.round())
        : elapsed;
    _advances++;
    return _advances >= 2 && _played >= ManualLineSwitch._sustain;
  }
}
