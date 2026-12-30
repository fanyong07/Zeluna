import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../playback_budget.dart';
import '../playback_line_display.dart';

enum NativeStallEvidence { underrun, slowPackets }

/// An MP4 demuxer may receive a few packets per second while still being
/// unable to feed the decoder. Require a whole window of consistent native
/// starvation, independently of worker byte counts and buffering hints.
final class NativeSlowPacketWindow {
  static const confirmationWindow = Duration(seconds: 10);
  static const _maxGap = Duration(milliseconds: 1500);
  static const _motion = Duration(milliseconds: 250);
  ({Duration at, Duration position, Duration buffer})? _first;
  ({Duration at, Duration position, Duration buffer})? _last;

  bool get confirming => _first?.at != _last?.at;
  bool get starved => _last != null;

  void clear() => _first = _last = null;

  static Future<Object?> read(Future<String> Function() readCache) async {
    try {
      return jsonDecode(
        await readCache().timeout(const Duration(milliseconds: 300)),
      );
    } catch (_) {
      // A missing or unsupported property cannot prove starvation.
      return null;
    }
  }

  bool observe({
    required Duration at,
    required Duration position,
    required Duration buffer,
    required Object? state,
  }) {
    if (state
        case {
          'underrun': true,
          'idle': false,
          'eof': false,
          'eof-cached': false,
          'fw-bytes': int queued && >= 0,
          'cache-duration': num seconds && >= 0 && < 2,
          'total-bytes': int bytes && > 0,
          'cache-end': num end && >= 0,
          'reader-pts': num reader && >= 0,
        }
        when end.isFinite &&
            reader.isFinite &&
            reader <= end &&
            queued < bytes &&
            (queued == 0) == (seconds == 0) &&
            (end - reader - seconds).abs() <= 0.002 &&
            (end - buffer.inMicroseconds / Duration.microsecondsPerSecond)
                    .abs() <=
                0.05 &&
            end >= position.inMicroseconds / Duration.microsecondsPerSecond &&
            position >= Duration.zero &&
            buffer >= position &&
            buffer - position < const Duration(seconds: 2)) {
      final first = _first;
      final last = _last;
      final sample = (at: at, position: position, buffer: buffer);
      _last = sample;
      if (first == null ||
          last == null ||
          at < last.at ||
          at - last.at > _maxGap ||
          position < last.position ||
          buffer < last.buffer ||
          position - first.position >= _motion ||
          buffer - first.buffer >= const Duration(seconds: 1) ||
          buffer - last.buffer >= _motion) {
        // A burst just before the deadline is a fresh chance to recover.
        _first = sample;
        return false;
      }
      if (at - first.at < confirmationWindow) return false;
      clear();
      return true;
    }
    clear();
    return false;
  }
}

/// Owns every timer that may initiate playback recovery. Callbacks are
/// cancelled together so no recovery work can outlive its playback page.
final class PlaybackRecoveryController {
  static const stallWatchdogInterval = Duration(seconds: 1);
  static const backupVerificationTimeout = Duration(seconds: 7);
  static final _backupLeadTime =
      backupVerificationTimeout + stallWatchdogInterval;

  PlaybackRecoveryController({DateTime Function()? now})
    : _now = now ?? DateTime.now {
    _lastProgressAt = _now();
  }

  final DateTime Function() _now;
  Timer? _stallWatchdogTimer;
  Timer? _backupLookupTimer;
  Timer? _currentLineRetryTimer;
  Timer? _nativeErrorObservation;
  Duration _lastProgressPosition = Duration.zero;
  late DateTime _lastProgressAt;
  DateTime? _lastStallRecoveryAt;
  DateTime? _stallSuppressedUntil;
  DateTime? _timelineResetAt;
  bool _readFailure = false;
  ({Duration position, DateTime since})? _stationaryTail;

  static bool atTerminalFrames(Duration position, Duration duration) {
    final left = duration - position;
    return duration >= const Duration(seconds: 30) &&
        !left.isNegative &&
        left <= const Duration(milliseconds: 150);
  }

  /// Only a stopped clock at the last video frames is eligible for a short
  /// same-media replay. This observation is never an end-of-episode signal.
  bool terminalFrameStalled({
    required bool eligible,
    required Duration position,
    required Duration duration,
  }) {
    if (_disposed ||
        !eligible ||
        _readFailure ||
        hasTimelineReset ||
        !atTerminalFrames(position, duration)) {
      _stationaryTail = null;
      return false;
    }
    final previous = _stationaryTail;
    if (previous == null || previous.position != position) {
      _stationaryTail = (position: position, since: _now());
      return false;
    }
    return _now().difference(previous.since) >= const Duration(seconds: 6);
  }

  Duration? _lastDrainBuffer;
  DateTime? _lastUnavailable;
  bool _repeatedUnavailable = false;
  Duration? _starvedAt;
  bool _backupRefreshClaimed = false;
  bool _backupSearchClaimed = false;
  ({Duration target, DateTime until, bool automatic})? _nativeSeek;
  ({Duration target, Duration end, DateTime until})? _seekWindow;
  bool _seekReadFailed = false;
  DateTime? _lastSeekAt;
  final _bufferSamples = Queue<({DateTime end, Duration blocked})>();
  final _bufferEpisodes = Queue<DateTime>();
  DateTime? _bufferObservationStarted;
  DateTime? _lastBufferSample;
  Duration? _bufferAtStall;
  DateTime? _bufferGrewAt;
  bool _wasBuffering = false;
  bool lastRecoveryWasRepeatedBuffering = false;
  bool _autoSwitching = false;
  ({Future<void> Function(Duration) attempt, Duration position})?
  _pendingSwitch;
  bool _disposed = false;

  DateTime? _nativeFrameAt;
  Duration? _seekEcho;
  Object? _pendingDrain;
  Timer? _drainDeadline;
  ({Object key, DateTime since, DateTime at})? _drain;
  final _slowPackets = NativeSlowPacketWindow();

  bool get hasNativePacketShortage =>
      _pendingDrain == null && _slowPackets.starved;
  bool get confirmingNativeUnderrun =>
      _drain?.since != _drain?.at || _slowPackets.confirming;

  void noteNativeFrame() {
    clearNativeUnderrun();
    _nativeFrameAt = _now();
  }

  void clearNativeUnderrun({bool preserveSlowPackets = false}) {
    _drainDeadline?.cancel();
    _drainDeadline = null;
    _pendingDrain = _drain = null;
    // Only clock and buffer notifications may preserve the bounded window.
    // Pause, seek, network and media changes invalidate both observations.
    if (!preserveSlowPackets) _slowPackets.clear();
  }

  // mpv can retain its last positive input rate while a network read hangs.
  // Require an unchanged demuxer at every tick. For checked MP4 mirrors
  // the reader may be blocked with a few unusable audio packets left.
  Future<bool> observeNativeUnderrun({
    required Duration position,
    required Duration buffer,
    required Future<String> Function() readCache,
    bool allowFrozenPackets = false,
    void Function()? onDeadline,
  }) async {
    return await observeNativeStall(
          position: position,
          buffer: buffer,
          readCache: readCache,
          starved: true,
          allowFrozenPackets: allowFrozenPackets,
          allowSlowPackets: false,
          onDeadline: onDeadline,
        ) ==
        NativeStallEvidence.underrun;
  }

  /// The strict empty/frozen queue and the slower trickle check share a
  /// single property read. Only the owner can authorize a verified spare.
  Future<NativeStallEvidence?> observeNativeStall({
    required Duration position,
    required Duration buffer,
    required Future<String> Function() readCache,
    required bool starved,
    required bool allowFrozenPackets,
    required bool allowSlowPackets,
    void Function()? onDeadline,
  }) async {
    if (_pendingDrain != null) return null;
    final previous = _drain;
    final frame = _nativeFrameAt;
    if (_disposed ||
        frame == null ||
        seekInProgress ||
        hasTimelineReset ||
        (!starved && !allowSlowPackets)) {
      clearNativeUnderrun();
      return null;
    }
    final token = _pendingDrain = Object();
    final state = await NativeSlowPacketWindow.read(readCache);
    if (_disposed || _pendingDrain != token) return null;
    _pendingDrain = _drain = null;
    final now = _now();
    if (!allowSlowPackets) _slowPackets.clear();
    final slow =
        allowSlowPackets &&
        _slowPackets.observe(
          at: now.difference(frame),
          position: position,
          buffer: buffer,
          state: state,
        );
    final fallback = slow ? NativeStallEvidence.slowPackets : null;
    if (!starved) return fallback;
    if (state case {
      'underrun': true,
      'idle': false,
      'eof': false,
      'fw-bytes': int queued && >= 0,
      'cache-duration': num seconds && >= 0,
      'total-bytes': int bytes && > 0,
      'cache-end': num end && >= 0,
      'reader-pts': num reader && >= 0,
    } when end.isFinite && reader.isFinite) {
      if (queued != 0 || seconds != 0) {
        // The player, reader and demuxer must all agree that very little
        // remains. A trailing timestamp alone is not proof of starvation.
        if (!allowFrozenPackets ||
            state['eof-cached'] != false ||
            queued == 0 ||
            queued > 16 * 1024 ||
            queued >= bytes ||
            seconds <= 0 ||
            seconds > 0.25 ||
            reader > end ||
            (end - reader - seconds).abs() > 0.002 ||
            (end - buffer.inMicroseconds / Duration.microsecondsPerSecond)
                    .abs() >
                0.05 ||
            end < position.inMicroseconds / Duration.microsecondsPerSecond) {
          return fallback;
        }
      }
      final key = (position, buffer, bytes, end, reader, queued, seconds);
      final continuous =
          previous != null &&
          previous.key == key &&
          !now.isBefore(previous.at) &&
          now.difference(previous.at) <= const Duration(milliseconds: 1500);
      final since = continuous ? previous.since : now;
      if (now.difference(since) >= playbackStallDetectionWindow &&
          now.difference(frame) >= playbackStallRecoveryCooldown) {
        _slowPackets.clear();
        return NativeStallEvidence.underrun;
      }
      _drain = (key: key, since: since, at: now);
      // An edge sample anchors one final check. Regular samples keep their
      // original phase so explicit HTTP failures cannot be delayed.
      if (onDeadline != null) {
        _drainDeadline?.cancel();
        _drainDeadline = Timer(playbackStallDetectionWindow, () {
          if (!_disposed && _drain?.since == since) onDeadline();
        });
      }
    }
    return fallback;
  }

  Timer? get backupLookupTimer => _backupLookupTimer;
  bool get isDisposed => _disposed;
  bool get isAutoSwitching => _autoSwitching;
  bool get hasTimelineReset => _timelineResetAt != null;

  // A queued command can outlive keyboard auto-repeat and the tail timer.
  // Never let a recovery replace it before the new clock has taken over.
  bool get seekInProgress => _nativeSeek != null || _seekEcho != null;

  // An end notification can belong to the old clock while a manual seek
  // is queued. A seek to the exact end and our own retry still allow EOF.
  bool awaitingUserSeek(Duration duration) {
    final seek = _nativeSeek;
    return seek != null &&
        !seek.automatic &&
        (duration <= Duration.zero || seek.target < duration);
  }

  // An unacknowledged seek can outlive a key repeat. Stop accumulating
  // once playback advances or the input burst goes quiet.
  bool get hasRecentNativeSeek {
    final started = _lastSeekAt;
    return seekInProgress &&
        started != null &&
        _now().difference(started).abs() < const Duration(seconds: 1);
  }

  void resetNativeTimeline() {
    _seekWindow = null;
    _seekReadFailed = false;
    _resetSeekClock();
  }

  void _resetSeekClock() {
    _timelineResetAt = null;
    _nativeSeek = null;
    _seekEcho = null;
    _readFailure = _backupRefreshClaimed = _backupSearchClaimed = false;
    clearMediaLoss();
  }

  void expectNativeSeek(
    Duration target, {
    bool automatic = false,
    Duration? guardEnd,
  }) {
    resetNativeTimeline();
    final now = _now();
    final until = now.add(const Duration(seconds: 15));
    _lastSeekAt = now;
    _nativeSeek = (target: target, until: until, automatic: automatic);
    if (!automatic &&
        guardEnd != null &&
        guardEnd - target > const Duration(seconds: 15)) {
      _seekWindow = (target: target, end: guardEnd, until: until);
    }
  }

  // A seek echo acknowledges the command, not a decoded frame at the target.
  // An exhausted media read can make mpv emit the file duration and EOF next.
  Duration? get failedSeekTarget {
    final window = _seekWindow;
    if (_disposed ||
        !_seekReadFailed ||
        window == null ||
        (_seekEcho == null && !_now().isBefore(window.until))) {
      return null;
    }
    return window.target;
  }

  void noteReadFailure({
    bool unavailable = false,
    bool blocked = false,
    bool trackStarvation = true,
  }) {
    if (_disposed) return;
    _readFailure = true;
    if (!unavailable && !blocked) return;
    if (_seekWindow != null) _seekReadFailed = true;
    if (!trackStarvation) return;
    final now = _now();
    _repeatedUnavailable = blocked || _recentLoss(now);
    _lastUnavailable = now;
  }

  void clearMediaLoss() {
    clearNativeUnderrun();
    _lastDrainBuffer = null;
    _lastUnavailable = null;
    _starvedAt = null;
    _repeatedUnavailable = false;
  }

  bool _recentLoss(DateTime now) =>
      _lastUnavailable != null &&
      now.difference(_lastUnavailable!) <= const Duration(seconds: 8);

  // A speculative failure, a single missing segment or buffering alone
  // never proves media loss. Sample the decoded clock on two watchdog
  // ticks after exhausted demand reads, while the available cache is empty.
  bool mediaUnavailable({
    required bool starved,
    required Duration position,
    bool singleFile = false,
  }) {
    final now = _now();
    if (_disposed || !starved || !_recentLoss(now)) {
      _starvedAt = null;
      return false;
    }
    // A failed MP4 seek may leave mpv waiting on the same empty byte range
    // rather than issuing a second read. Require its acknowledged position,
    // sustained starvation and an actual failure of the guarded media.
    final stalledSeek =
        singleFile &&
        !_repeatedUnavailable &&
        _seekEcho != null &&
        failedSeekTarget != null &&
        (position - _seekEcho!).abs() < const Duration(milliseconds: 250);
    if (!_repeatedUnavailable && !stalledSeek) {
      _starvedAt = null;
      return false;
    }
    final last = _starvedAt;
    _starvedAt = position;
    return last == position &&
        (!stalledSeek ||
            now.difference(_lastUnavailable!) >= const Duration(seconds: 3));
  }

  /// A failed read can precede starvation by minutes. Leave one device check
  /// plus a watchdog tick in viewing time, even when playback speed changes.
  bool claimBackupRefresh({
    bool Function()? needsLookup,
    bool Function()? readyAfterLookup,
    required Duration position,
    required Duration buffer,
    required bool receivingMedia,
    double rate = 1,
    Duration duration = Duration.zero,
  }) {
    if (_disposed || !_readFailure || _backupRefreshClaimed) return false;
    // Direct streams have no worker byte counters. A growing playable end
    // still shows delivery. A stale endpoint behind the clock proves nothing.
    final previous = _lastDrainBuffer;
    _lastDrainBuffer = buffer;
    if (receivingMedia ||
        position <= Duration.zero ||
        (duration > Duration.zero && buffer >= duration) ||
        (previous != null && buffer > previous && buffer > position) ||
        playbackWallTime(buffer - position, rate) > _backupLeadTime) {
      return false;
    }
    // Starting or joining discovery is not a device check. Keep one
    // verification for a later result, only while media loss is confirmed.
    if (_backupSearchClaimed) {
      if (readyAfterLookup?.call() != true) return false;
    } else if (needsLookup?.call() == true) {
      _backupSearchClaimed = true;
      return true;
    }
    _backupRefreshClaimed = true;
    return true;
  }

  /// Some VOD playlists splice a new clock starting at zero into the middle
  /// of the programme. Keep the last programme position for progress, skips
  /// and fallback. A single delayed timestamp is harmless if the next one
  /// returns to the original timeline.
  bool acceptNativePosition({
    required Duration previous,
    required Duration incoming,
  }) {
    if (_disposed) return false;
    final seek = _nativeSeek;
    final now = _now();
    final window = _seekWindow;
    if (window != null) {
      final advance = incoming - window.target;
      // A delayed network error can arrive after the command timeout.
      // Only an acknowledged, unmoving seek retains its guard that long.
      if ((_seekEcho == null && !now.isBefore(window.until)) ||
          (advance >= const Duration(milliseconds: 250) &&
              advance < const Duration(seconds: 10))) {
        _seekWindow = null;
      } else if (incoming >= window.end - const Duration(seconds: 1)) {
        // Never publish an impossible jump to history or the credits skipper.
        return false;
      }
    }
    if (seek != null) {
      if (!now.isBefore(seek.until)) {
        _nativeSeek = null;
        _seekEcho = incoming;
      } else if ((incoming - seek.target).abs() < const Duration(seconds: 5)) {
        _resetSeekClock();
        // A seek target can be echoed while mpv still reports the previous
        // empty queue. Wait for movement on the new playback clock.
        _seekEcho = incoming > seek.target ? incoming : seek.target;
        return true;
      }
    }
    if ((incoming <= const Duration(seconds: 10) || hasTimelineReset) &&
        previous >= const Duration(seconds: 30) &&
        previous - incoming >= const Duration(seconds: 15)) {
      _timelineResetAt ??= now;
      return false;
    }
    final echo = _seekEcho;
    if (echo != null && incoming - echo >= const Duration(milliseconds: 250)) {
      _seekEcho = null;
    }
    _timelineResetAt = null;
    return true;
  }

  void resetStallWatchdog({
    required Duration position,
    Duration grace = Duration.zero,
  }) {
    if (_disposed) return;
    final now = _now();
    _stationaryTail = null;
    _lastProgressPosition = position;
    _lastProgressAt = now;
    _stallSuppressedUntil = grace > Duration.zero ? now.add(grace) : null;
    _resetBufferHealth();
  }

  void notePlaybackProgress(Duration value) {
    if (_disposed) return;
    if (_stationaryTail?.position != value) _stationaryTail = null;
    // A starved decoder can still emit tiny timestamp advances. Accumulate
    // them instead of restarting a five-second watchdog on every clock tick.
    final movedForward =
        value - _lastProgressPosition >= const Duration(milliseconds: 250);
    final jumpedBackward =
        _lastProgressPosition - value > const Duration(seconds: 1);
    if (!movedForward && !jumpedBackward) return;
    if (jumpedBackward) _resetBufferHealth();
    _lastProgressPosition = value;
    _lastProgressAt = _now();
  }

  bool shouldRecoverFromStall({
    required bool recoveryBlocked,
    bool hasVerifiedBackup = false,
    bool receivingMedia = false,
    required bool appInForeground,
    required bool playing,
    required bool buffering,
    required bool loading,
    required bool playbackFailed,
    required Duration position,
    required Duration duration,
    required Duration buffer,
  }) {
    if (_disposed) return false;
    final now = _now();
    final suppressedUntil = _stallSuppressedUntil;
    if (recoveryBlocked ||
        !appInForeground ||
        !playing ||
        loading ||
        playbackFailed ||
        position <= Duration.zero ||
        (duration > Duration.zero &&
            duration - position <= const Duration(seconds: 3)) ||
        (suppressedUntil != null && now.isBefore(suppressedUntil))) {
      if (hasTimelineReset) _timelineResetAt = now;
      _lastProgressAt = now;
      _lastProgressPosition = position;
      _resetBufferHealth();
      return false;
    }
    final lastRecovery = _lastStallRecoveryAt;
    final sinceLastRecovery = lastRecovery == null
        ? const Duration(days: 365)
        : now.difference(lastRecovery);
    final repeatedBuffering = _recordBufferHealth(
      now,
      buffering &&
          playbackBufferedAhead(position: position, buffer: buffer) <=
              playbackStallBufferThreshold,
      fastRecovery:
          hasVerifiedBackup &&
          sinceLastRecovery >= playbackStallRecoveryCooldown &&
          playbackRecoveryPosition(position) > Duration.zero,
    );
    final clockLost =
        _timelineResetAt != null &&
        now.difference(_timelineResetAt!) >= const Duration(seconds: 2) &&
        sinceLastRecovery >= playbackStallRecoveryCooldown;
    final stalledFor = now.difference(_lastProgressAt);
    // Even a verified backup needs to open and seek. Preserve a growing
    // download instead of interrupting it at the three-second mark.
    final filling = _observeBufferGrowth(now, buffering, buffer);
    final shouldRecover = playbackShouldRecoverFromStall(
      appInForeground: appInForeground,
      playing: playing,
      buffering: buffering,
      loading: loading,
      playbackFailed: playbackFailed,
      position: position,
      duration: duration,
      buffer: buffer,
      stalledFor: stalledFor,
      sinceLastRecovery: sinceLastRecovery,
      hasVerifiedBackup: hasVerifiedBackup,
    );
    if (!shouldRecover && !repeatedBuffering && !clockLost) return false;
    if (!repeatedBuffering && !clockLost && buffering) {
      if ((filling || receivingMedia) &&
          stalledFor < playbackFrozenClockWindow) {
        return false;
      }
      // mpv deliberately pauses until its resume buffer is full. Only
      // grant the last second of cache extra time when both the download
      // and the decoded timeline are advancing. Never reset the deadline.
      final ahead = playbackBufferedAhead(position: position, buffer: buffer);
      if (filling &&
          receivingMedia &&
          ahead >= playbackStallBufferThreshold &&
          ahead < publicWorkerResumeBuffer &&
          stalledFor < playbackFrozenClockWindow + const Duration(seconds: 6)) {
        return false;
      }
    }
    _lastStallRecoveryAt = now;
    resetStallWatchdog(
      position: position,
      grace: playbackStallRecoveryCooldown,
    );
    lastRecoveryWasRepeatedBuffering = repeatedBuffering;
    return true;
  }

  bool _observeBufferGrowth(DateTime now, bool buffering, Duration buffer) {
    final previous = _bufferAtStall;
    if (!buffering || previous == null || buffer < previous) {
      _bufferAtStall = buffering ? buffer : null;
      _bufferGrewAt = null;
      return false;
    }
    if (buffer - previous >= const Duration(milliseconds: 80)) {
      _bufferAtStall = buffer;
      _bufferGrewAt = now;
    }
    return _bufferGrewAt != null &&
        now.difference(_bufferGrewAt!) < const Duration(seconds: 2);
  }

  void _resetBufferHealth() {
    _bufferSamples.clear();
    _bufferEpisodes.clear();
    _bufferObservationStarted = null;
    _lastBufferSample = null;
    _bufferAtStall = null;
    _bufferGrewAt = null;
    _wasBuffering = false;
  }

  // The existing one-second watchdog also catches a route that downloads a
  // second of video between repeated three/four-second stalls. Short progress
  // resets the continuous-stall clock, but must not erase this bounded window.
  bool _recordBufferHealth(
    DateTime now,
    bool buffering, {
    required bool fastRecovery,
  }) {
    const window = Duration(seconds: 20);
    final previous = _lastBufferSample;
    if (previous != null &&
        now.difference(previous) > const Duration(seconds: 3)) {
      _resetBufferHealth();
    }
    _bufferObservationStarted ??= now;
    final last = _lastBufferSample;
    if (last != null && _wasBuffering) {
      _bufferSamples.add((end: now, blocked: now.difference(last)));
    }
    if (buffering && !_wasBuffering) _bufferEpisodes.add(now);
    _lastBufferSample = now;
    _wasBuffering = buffering;
    final cutoff = now.subtract(window);
    while (_bufferSamples.isNotEmpty &&
        !_bufferSamples.first.end.isAfter(cutoff)) {
      _bufferSamples.removeFirst();
    }
    while (_bufferEpisodes.isNotEmpty &&
        _bufferEpisodes.first.isBefore(cutoff)) {
      _bufferEpisodes.removeFirst();
    }
    final blocked = _bufferSamples.fold<Duration>(Duration.zero, (sum, sample) {
      final start = sample.end.subtract(sample.blocked);
      return sum +
          (start.isBefore(cutoff)
              ? sample.end.difference(cutoff)
              : sample.blocked);
    });
    if (!buffering || _bufferEpisodes.length < 3) return false;
    final observed = now.difference(_bufferObservationStarted!);
    // Repeated short bursts can consume half of playback without ever
    // reaching the continuous-stall window. Require a device-verified spare
    // before acting early. Never switch after playback has already resumed.
    if (fastRecovery &&
        observed >= const Duration(seconds: 8) &&
        blocked >= const Duration(seconds: 5)) {
      return true;
    }
    return observed >= const Duration(seconds: 12) &&
        blocked >= const Duration(seconds: 8);
  }

  Future<void> runAutoSwitch({
    Duration? resumePosition,
    required Future<void> Function(Duration resumePosition) attempt,
  }) async {
    if (_disposed) return;
    final pending = _pendingSwitch?.position ?? Duration.zero;
    final position = playbackRecoveryPosition(resumePosition ?? pending);
    if (_autoSwitching) {
      _pendingSwitch = (
        attempt: attempt,
        position: position > pending ? position : pending,
      );
      return;
    }
    clearPendingAutoSwitch();
    _autoSwitching = true;
    try {
      await attempt(position);
    } finally {
      _autoSwitching = false;
      if (_pendingSwitch != null && !_disposed) {
        scheduleMicrotask(() {
          // Keep pending work revocable until dispatch, including manual resets.
          final next = _pendingSwitch;
          if (_disposed || next == null) return;
          unawaited(
            runAutoSwitch(resumePosition: next.position, attempt: next.attempt),
          );
        });
      }
    }
  }

  void clearPendingAutoSwitch() => _pendingSwitch = null;

  void startStallWatchdog(Duration interval, void Function() onTick) {
    _stallWatchdogTimer?.cancel();
    if (_disposed) return;
    _stallWatchdogTimer = Timer.periodic(interval, (_) {
      if (!_disposed) onTick();
    });
  }

  void replaceBackupLookupTimer(Timer? timer) {
    _backupLookupTimer?.cancel();
    _backupLookupTimer = _disposed ? null : timer;
    if (_disposed) timer?.cancel();
  }

  void cancelBackupLookup() {
    _backupLookupTimer?.cancel();
    _backupLookupTimer = null;
  }

  void scheduleCurrentLineRetry(
    Duration delay,
    FutureOr<void> Function() retry,
  ) {
    _currentLineRetryTimer?.cancel();
    if (_disposed) return;
    _currentLineRetryTimer = Timer(delay, () {
      _currentLineRetryTimer = null;
      if (!_disposed) unawaited(Future<void>.sync(retry));
    });
  }

  void cancelCurrentLineRetry() {
    _currentLineRetryTimer?.cancel();
    _currentLineRetryTimer = null;
  }

  /// libmpv also forwards recoverable network/decoder log entries as errors.
  /// Sample video time independently of the audio clock. A burst of messages
  /// must not keep extending the deadline, or outlive a manual seek/new open.
  bool observeNativeError({
    required Future<Duration?> Function() readVideoTime,
    required void Function(bool? videoAdvanced) onCheck,
    Duration delay = const Duration(milliseconds: 1800),
  }) {
    if (_disposed || _nativeErrorObservation != null) return false;
    Future<Duration?> sample() async {
      try {
        return await readVideoTime().timeout(const Duration(milliseconds: 300));
      } catch (_) {
        // Some video outputs don't expose video-pts. Use the playback clock.
        return null;
      }
    }

    final initial = sample();
    late final Timer timer;
    _nativeErrorObservation = timer = Timer(delay, () async {
      final before = await initial;
      if (_nativeErrorObservation != timer) return;
      final after = await sample();
      if (_nativeErrorObservation != timer) return;
      _nativeErrorObservation = null;
      onCheck(before == null || after == null ? null : after > before);
    });
    return true;
  }

  void cancelNativeErrorObservation() {
    _nativeErrorObservation?.cancel();
    _nativeErrorObservation = null;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stallWatchdogTimer?.cancel();
    _stallWatchdogTimer = null;
    clearNativeUnderrun();
    cancelBackupLookup();
    cancelCurrentLineRetry();
    cancelNativeErrorObservation();
    clearPendingAutoSwitch();
  }
}
