import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../playback/verified_vod_manifests.dart';
import '../lines/playback_recovery_controller.dart' show NativeSlowPacketWindow;
import '../playback_budget.dart';
import '../playback_line_display.dart';
import '../local_media.dart';
import 'native_playback_gate_stub.dart'
    if (dart.library.io) 'native_playback_gate_io.dart';
import 'native_video_compatibility.dart';
import 'native_android_surface_controller.dart';
import 'media_transport_failure.dart';
import 'native_media_transport_stub.dart'
    if (dart.library.io) 'native_media_transport_io.dart';
import 'native_startup_audio_sync.dart';
import 'verified_media_range.dart' show MediaReadWindow;

/// Rejects shared media-kit stream events while a media open is being
/// replaced, and after a newer open has taken ownership of the player.
final class NativeMediaEventGuard {
  int? _openSerial;
  String? _mediaUri;
  var _ready = false;

  bool get isTransitioning => _openSerial != null && !_ready;

  void beginOpen({required int openSerial, required String mediaUri}) {
    _openSerial = openSerial;
    _mediaUri = mediaUri;
    _ready = false;
  }

  void finishOpen({required int openSerial}) {
    if (_openSerial == openSerial) _ready = true;
  }

  void invalidate() {
    _openSerial = null;
    _mediaUri = null;
    _ready = false;
  }

  static String? currentUri(PlayerState state) {
    final playlist = state.playlist;
    final index = playlist.index;
    return index >= 0 && index < playlist.medias.length
        ? playlist.medias[index].uri
        : null;
  }

  bool isCurrent({
    required int currentOpenSerial,
    required String? playerMediaUri,
  }) {
    return _ready &&
        _openSerial == currentOpenSerial &&
        _mediaUri != null &&
        _mediaUri == playerMediaUri;
  }

  NativePlaybackStartupSnapshot readStartupSnapshot({
    required int currentOpenSerial,
    required PlayerState playerState,
    required bool hasAlternative,
    bool hasVerifiedAlternative = false,
    bool decodedFrame = false,
    bool receivingMedia = false,
  }) {
    final uri = currentUri(playerState);
    final current = isCurrent(
      currentOpenSerial: currentOpenSerial,
      playerMediaUri: uri,
    );
    // Startup stream events may precede the playlist identity and be rejected.
    // Sample the authoritative backend, not the UI values those events missed.
    // Unknown ownership is still initializing, not evidence of a dead stream;
    // the hard deadline remains active, and old media progress never leaks in.
    return NativePlaybackStartupSnapshot(
      playing: current && playerState.playing,
      position: current ? playerState.position : Duration.zero,
      buffer: current ? playerState.buffer : Duration.zero,
      buffering: !current || playerState.buffering,
      matchesCurrentOpen: current,
      hasAlternative: hasAlternative,
      hasVerifiedAlternative: current && hasVerifiedAlternative,
      hasVideoMetadata:
          current &&
          playerState.duration > Duration.zero &&
          (playerState.videoParams.w ?? 0) > 0 &&
          (playerState.videoParams.h ?? 0) > 0,
      decodedFrame: current && decodedFrame,
      receivingMedia: current && receivingMedia,
    );
  }

  bool acceptsValue<T>({
    required int currentOpenSerial,
    required String? playerMediaUri,
    required T eventValue,
    required T playerStateValue,
  }) {
    return isCurrent(
          currentOpenSerial: currentOpenSerial,
          playerMediaUri: playerMediaUri,
        ) &&
        eventValue == playerStateValue;
  }
}

// Exactly one owner of seek retries. Native opens and explicit HLS seeks
// first wait for the decoder. A correction can never schedule another.
enum _SeekPhase { retry, nativeStart, segmentedStart, correction }

/// Owns delayed native resume seeks and rejects work from stale media opens.
final class NativeResumeSeekController {
  NativeResumeSeekController({
    required int Function() readOpenSerial,
    required Future<void> Function(Duration) seek,
    this.setPreroll,
    Duration initialDelay = const Duration(milliseconds: 250),
    Duration retryDelay = const Duration(seconds: 2),
    Duration seekTimeout = const Duration(seconds: 10),
    int maxAttempts = 15,
  }) : _readOpenSerial = readOpenSerial,
       _seek = seek,
       _initialDelay = initialDelay,
       _retryDelay = retryDelay,
       _seekTimeout = seekTimeout,
       _maxAttempts = maxAttempts;

  final int Function() _readOpenSerial;
  final Future<void> Function(Duration) _seek;
  final void Function(Duration)? setPreroll;
  final Duration _initialDelay;
  final Duration _retryDelay;
  final Duration _seekTimeout;
  final int _maxAttempts;

  Timer? _timer;
  Timer? _seekDeadlineTimer;
  Timer? _nativeStartGrace;
  bool _seekTimedOut = false;
  _SeekPhase _phase = _SeekPhase.retry;
  bool get _waitingForNativeStart =>
      _phase == _SeekPhase.nativeStart || _phase == _SeekPhase.segmentedStart;
  Duration? _scrubFrom;
  void Function(Duration)? _scrubPreroll;
  void Function(Duration)? get _activePreroll => _scrubPreroll ?? setPreroll;
  Duration? _preroll;
  bool _resetOpeningPreroll = false;
  bool get correctingOvershoot => _preroll != null;
  bool _publicVod = false;
  Duration? _secondLanding;
  Duration? _target;
  int? _openSerial;
  int _attempts = 0;
  int _generation = 0;
  bool _seeking = false;
  bool _disposed = false;

  Timer? get timer => _timer;
  Duration? get target => _target;
  int get attempts => _attempts;
  bool get isPending => _target != null;
  // An exhausted target is kept for the next line, but must not prevent the
  // stalled player from recovering forever after all retries have stopped.
  bool get blocksStallRecovery =>
      isPending &&
      !_seekTimedOut &&
      (!_waitingForNativeStart || _nativeStartGrace != null) &&
      (_attempts < _maxAttempts || _seeking);
  bool get isSeeking => _seeking;
  bool get isDisposed => _disposed;

  Duration recoveryPosition(Duration current) {
    final target = _target;
    final position = target != null && (target > current || correctingOvershoot)
        ? target
        : current;
    return playbackRecoveryPosition(position);
  }

  void arm({
    required int openSerial,
    required Duration position,
    bool startRequested = false,
    bool segmented = false,
    bool publicVod = false,
    bool openingPreroll = false,
    Duration? scrubFrom,
    void Function(Duration)? scrubPreroll,
  }) {
    if (_disposed) return;
    cancel();
    _target = position;
    _openSerial = openSerial;
    if (startRequested) {
      _phase = segmented ? _SeekPhase.segmentedStart : _SeekPhase.nativeStart;
      if (segmented && scrubFrom != null) _scrubPreroll = scrubPreroll;
      _publicVod =
          segmented &&
          _activePreroll != null &&
          (publicVod || scrubFrom != null);
      _resetOpeningPreroll = _publicVod && openingPreroll;
      _scrubFrom = scrubFrom;
      // The demuxer may echo --start, then never produce a real tick. Let
      // the stall watchdog take over after the grace period. Keep the target
      // for a backup or late first tick without issuing a blind seek.
      _nativeStartGrace = Timer(_seekTimeout, () {
        _nativeStartGrace = null;
        if (_scrubFrom != null) cancel();
      });
    } else {
      _schedule(_initialDelay);
    }
  }

  void clampToDuration(Duration duration) {
    final target = _target;
    if (_disposed ||
        target == null ||
        duration <= Duration.zero ||
        _openSerial != _readOpenSerial()) {
      return;
    }
    const safetyMargin = Duration(seconds: 3);
    if (target < duration - safetyMargin) return;
    if (duration <= safetyMargin) {
      cancel();
      return;
    }
    _target = duration - safetyMargin;
    // If mpv was opened with --start past EOF, the demuxer cannot land on the
    // requested offset on its own. Release the native-start wait so the
    // caller's nudge(mediaReady: true) actively seeks to the clamped position.
    if (_waitingForNativeStart) {
      _phase = _SeekPhase.retry;
      _nativeStartGrace?.cancel();
      _nativeStartGrace = null;
    }
  }

  void nudge({bool mediaReady = false}) {
    if (_disposed || _seekTimedOut || _openSerial != _readOpenSerial()) return;
    if (_phase != _SeekPhase.retry) return;
    if (mediaReady) {
      _timer?.cancel();
      _timer = null;
      if (_attempts >= _maxAttempts) _attempts = 0;
    }
    _schedule(Duration.zero);
  }

  void handleProgress(Duration value) {
    final target = _target;
    if (_disposed || target == null || _openSerial != _readOpenSerial()) {
      return;
    }
    // mpv echoes --start before decoding. A segmented stream may then land
    // several seconds into the next GOP. Keep the original target until the
    // first real tick, and make at most one corrective backwards seek. If
    // that rendition has a gap, repeated backwards seeks would loop forever.
    // mpv is sent whole milliseconds. Converting its time-pos double back
    // to integer microseconds can truncate a scrub echo by one microsecond.
    final roundedScrubEcho =
        _scrubPreroll != null &&
        value.inMicroseconds + 1 ==
            target.inMilliseconds * Duration.microsecondsPerMillisecond;
    if ((_waitingForNativeStart || correctingOvershoot) &&
        (value.inMilliseconds == target.inMilliseconds || roundedScrubEcho)) {
      // A seek echo can precede a jump to the wrong segment. It is not
      // a decoded frame, nor permission to restore the original offset.
      if (_scrubFrom != null) _scrubFrom = target;
      return;
    }
    final from = _scrubFrom;
    if (from != null && _waitingForNativeStart) {
      // The previous segment can emit a final tick before the new command.
      // Ignore it and any undershoot. An explicit seek never retries those.
      if (value < target - const Duration(seconds: 2) ||
          ((value - from).abs() < const Duration(seconds: 3) &&
              from != target &&
              (value - target).abs() > const Duration(seconds: 2))) {
        return;
      }
    }
    if (_waitingForNativeStart && value > Duration.zero) {
      _nativeStartGrace?.cancel();
      _nativeStartGrace = null;
    }
    final gap = value - target;
    // A second Android seek costs another network round trip. Leave normal
    // keyframe jitter alone, without relaxing the opening or Windows policy.
    final tolerance = _scrubPreroll != null
        ? const Duration(milliseconds: 1800)
        : _publicVod
        ? const Duration(milliseconds: 750)
        : const Duration(seconds: 2);
    if (gap > tolerance) {
      if (_phase == _SeekPhase.segmentedStart) {
        if (from != null && gap > const Duration(minutes: 2)) {
          cancel();
          return;
        }
        _phase = _SeekPhase.correction;
        // Demux earlier and decode *to* the original timestamp. Subtracting
        // from the requested time itself also shifts the presentation clock.
        if (_publicVod && gap <= const Duration(minutes: 2)) {
          _preroll = gap + const Duration(seconds: 7);
          // A negative demux seek can continue from the *end* of the
          // buffered region. Keep both resume and scrub inside the file.
          if (_preroll! >= target) {
            _preroll = _fromHead(target);
          }
        }
        _schedule(Duration.zero);
        return;
      }
      if (_phase == _SeekPhase.correction) {
        if (_attempts == 0 || _seeking) return;
        if (correctingOvershoot) {
          // A discontinuity may be real. Once the decoder is progressing
          // on the far side, release the clock without another seek.
          final first = _secondLanding ??= value;
          if (value < first || value - first > const Duration(seconds: 4)) {
            _secondLanding = value;
          } else if (value - first >= const Duration(milliseconds: 800)) {
            cancel();
          }
          return;
        }
      }
    }
    if (value >= target - const Duration(seconds: 2)) {
      cancel();
      return;
    }
    if (value > Duration.zero && _phase != _SeekPhase.correction) {
      _phase = _SeekPhase.retry;
      nudge();
    }
  }

  void cancel() {
    if ((_resetOpeningPreroll || _preroll != null && _attempts > 0) &&
        _openSerial == _readOpenSerial()) {
      _activePreroll!(Duration.zero);
    }
    _scrubPreroll = null;
    _resetOpeningPreroll = false;
    _scrubFrom = _preroll = _secondLanding = null;
    _publicVod = false;
    _generation++;
    _timer?.cancel();
    _timer = null;
    _seekDeadlineTimer?.cancel();
    _seekDeadlineTimer = null;
    _nativeStartGrace?.cancel();
    _nativeStartGrace = null;
    _seekTimedOut = false;
    _phase = _SeekPhase.retry;
    _target = null;
    _openSerial = null;
    _attempts = 0;
    _seeking = false;
  }

  void _schedule(Duration delay) {
    if (_disposed ||
        _target == null ||
        _seekTimedOut ||
        _seeking ||
        _attempts >= _maxAttempts ||
        _timer != null) {
      return;
    }
    _timer = Timer(delay, () {
      _timer = null;
      if (!_disposed) unawaited(_apply());
    });
  }

  Future<void> _apply() async {
    final generation = _generation;
    final position = _target;
    final serial = _openSerial;
    if (_disposed ||
        position == null ||
        serial == null ||
        serial != _readOpenSerial() ||
        _seeking ||
        _attempts >= _maxAttempts) {
      return;
    }
    _seeking = true;
    _attempts++;
    _seekDeadlineTimer = Timer(_seekTimeout, () {
      _seekDeadlineTimer = null;
      if (_disposed || generation != _generation) return;
      // Native commands can hang without completing or throwing. Stop waiting
      // and release recovery, but do not enqueue more seeks on the same open.
      // The native future is not cancellable; invalidate its late completion.
      if (correctingOvershoot) {
        cancel();
        return;
      }
      _generation++;
      _seekTimedOut = true;
      _seeking = false;
    });
    try {
      if (_preroll case final offset?) _activePreroll!(offset);
      await _seek(position);
    } catch (_) {
      // Some demuxers reject seeking until duration or the first frame exists.
    } finally {
      if (generation == _generation) {
        _seekDeadlineTimer?.cancel();
        _seekDeadlineTimer = null;
        _seeking = false;
      }
    }
    if (!_disposed &&
        generation == _generation &&
        serial == _readOpenSerial() &&
        _target != null) {
      if (_phase == _SeekPhase.correction) {
        _timer = Timer(
          correctingOvershoot ? _seekTimeout : _retryDelay,
          cancel,
        );
      } else {
        _schedule(_retryDelay);
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancel();
  }
}

enum NativeStartupTimeoutPhase { soft, hard }

final class NativePlaybackStartupSnapshot {
  const NativePlaybackStartupSnapshot({
    required this.playing,
    required this.position,
    required this.buffer,
    required this.buffering,
    required this.hasAlternative,
    this.matchesCurrentOpen = true,
    this.hasVerifiedAlternative = false,
    this.hasVideoMetadata = false,
    this.decodedFrame = false,
    this.receivingMedia = false,
  });

  final bool hasVideoMetadata;
  final bool receivingMedia;
  final bool decodedFrame;
  final bool playing;
  final Duration position;
  final Duration buffer;
  final bool buffering;
  final bool matchesCurrentOpen;
  final bool hasAlternative;
  final bool hasVerifiedAlternative;
}

final class NativeStartupTimeoutEvent {
  const NativeStartupTimeoutEvent({
    required this.phase,
    required this.hasAlternative,
    this.slowPackets = false,
    this.silentRecovery = false,
  });

  final NativeStartupTimeoutPhase phase;
  final bool hasAlternative;
  final bool slowPackets;
  final bool silentRecovery;
}

// Count only time when a surface can present a frame. Repeatedly hiding the
// window must neither spend nor renew the remaining startup budget.
final class _StartupTimer {
  _StartupTimer(this.delay, this.fire);

  final Duration delay;
  final void Function() fire;
  final _elapsed = Stopwatch();
  Timer? _timer;

  void suspend() {
    if (_timer?.isActive != true) return;
    _timer!.cancel();
    _timer = null;
    _elapsed.stop();
  }

  void resume() {
    if (_timer != null) return;
    final remaining = delay - _elapsed.elapsed;
    _elapsed.start();
    _timer = Timer(remaining, fire);
  }

  void cancel() => _timer?.cancel();
}

/// Owns native first-frame timeout polling independently from page state.
final class NativeFirstFrameWatchdog {
  static const _prepareAfter = Duration(milliseconds: 1200);
  static const silentOpenGrace = Duration(milliseconds: 3500);
  _StartupTimer? _timer;
  _StartupTimer? _hardDeadline;
  _StartupTimer? _reserve;
  void Function()? _recheckSilent;
  var _suspended = false;
  final _slowStart = NativeSlowPacketWindow();
  var _slowStartEpoch = 0;

  void clearSlowStart() {
    _slowStartEpoch++;
    _slowStart.clear();
  }

  void setSuspended(bool value) {
    if (_disposed || _suspended == value) return;
    clearSlowStart();
    _suspended = value;
    for (final timer in [_timer, _hardDeadline, _reserve]) {
      if (value) {
        timer?.suspend();
      } else {
        timer?.resume();
      }
    }
  }

  _StartupTimer _schedule(Duration delay, void Function() callback) {
    final timer = _StartupTimer(delay, callback);
    if (!_suspended) timer.resume();
    return timer;
  }

  /// A verified spare may finish just after the early check. Reassess
  /// current delivery then, without polling or renewing either deadline.
  void reserveReady() {
    if (!_suspended) _recheckSilent?.call();
  }

  var _generation = 0;
  var _disposed = false;

  bool get isActive => _timer != null || _hardDeadline != null;
  bool get isDisposed => _disposed;

  void start({
    required bool Function() isCurrent,
    required NativePlaybackStartupSnapshot Function() readSnapshot,
    required void Function(NativeStartupTimeoutEvent event) onTimeout,
    void Function()? onNeedsBackup,
    Future<void>? Function()? onSlowIndex,
    bool prepareSilentOpen = false,
    bool watchSlowStart = false,
    bool Function()? canSwitchSlow,
    Duration? recoveryTarget,
    Future<String> Function()? readCache,
    void Function(NativePlaybackStartupSnapshot snapshot)? onFirstFrame,
    int Function()? pendingIndexKiB,
    Duration softTimeout = const Duration(seconds: 7),
    Duration hardTimeout = const Duration(seconds: 25),
    Duration pollInterval = const Duration(seconds: 1),
  }) {
    cancel();
    if (_disposed) return;
    assert(softTimeout > Duration.zero);
    assert(hardTimeout >= softTimeout);
    assert(pollInterval > Duration.zero);
    final generation = _generation;

    var requestedBackup = false;
    var recheckedIndex = false;
    var payloadGraceUntil = Duration.zero;
    var previousKiB = 0;
    var elapsed = softTimeout - pollInterval;
    var observed = Duration.zero;
    var waitedForDecoder = false;
    var waitedForPayload = false;
    Duration? previousBuffer;
    var noProgress = Duration.zero;
    var clockWithoutVideo = Duration.zero;
    var hadClock = false;
    bool starving(NativePlaybackStartupSnapshot snapshot) =>
        snapshot.matchesCurrentOpen &&
        snapshot.playing &&
        snapshot.buffering &&
        snapshot.hasVideoMetadata &&
        !snapshot.decodedFrame &&
        snapshot.position == Duration.zero &&
        snapshot.buffer > Duration.zero &&
        snapshot.buffer < const Duration(seconds: 2) &&
        snapshot.hasAlternative &&
        snapshot.hasVerifiedAlternative &&
        (canSwitchSlow?.call() ?? true);

    // Poll only after the ordinary soft deadline. Do not delay the next
    // watchdog tick, the decoder, or the independently armed hard deadline.
    Future<void> sampleSlowStart(Duration at) async {
      final epoch = ++_slowStartEpoch;
      final state = await NativeSlowPacketWindow.read(readCache!);
      if (_disposed ||
          _suspended ||
          generation != _generation ||
          epoch != _slowStartEpoch ||
          !isCurrent()) {
        return;
      }
      final current = readSnapshot();
      if (!starving(current)) {
        clearSlowStart();
        return;
      }
      if (!_slowStart.observe(
        at: at,
        position: current.position,
        buffer: current.buffer,
        state: state,
      )) {
        return;
      }
      cancel();
      onTimeout(
        const NativeStartupTimeoutEvent(
          phase: NativeStartupTimeoutPhase.soft,
          hasAlternative: true,
          slowPackets: true,
        ),
      );
    }

    void check({required bool hardTimedOut, Duration? waited}) {
      if (_disposed || generation != _generation) return;
      if (!isCurrent()) {
        cancel();
        return;
      }
      final snapshot = readSnapshot();
      if (nativePlaybackHasFirstFrame(
        playing: snapshot.playing,
        position: snapshot.position,
        decodedVideo: snapshot.decodedFrame,
      )) {
        // Early stream events can be rejected before media ownership is
        // known. A sampled first frame must complete the same UI lifecycle.
        cancel();
        onFirstFrame?.call(snapshot);
        return;
      }
      // A suspended response can keep mpv's buffering flag true forever,
      // even with a few seconds of unusable data. Sample after the initial
      // grace period; an advancing buffer or timestamp earns more time.
      if (!snapshot.matchesCurrentOpen ||
          snapshot.position > Duration.zero ||
          snapshot.decodedFrame ||
          previousBuffer == null ||
          snapshot.buffer > previousBuffer!) {
        noProgress = Duration.zero;
      } else {
        noProgress += pollInterval;
      }
      // On a mid-episode HLS open the demuxer can echo the exact target
      // before fetching the keyframe preceding it. Do not mistake a growing
      // buffer below that target for an audio-only stream. This cannot move
      // the hard deadline, nor qualify as a decoded frame.
      final fillingTarget =
          snapshot.matchesCurrentOpen &&
          snapshot.hasVideoMetadata &&
          snapshot.receivingMedia &&
          previousBuffer != null &&
          snapshot.buffer > previousBuffer! &&
          snapshot.buffer < snapshot.position &&
          snapshot.position - snapshot.buffer <= const Duration(seconds: 30);
      // Unknown media identity exposes placeholder zeros. Only compare
      // consecutive samples from the active open.
      previousBuffer = snapshot.matchesCurrentOpen ? snapshot.buffer : null;
      // During a resume libmpv can publish the requested timestamp while the
      // image is still frozen. Audio can also keep moving without a decoder.
      // Neither should extend startup to the hard deadline with a ready spare.
      final hasClock =
          snapshot.matchesCurrentOpen &&
          snapshot.playing &&
          snapshot.position > Duration.zero &&
          !snapshot.decodedFrame;
      clockWithoutVideo = hasClock && hadClock && !fillingTarget
          ? clockWithoutVideo + pollInterval
          : Duration.zero;
      hadClock = hasClock;
      // A long tail index delivers bytes without playable media. Sample it
      // only after the normal soft deadline. A short burst proves nothing.
      final left =
          prepareSilentOpen &&
              snapshot.matchesCurrentOpen &&
              snapshot.buffering &&
              !snapshot.hasVideoMetadata &&
              !snapshot.decodedFrame &&
              snapshot.buffer == Duration.zero &&
              snapshot.position == Duration.zero
          ? pendingIndexKiB?.call() ?? 0
          : 0;
      final window = waited ?? pollInterval;
      elapsed += window;
      final readKiB = previousKiB - left;
      previousKiB = left;
      observed =
          left >= 2048 &&
              readKiB >= 0 &&
              readKiB * 1000 <
                  MediaReadWindow.fileFloorKiB * window.inMilliseconds
          ? observed + window
          : Duration.zero;
      final slowIndex = observed.inSeconds >= 8;
      if (recheckedIndex && !slowIndex && snapshot.receivingMedia) {
        noProgress = Duration.zero;
      }
      final stalled = noProgress >= const Duration(seconds: 3);
      final readyToSwitch =
          (stalled || clockWithoutVideo >= const Duration(seconds: 3)) &&
          snapshot.hasAlternative &&
          snapshot.hasVerifiedAlternative;
      if (!hardTimedOut &&
          !readyToSwitch &&
          !nativePlaybackShouldSwitchAtSoftTimeout(
            position: snapshot.position,
            buffer: snapshot.buffer,
            buffering: snapshot.buffering,
            hasAlternative: snapshot.hasAlternative,
          )) {
        if (watchSlowStart && prepareSilentOpen && readCache != null) {
          if (starving(snapshot)) {
            unawaited(sampleSlowStart(elapsed));
          } else {
            clearSlowStart();
          }
        }
        // With no second route the soft deadline used to be a no-op until
        // the hard timeout. Prepare one alternative, without interrupting a
        // buffering stream or resetting the original startup deadline. Audio
        // progress without an image also merits a backup, even with a buffer.
        if (!requestedBackup &&
            !snapshot.hasVerifiedAlternative &&
            !snapshot.decodedFrame &&
            (stalled ||
                snapshot.position > Duration.zero ||
                snapshot.buffer <= Duration.zero)) {
          requestedBackup = true;
          onNeedsBackup?.call();
          if (_disposed || generation != _generation) return;
        }
        if (slowIndex &&
            !recheckedIndex &&
            requestedBackup &&
            onSlowIndex != null &&
            elapsed + silentOpenGrace + const Duration(seconds: 3) <
                hardTimeout &&
            snapshot.hasAlternative &&
            !snapshot.hasVerifiedAlternative) {
          final probe = onSlowIndex();
          recheckedIndex = probe != null;
          // A failed optional check never owns playback or its deadline.
          probe?.ignore();
          if (_disposed || generation != _generation) return;
        }
        _timer = _schedule(pollInterval, () => check(hardTimedOut: false));
        return;
      }
      // An HLS resume may echo --start while the demuxer is still reading
      // the target segment. A recently delivered payload with a starved
      // cache earns one short grace, never a new hard deadline or a frame.
      if (!hardTimedOut &&
          !waitedForPayload &&
          snapshot.receivingMedia &&
          snapshot.buffer <= snapshot.position + const Duration(seconds: 1)) {
        waitedForPayload = true;
        payloadGraceUntil = elapsed + const Duration(seconds: 3);
      }
      if (!hardTimedOut && elapsed < payloadGraceUntil) {
        // Keep sampling a slow index through grace. Its final second can
        // recover even when the whole three-second average still looks slow.
        final remaining = payloadGraceUntil - elapsed;
        final wait = recheckedIndex && pollInterval < remaining
            ? pollInterval
            : remaining;
        _timer = _schedule(
          wait,
          () => check(hardTimedOut: false, waited: wait),
        );
        return;
      }
      // mpv can leave buffering with known dimensions and duration just
      // before the first timestamp. Do not discard that open at the exact
      // transition. Metadata is not a frame and cannot renew this grace.
      if (!hardTimedOut &&
          !readyToSwitch &&
          snapshot.hasVideoMetadata &&
          !waitedForDecoder) {
        waitedForDecoder = true;
        const wait = Duration(seconds: 3);
        _timer = _schedule(
          wait,
          () => check(hardTimedOut: false, waited: wait),
        );
        return;
      }
      cancel();
      onTimeout(
        NativeStartupTimeoutEvent(
          phase: hardTimedOut
              ? NativeStartupTimeoutPhase.hard
              : NativeStartupTimeoutPhase.soft,
          hasAlternative: snapshot.hasAlternative,
        ),
      );
    }

    if (!prepareSilentOpen &&
        recoveryTarget != null &&
        recoveryTarget > Duration.zero &&
        canSwitchSlow != null) {
      // A failed automatic replacement may echo the pending resume point
      // without having received any media. A single sign of life keeps the
      // ordinary decoder/seek deadlines in charge. Never start another probe.
      final epoch = _slowStartEpoch;
      Duration? echo;
      bool stillEmpty() {
        if (_disposed ||
            generation != _generation ||
            _suspended ||
            epoch != _slowStartEpoch ||
            !isCurrent()) {
          return false;
        }
        final state = readSnapshot();
        echo ??= state.position;
        return state.matchesCurrentOpen &&
            state.playing &&
            state.buffering &&
            !state.receivingMedia &&
            !state.hasVideoMetadata &&
            !state.decodedFrame &&
            state.buffer == Duration.zero &&
            state.position == echo &&
            (state.position == Duration.zero ||
                state.position == recoveryTarget) &&
            state.hasVerifiedAlternative &&
            canSwitchSlow();
      }

      _reserve = _schedule(_prepareAfter, () {
        if (!stillEmpty()) return;
        _reserve = _schedule(silentOpenGrace - _prepareAfter, () {
          if (!stillEmpty()) return;
          cancel();
          onTimeout(
            const NativeStartupTimeoutEvent(
              phase: NativeStartupTimeoutPhase.soft,
              hasAlternative: true,
              silentRecovery: true,
            ),
          );
        });
      });
    }
    if (prepareSilentOpen) {
      // Only an owned public open with no evidence of delivery may leave
      // early. A resume, a single byte in flight, or a changing session
      // retains the normal watchdog. Never restart its hard deadline.
      NativePlaybackStartupSnapshot? silent() {
        if (_disposed || generation != _generation || !isCurrent()) return null;
        final state = readSnapshot();
        if (!state.matchesCurrentOpen ||
            state.receivingMedia ||
            state.hasVideoMetadata ||
            state.decodedFrame ||
            state.position > Duration.zero ||
            state.buffer > Duration.zero) {
          return null;
        }
        return state;
      }

      _reserve = _schedule(_prepareAfter, () {
        final start = silent();
        if (start == null) return;
        var canSwitch = false;
        void reconsider() {
          final current = silent();
          if (current == null) {
            _recheckSilent = null;
            return;
          }
          if (!current.hasAlternative) return;
          if (!current.hasVerifiedAlternative) {
            // Discovery can replace or add a route while an earlier
            // device check is pending. The owner deduplicates requests.
            requestedBackup = true;
            onNeedsBackup?.call();
            return;
          }
          if (!canSwitch) return;
          cancel();
          onTimeout(
            const NativeStartupTimeoutEvent(
              phase: NativeStartupTimeoutPhase.soft,
              hasAlternative: true,
            ),
          );
        }

        _recheckSilent = reconsider;
        _reserve = _schedule(silentOpenGrace - _prepareAfter, () {
          canSwitch = true;
          reconsider();
        });
        if (!start.hasVerifiedAlternative) {
          requestedBackup = true;
          onNeedsBackup?.call();
        }
      });
    }

    // A busy UI isolate can delay polls. A deadline scheduled once at startup
    // must remain due even when relative poll callbacks are running late.
    _hardDeadline = _schedule(hardTimeout, () => check(hardTimedOut: true));
    _timer = _schedule(softTimeout, () => check(hardTimedOut: false));
  }

  bool handleProgress({
    required Duration previousPosition,
    required Duration currentPosition,
    bool decodedFrame = false,
  }) {
    if (!decodedFrame ||
        _disposed ||
        !isActive ||
        !nativePlaybackReachedFirstFrame(
          previousPosition: previousPosition,
          currentPosition: currentPosition,
          decodedVideo: decodedFrame,
        )) {
      return false;
    }
    cancel();
    return true;
  }

  void cancel() {
    _generation++;
    clearSlowStart();
    _timer?.cancel();
    _timer = null;
    _hardDeadline?.cancel();
    _hardDeadline = null;
    _reserve?.cancel();
    _reserve = null;
    _recheckSilent = null;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancel();
  }
}

/// A native decoded-image probe is video evidence; timestamps and dimensions
/// alone can describe audio-only progress or an undecodable video track.
/// Pixels stay in the native worker; only a boolean returns to the UI isolate.
final class NativeDecodedFrameMonitor {
  Timer? _timer;
  Timer? _readDeadline;
  Future<void> Function()? _firstSample;
  int _generation = 0;
  bool _disposed = false;
  bool _reading = false;

  /// Wake the first eligible sample only. A burst of position events cannot
  /// multiply screenshot work or prove an image without the native read.
  void onProgress() => unawaited(_firstSample?.call());

  void start({
    required bool Function() isCurrent,
    required bool Function() canRead,
    required Future<bool> Function() readFrame,
    required void Function() onFrame,
    void Function(String reason)? onProbe,
    Duration interval = const Duration(milliseconds: 400),
    bool Function()? usesTextureCounter,
    Duration readTimeout = const Duration(seconds: 2),
  }) {
    cancel();
    if (_disposed) return;
    final generation = _generation;
    Future<void> sample() async {
      if (_disposed || generation != _generation || !isCurrent()) {
        if (generation == _generation) cancel();
        return;
      }
      if (_reading || !canRead()) return;
      _firstSample = null;
      _reading = true;
      // A slow screenshot still owns the native command lock. Keep this read
      // single-flight until it actually settles. Discard its late image, then
      // sample afresh if the independent startup deadline has not fired.
      var timedOut = false;
      final timeout = _readDeadline = Timer(readTimeout, () {
        timedOut = true;
        if (!_disposed && generation == _generation && isCurrent()) {
          onProbe?.call('probe_timeout');
        }
      });
      try {
        final decoded = await readFrame();
        if (!timedOut &&
            !_disposed &&
            generation == _generation &&
            isCurrent()) {
          // A native read can outlive its clock or media identity within
          // the same open. Leave the monitor armed for a fresh image.
          if (decoded && !canRead()) return;
          onProbe?.call(decoded ? 'frame_available' : 'no_image');
          if (decoded && generation == _generation && isCurrent()) {
            cancel();
            onFrame();
          }
        }
      } catch (_) {
        if (!timedOut &&
            !_disposed &&
            generation == _generation &&
            isCurrent()) {
          onProbe?.call('probe_failed');
        }
      } finally {
        timeout.cancel();
        // A stale completion must not unlock a newer in-flight probe.
        if (generation == _generation) _reading = false;
      }
    }

    void schedule() {
      // A plugin takeover may switch from a cheap counter to a readback
      // during this same open. Never poll screenshots at texture speed.
      final delay = usesTextureCounter?.call() == true
          ? const Duration(milliseconds: 80)
          : interval;
      _timer = Timer(delay, () {
        schedule();
        unawaited(sample());
      });
    }

    _firstSample = sample;
    schedule();
  }

  void cancel() {
    _generation++;
    _reading = false;
    _firstSample = null;
    _readDeadline?.cancel();
    _readDeadline = null;
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    _disposed = true;
    cancel();
  }
}

Duration _fromHead(Duration target) {
  const margin = Duration(milliseconds: 100);
  return target > margin ? target - margin : Duration.zero;
}

/// Immutable input to one native open. A media URL never travels without its
/// request headers and trust requirements.
final class NativePlaybackRequest {
  NativePlaybackRequest({
    required this.url,
    required Map<String, String> headers,
    required this.format,
    required this.publicHttpOnly,
    this.serverVerified = false,
    this.adaptiveVod = false,
    this.verifiedLiveAction = false,
    this.isLive = false,
    this.verifiedVod,
    this.openingOwner,
    this.privateLibraryOrigin,
    this.resumePosition = Duration.zero,
  }) : headers = Map.unmodifiable(headers);
  final String url;
  final Map<String, String> headers;
  final String format;
  final bool publicHttpOnly;
  final bool serverVerified;
  final bool adaptiveVod;
  final bool verifiedLiveAction;

  /// The bounded reader is opt-in for managed public VOD. Leave signed
  /// URLs, private requests, live windows and page-specific headers alone.
  bool get useLiveActionHlsReader {
    if (!verifiedLiveAction ||
        isLive ||
        privateLibraryOrigin != null ||
        format.trim().toLowerCase() != 'hls') {
      return false;
    }
    final uri = Uri.tryParse(url);
    return uri != null && VerifiedVodManifests.isPlainPlaylist(uri, headers);
  }

  final bool isLive;
  final VerifiedVodManifests? verifiedVod;
  final Object? openingOwner;
  final Uri? privateLibraryOrigin;
  final Duration resumePosition;

  static const _stream =
      'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2,http_persistent=1';
  static const directStreamOptions =
      '$_stream,http_multiple=1,rw_timeout=8000000';

  // On a short HLS resume FFmpeg can skip the entire second segment.
  // Start demuxing in the first GOP while preserving the presentation time.
  // Limit the decode cost to the opening ten seconds of verified worker VOD.
  Duration? get _workerPreroll =>
      !isLive &&
          privateLibraryOrigin == null &&
          (publicHttpOnly || serverVerified) &&
          format.trim().toLowerCase() == 'hls' &&
          resumePosition >= const Duration(seconds: 1) &&
          resumePosition <= const Duration(seconds: 10)
      ? _fromHead(resumePosition)
      : null;

  bool get _directHlsStart =>
      publicHttpOnly &&
      privateLibraryOrigin == null &&
      adaptiveVod &&
      !isLive &&
      format.trim().toLowerCase() == 'hls' &&
      resumePosition == Duration.zero;

  String streamOptions({required bool publicWorker, bool preparedHls = false}) {
    if (privateLibraryOrigin != null) return directStreamOptions;
    final hls = format.trim().toLowerCase() == 'hls';
    if (!publicWorker) {
      // For a verified long opening segment, waiting for a second HTTP
      // connection delays the first frame. Keep pipelining short segments.
      return preparedHls && _directHlsStart
          ? '$_stream,http_multiple=0,rw_timeout=8000000'
          : directStreamOptions;
    }
    // Windows already pipelines selected VOD segments. Letting FFmpeg open
    // the next segment of every variant duplicates unselected traffic.
    // A verified long TS can fill the initial reserve alone. Another
    // FFmpeg socket can park an entire segment before the demuxer sees
    // it, causing an otherwise buffered seek to fetch the segment again.
    // Short segments still benefit from FFmpeg opening the next request.
    final ordered =
        preparedHls &&
        (verifiedVod?.identity.openingSeconds ?? 0) >
            publicWorkerResumeBuffer.inSeconds;
    final single = (adaptiveVod || ordered || _workerPreroll != null) && hls;
    return '$_stream,http_multiple=${single ? 0 : 1},rw_timeout=24000000';
  }
}

/// Optional wire-preparation seam for tests with a recording native engine.
typedef NativeMediaPreparer =
    Future<Media> Function(
      String resource, {
      required Map<String, String> headers,
      String format,
      bool publicHttpOnly,
      void Function(MediaTransportFailure)? onFailure,
    });

/// Owns the native media-kit objects and every subscription/timer tied to
/// their lifetime. UI code may subscribe through [track], but it never disposes
/// individual native resources itself.
final class NativeVideoController {
  NativeVideoController({int Function()? readOpenSerial})
    : player = Player(
        // Keep healthy rapid reopens within the native release grace period,
        // but bound handles that never return an acknowledgement.
        configuration: const PlayerConfiguration(
          bufferSize: 64 * 1024 * 1024,
          nativeHandleLimit: 16,
        ),
      ) {
    _configuration = _configureNativePlayer(player);
    final compatibility = NativeVideoCompatibility.instance;
    surfaceController =
        compatibility.usesDirectSurface || compatibility.usesGpuSurface
        ? NativeAndroidSurfaceController(
            player: player,
            gpu: compatibility.usesGpuSurface,
          )
        : VideoController(player, configuration: compatibility.configuration);
    _observeSurface(readOpenSerial);
    resumeSeek = NativeResumeSeekController(
      readOpenSerial: readOpenSerial ?? () => 0,
      seek: _seekIfCurrent,
      setPreroll:
          !kIsWeb &&
              defaultTargetPlatform == TargetPlatform.windows &&
              player.platform is NativePlayer
          ? _setHlsPreroll
          : null,
    );
    if (resumeSeek.setPreroll != null) {
      (player.platform as dynamic).onLoadHooks.add(_applyOpeningPreroll);
    }
  }

  ({int serial, String uri, Duration offset})? _openingPreroll;
  int? _androidScrubSerial;

  void _setHlsPreroll(Duration offset) {
    if (offset > Duration.zero) {
      _onHlsCorrection?.call();
      _onHlsCorrection = null;
    }
    unawaited(
      _setLocalOption(
        'hr-seek-demuxer-offset',
        (offset.inMilliseconds / 1000).toStringAsFixed(3),
      ),
    );
  }

  // File-local options must be set inside mpv's on_load, before --start.
  // A cancelled load must not borrow the next episode's offset.
  Future<void> _applyOpeningPreroll() async {
    final pending = _openingPreroll;
    if (pending == null || _disposed || pending.serial != _activeSerial) return;
    final native = player.platform as dynamic;
    final path = await native.getProperty('path', waitForInitialization: false);
    if (_disposed ||
        pending.serial != _activeSerial ||
        pending != _openingPreroll ||
        path != pending.uri) {
      return;
    }
    _openingPreroll = null;
    await _setLocalOption(
      'hr-seek-demuxer-offset',
      (pending.offset.inMilliseconds / 1000).toStringAsFixed(3),
    );
  }

  Future<void>? _configuration;
  int _cacheTarget = networkCacheSeconds(1);

  static bool get _usesNetworkCacheWindow =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.windows);

  Future<void> setPlaybackRate(double rate, {required bool temporary}) async {
    final change = player.setRate(rate);
    // A momentary long press should not fetch another minute of video.
    if (temporary ||
        !_usesNetworkCacheWindow ||
        player.platform is! NativePlayer) {
      return change;
    }
    final next = networkCacheSeconds(rate);
    if (next == _cacheTarget) return change;
    _cacheTarget = next;
    await change;
    await _configuration;
    if (_disposed || _cacheTarget != next) return;
    try {
      await (player.platform as dynamic).setProperty(
        'cache-secs',
        next.toString(),
      );
    } catch (_) {
      // Older native builds may not support changing the window at runtime.
    }
  }

  static Future<void> _configureNativePlayer(Player player) async {
    if (player.platform is! NativePlayer) return;
    final native = player.platform as dynamic;
    final properties = <String, String>{
      'cache': 'yes',
      'demuxer-max-bytes': '67108864',
      'demuxer-max-back-bytes': '16777216',
      // Otherwise libmpv lends unused read-ahead memory to played packets,
      // so the 16 MiB rewind limit can effectively become 80 MiB.
      if (_usesNetworkCacheWindow) 'demuxer-donate-buffer': 'no',
      'demuxer-readahead-secs': networkCacheSeconds(1).toString(),
      // The network cache can otherwise extend a 60 s read-ahead to several
      // minutes on a low-bitrate stream. Keep the independent byte caps.
      if (_usesNetworkCacheWindow)
        'cache-secs': networkCacheSeconds(1).toString(),
      'demuxer-lavf-probesize': '524288',
      'demuxer-lavf-analyzeduration': '1.5',
      'hls-bitrate': 'max',
      'stream-lavf-o': NativePlaybackRequest.directStreamOptions,
    };
    for (final entry in properties.entries) {
      try {
        await native.setProperty(entry.key, entry.value);
      } catch (_) {
        // Ignore unsupported mpv properties on older builds.
      }
    }
  }

  final _originalCacheOptions = <String, String>{};

  // media_kit defaults to a five-second network timeout. On loopback that
  // closes the decoder's socket while the worker is still recovering a slow
  // public segment. Leave the page's startup and stall deadlines in charge.
  // Restore the direct-network defaults on the next non-worker open.
  Future<void> _configureTransport(
    bool Function() isCurrent,
    NativePlaybackRequest request,
  ) async {
    if (!_usesNetworkCacheWindow || player.platform is! NativePlayer) {
      return;
    }
    await _configuration;
    if (_disposed || !isCurrent()) return;
    final native = player.platform as dynamic;
    final worker = _mediaTransport.usesPublicWorker;
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    try {
      if (windows) {
        await native.setProperty('network-timeout', worker ? '24' : '5');
        if (_disposed || !isCurrent()) return;
      }
      await native.setProperty(
        'stream-lavf-o',
        request.streamOptions(
          publicWorker: worker,
          preparedHls: _mediaTransport.preparedHls,
        ),
      );
    } catch (_) {
      // Older native builds may not expose runtime timeout options.
    }
    if (!windows) return;
    // A cold HLS or MP4 transfer can stall immediately after its first
    // frame. Let mpv fill a small reserve before starting either stream.
    // Restore the player's own defaults for local files and other protocols.
    for (final option in {
      'cache-pause-wait': publicWorkerResumeBuffer.inSeconds.toString(),
      'cache-pause-initial': 'yes',
    }.entries) {
      if (_disposed || !isCurrent()) return;
      final key = option.key;
      try {
        if (worker) {
          _originalCacheOptions[key] ??=
              await native.getProperty(key) as String;
          if (_disposed || !isCurrent() || !_mediaTransport.usesPublicWorker) {
            return;
          }
          await native.setProperty(key, option.value);
        } else if (_originalCacheOptions[key] case final String original) {
          await native.setProperty(key, original);
        }
      } catch (_) {
        // The option is optional and may not exist in older mpv builds.
      }
    }
  }

  /// Keeps real subscription/watchdog ownership while replacing only the engine
  /// and video surface in page tests. Disposal owns [player], as in production.
  @visibleForTesting
  NativeVideoController.forTesting({
    required this.player,
    required this.surfaceController,
    required int Function() readOpenSerial,
    Future<bool> Function()? readDecodedFrame,
    NativeMediaPreparer? prepareMedia,
    VideoController Function(VideoControllerConfiguration)? createFallback,
  }) : _readDecodedFrame = readDecodedFrame,
       _createFallback = createFallback,
       _prepareMediaForTesting = prepareMedia {
    assert(identical(surfaceController.player, player));
    _observeSurface(readOpenSerial);
    resumeSeek = NativeResumeSeekController(
      readOpenSerial: readOpenSerial,
      seek: _seekIfCurrent,
    );
  }

  final Player player;
  Future<void> stopForSwitch() => _mediaTransport.stopForSwitch(player.stop);
  void Function(MediaTransportFailure)? onTransportFailure;
  final NativeMediaEventGuard events = NativeMediaEventGuard();
  bool _softwareDecodeTried = false;
  Future<bool> Function()? _readDecodedFrame;
  final NativeDecodedFrameMonitor _decodedFrames = NativeDecodedFrameMonitor();
  bool _decodedFrame = false;
  bool get hasDecodedFrame => _decodedFrame && !awaitingRestoredFrame;

  // Replacing an Android surface does not open another episode. Invalidate
  // only its picture, so Play can resume the same decoder and timeline.
  int? _missingSurfaceSerial;
  Timer? _surfaceFrameDeadline;
  bool get awaitingRestoredFrame =>
      !_disposed && _missingSurfaceSerial == _activeSerial;

  void _forgetSurfaceFrame(int serial) {
    if (!_decodedFrame || serial < 0 || serial != _activeSerial) return;
    _missingSurfaceSerial = serial;
    _cancelSurfaceProbe();
  }

  void _cancelSurfaceProbe() {
    if (_surfaceFrameDeadline == null) return;
    _surfaceFrameDeadline?.cancel();
    _surfaceFrameDeadline = null;
    _decodedFrames.cancel();
  }

  // Only while playing, on actual clock movement or an observed EOF.
  void checkRestoredFrame(ValueChanged<int> onConfirmed) {
    if (!awaitingRestoredFrame || _surfaceFrameDeadline != null) return;
    final serial = _activeSerial;
    final output = surfaceController;
    if (output is NativeAndroidSurfaceController && output.suspended) return;
    bool current() => awaitingRestoredFrame && serial == _activeSerial;
    _decodedFrames.start(
      isCurrent: current,
      canRead: () =>
          output is! NativeAndroidSurfaceController || !output.suspended,
      readFrame: _probeFrame,
      onFrame: () {
        _cancelSurfaceProbe();
        _missingSurfaceSerial = null;
        onSurfaceChanged?.call();
        onConfirmed(serial);
      },
    );
    _surfaceFrameDeadline = Timer(const Duration(seconds: 6), () {
      _cancelSurfaceProbe();
      if (!current()) return;
      final state = player.state;
      if (state.completed || (state.playing && !state.buffering)) {
        onSurfaceUnavailable?.call(serial);
      }
    });
    _decodedFrames.onProgress();
  }

  bool get receivingMedia => _mediaTransport.receivingMedia;

  bool get usesDirectAndroidOutput =>
      surfaceController is NativeAndroidSurfaceController &&
      (surfaceController as NativeAndroidSurfaceController).directOutput;

  Future<void> seekTo(
    Duration position, {
    required bool segmented,
    bool userScrub = false,
  }) {
    _openingPreroll = null;
    resumeSeek.cancel();
    return _seekIfCurrent(position, segmented: segmented, userScrub: userScrub);
  }

  // This low-priority replay may lose to a user seek, but it must never
  // advance the seek generation and invalidate a command already waiting.
  Future<void> replayTail(
    Duration position, {
    required bool Function() stillCurrent,
  }) => _seekIfCurrent(position, stillCurrent: stillCurrent);

  // A newer seek, line change or exit can retire the request while
  // media-kit holds its command lock. Arm HLS only for the command sent.
  Future<void> _seekIfCurrent(
    Duration position, {
    bool segmented = false,
    bool userScrub = false,
    bool Function()? stillCurrent,
  }) {
    final generation = resumeSeek._generation;
    final serial = resumeSeek._readOpenSerial();
    bool beginSeek() {
      if (_disposed ||
          resumeSeek.isDisposed ||
          generation != resumeSeek._generation ||
          serial != resumeSeek._readOpenSerial() ||
          (stillCurrent != null && !stillCurrent())) {
        return false;
      }
      final androidScrub = userScrub && _androidScrubSerial == serial;
      if (segmented &&
          _activeSerial == serial &&
          _decodedFrame &&
          _mediaTransport.usesPublicWorker &&
          (androidScrub || resumeSeek.setPreroll != null) &&
          position >= const Duration(seconds: 10) &&
          player.state.duration > position + const Duration(seconds: 3)) {
        resumeSeek.arm(
          openSerial: serial,
          position: position,
          startRequested: true,
          segmented: true,
          scrubFrom: player.state.position,
          scrubPreroll: androidScrub ? _setHlsPreroll : null,
        );
      }
      return true;
    }

    return seekNativeIfCurrent(player, position, beginSeek: beginSeek);
  }

  void prepareNextIndex(String url, Map<String, String> headers) =>
      _mediaTransport.prepareNextIndex(url, headers);
  void cancelNextIndex() => _mediaTransport.cancelNextIndex();
  void prepareNextOpening(
    Object owner,
    String url,
    Map<String, String> headers, {
    required bool publicHttpOnly,
    VerifiedVodManifests? verifiedVod,
  }) => _mediaTransport.prepareNextOpening(
    owner,
    url,
    headers,
    publicHttpOnly: publicHttpOnly,
    verifiedVod: verifiedVod,
  );
  void cancelNextOpening() => _mediaTransport.cancelNextOpening();
  final NativeMediaTransport _mediaTransport = NativeMediaTransport();
  Future<void>? _transportRelease;

  // Quarantine blocks further player commands, but the loopback capability
  // can be revoked immediately. Page disposal will join the same cleanup.
  void retireTransport() {
    (_transportRelease ??= _mediaTransport.dispose()).ignore();
  }

  void Function()? _onHlsCorrection;
  NativeMediaPreparer? _prepareMediaForTesting;
  int get _activeSerial => events._openSerial ?? -1;
  String _probeReason = 'not_sampled';
  int _probeCount = 0;
  String? _lastProbeSignature;

  /// Only fixed reason codes, codec allowlist and dimensions. No URI, headers,
  /// track title, raw exception or pixel data enters this local diagnostic.
  Map<String, Object?> get frameDiagnostics {
    final state = player.state;
    final codec = state.track.video.codec?.toLowerCase();
    const codecs = {'h264', 'hevc', 'vp8', 'vp9', 'av1', 'mpeg4', 'mpeg2video'};
    final surface = surfaceController;
    final image = surface is NativeAndroidSurfaceController
        ? surface.lastFrame
        : null;
    return {
      'video_output': switch (surface) {
        NativeAndroidSurfaceController(directOutput: true) =>
          'mediacodec_embed',
        NativeAndroidSurfaceController(softwareOutput: true) => 'gpu_software',
        _ => 'gpu',
      },
      'video_codec': codec == null
          ? 'unknown'
          : (codecs.contains(codec) ? codec : 'other'),
      'video_width': state.videoParams.w ?? 0,
      'video_height': state.videoParams.h ?? 0,
      'surface_width': image?.width ?? 0,
      'surface_height': image?.height ?? 0,
      'surface_frames': image?.frames ?? 0,
      'frame_probe': _probeReason,
      'frame_probe_count': _probeCount,
      'decoded_video': _decodedFrame,
      'segments_served': _mediaTransport.segmentsServed,
      'media_kib': _mediaTransport.deliveredKiB,
      'first_segment_range': _mediaTransport.firstSegmentRanged,
      'reused_manifests': _mediaTransport.reusedManifests,
      'reused_mp4_index': _mediaTransport.reusedMp4Index,
      'opening_bytes': _mediaTransport.openingBytes,
      'manifest_reconnects': _mediaTransport.manifestReconnects,
      'repeated_root_served': _mediaTransport.repeatedRootServed,
      'segment_retries': _mediaTransport.segmentRetries,
      'segment_recoveries': _mediaTransport.segmentRecoveries,
      'resumed_ranges': _mediaTransport.resumedRanges,
      'verified_breaks': _mediaTransport.verifiedBreaks,
      'segments_prepared': _mediaTransport.segmentsPrepared,
      'delayed_audio_start': _startupSync?.activated ?? false,
      'temporary_video_clock': _startupSync?.usingVideoClock ?? false,
    };
  }

  void _recordFrameProbe(String reason) {
    _probeReason = reason;
    _probeCount++;
    final fields = frameDiagnostics;
    final signature =
        '${fields['video_codec']}:${fields['video_width']}:'
        '${fields['video_height']}:$reason';
    if (signature == _lastProbeSignature) return;
    _lastProbeSignature = signature;
    debugPrint('native_frame_probe ${jsonEncode(fields)}');
  }

  Future<bool> _probeFrame() async {
    final serial = _activeSerial;
    final surface = surfaceController;
    if (surface is NativeAndroidSurfaceController) {
      final found = await surface.readFrame(serial: serial);
      if (_disposed || serial != _activeSerial) return false;
      _recordFrameProbe(surface.probeReason);
      return found;
    }
    final native = player.platform;
    if (native is! NativePlayer) return false;
    // Validate a real decoded screenshot node in its worker, returning only a
    // boolean. No JPEG encoding or full-frame pixel copy into the UI isolate.
    final found = await native.hasDecodedVideoFrame();
    if (_disposed || serial != _activeSerial) return false;
    _recordFrameProbe(found ? 'decoded_image' : 'no_image');
    return found;
  }

  Future<Media> prepareMedia(
    String resource, {
    required Map<String, String> headers,
    String format = '',
    bool publicHttpOnly = false,
    bool serverVerified = false,
    Uri? privateLibraryOrigin,
    VerifiedVodManifests? verifiedVod,
    void Function(VerifiedHlsOrder)? onVariantOrder,
    Object? openingOwner,
    bool fromStart = false,
    bool reuseOpeningConnection = false,
    bool liveActionHls = false,
    Duration resumePosition = Duration.zero,
    void Function(MediaTransportFailure)? onFailure,
  }) {
    final prepareForTesting = _prepareMediaForTesting;
    if (prepareForTesting != null && privateLibraryOrigin == null) {
      return prepareForTesting(
        resource,
        headers: headers,
        format: format,
        publicHttpOnly: publicHttpOnly,
        onFailure: onFailure,
      );
    }
    return _mediaTransport.prepare(
      resource,
      readAheadPublicHls:
          !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.android && liveActionHls),
      serverVerified: serverVerified,
      recoverPublicMp4:
          !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
      headers: headers,
      format: format,
      publicHttpOnly: publicHttpOnly,
      privateLibraryOrigin: privateLibraryOrigin,
      verifiedVod: verifiedVod,
      onVariantOrder: onVariantOrder,
      openingOwner: openingOwner,
      fromStart: fromStart,
      reuseOpeningConnection: reuseOpeningConnection,
      resumePosition: resumePosition,
      onFailure: onFailure,
    );
  }

  /// The page requests an open; transport, ownership, play permission and
  /// resume seek form one operation here rather than independent UI futures.
  Future<bool> openRequest(
    NativePlaybackRequest request, {
    required int serial,
    bool softwareRetry = false,
    required bool Function() isCurrent,
    required bool Function() canPlay,
    required void Function() onDispatched,
  }) async {
    if (_disposed || !isCurrent()) return false;
    finishStartupSync();
    _androidScrubSerial = null;
    _onHlsCorrection = null;
    _startupSync = null;
    final resource = nativeMediaPlaybackResource(
      request.url,
      windows: !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
    );
    final media = await prepareMedia(
      resource,
      headers: request.headers,
      format: request.format,
      publicHttpOnly: request.publicHttpOnly,
      serverVerified: request.serverVerified,
      privateLibraryOrigin: request.privateLibraryOrigin,
      verifiedVod: request.verifiedVod,
      onVariantOrder: (order) => order.apply(
        current: !_disposed && _activeSerial == serial && isCurrent(),
        update: (first) =>
            unawaited(_setLocalOption('hls-bitrate', first ? 'no' : 'max')),
      ),
      openingOwner: request.openingOwner,
      fromStart: request.resumePosition == Duration.zero,
      reuseOpeningConnection: request._directHlsStart,
      liveActionHls: request.useLiveActionHlsReader,
      resumePosition: request.resumePosition,
      onFailure: (failure) {
        if (!_disposed && isCurrent()) onTransportFailure?.call(failure);
      },
    );
    if (_disposed || !isCurrent()) return false;
    await _configureTransport(isCurrent, request);
    final restoring = _surfaceResult;
    if (restoring != null && !await restoring) {
      if (!_disposed && isCurrent()) onSurfaceUnavailable?.call(serial);
      return false;
    }
    if (_disposed || !isCurrent()) return false;
    events.beginOpen(openSerial: serial, mediaUri: media.uri);
    if (!request.isLive &&
        request.privateLibraryOrigin == null &&
        (request.publicHttpOnly || request.serverVerified)) {
      _onHlsCorrection = _mediaTransport.hlsCorrection;
    }
    _probeCount = 0;
    _probeReason = 'awaiting_image';
    _lastProbeSignature = null;
    final surface = surfaceController;
    if (surface is NativeAndroidSurfaceController) {
      // A previous media may still be draining. Stop it before allocating the
      // new texture, so its last image cannot confirm the replacement open.
      await player.stop();
      if (_disposed || !isCurrent()) return false;
      try {
        await surface.beginOpen(serial, softwareRetry: softwareRetry);
      } catch (_) {
        if (_disposed || !isCurrent()) return false;
        if (!surface.gpu) {
          if (onSurfaceUnavailable == null) rethrow;
          onSurfaceUnavailable!(serial);
          return false;
        }
        // The selected media has not been dispatched. Retry just the output,
        // keeping this request, position and user play intent intact.
        if (!await _restorePluginSurface(surface, serial)) return false;
      }
      if (_disposed || !isCurrent()) return false;
    }
    onDispatched();
    // Start network media at the requested offset in the demuxer. Blind
    // seeks during connect can restart downloads, freeze a freshly opened
    // HLS stream and show a frame from the beginning of the episode.
    final useNativeStart =
        request.resumePosition > Duration.zero &&
        (media.uri.startsWith('https://') || media.uri.startsWith('http://'));
    final preroll =
        useNativeStart &&
            _mediaTransport.usesPublicWorker &&
            resumeSeek.setPreroll != null
        ? request._workerPreroll
        : null;
    _openingPreroll = preroll == null
        ? null
        : (serial: serial, uri: media.uri, offset: preroll);
    await player.open(
      useNativeStart ? media.copyWith(start: request.resumePosition) : media,
      play: false,
    );
    if (_disposed || !isCurrent() || !canPlay()) return false;
    await setNativePlayingIfCurrent(
      player,
      playing: true,
      isCurrent: () => !_disposed && isCurrent() && canPlay(),
    );
    if (_disposed || !isCurrent() || !canPlay()) return false;
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows &&
        request.resumePosition == Duration.zero &&
        request.privateLibraryOrigin == null &&
        player.platform is NativePlayer &&
        NativeStartupAudioSync.mayHaveDelayedAudio(request.url)) {
      _startupSync = NativeStartupAudioSync()..begin();
    }
    events.finishOpen(openSerial: serial);
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        request.useLiveActionHlsReader &&
        _mediaTransport.usesPublicWorker &&
        player.platform is NativePlayer) {
      _androidScrubSerial = serial;
    }
    if (request.resumePosition > Duration.zero) {
      final path = Uri.tryParse(request.url)?.path.toLowerCase() ?? '';
      resumeSeek.arm(
        openSerial: serial,
        position: request.resumePosition,
        startRequested: useNativeStart,
        openingPreroll: preroll != null,
        publicVod:
            !request.isLive &&
            request.privateLibraryOrigin == null &&
            _mediaTransport.usesPublicWorker,
        segmented:
            const {'hls', 'm3u8'}.contains(request.format.toLowerCase()) ||
            path.endsWith('.m3u8') ||
            path.contains('/api/v3/playlist/'),
      );
      if (useNativeStart) {
        if (NativeMediaEventGuard.currentUri(player.state) == media.uri) {
          resumeSeek.handleProgress(player.state.position);
        }
      }
    }
    return true;
  }

  /// Only decoded-video failure warrants changing the decoder. A missing URL,
  /// DNS failure or inaccessible CDN is not fixed by software decoding.
  Future<bool> trySoftwareDecoding({required int serial}) async {
    final uri = NativeMediaEventGuard.currentUri(player.state);
    if (!events.isCurrent(currentOpenSerial: serial, playerMediaUri: uri)) {
      return false;
    }
    if (_disposed ||
        _softwareDecodeTried ||
        _decodedFrame ||
        player.state.position <= Duration.zero ||
        player.platform is! NativePlayer) {
      return false;
    }
    final surface = surfaceController;
    if (surface is NativeAndroidSurfaceController && !surface.gpu) {
      // The retry installs its output once when that request actually opens.
      // A newer episode or a user-selected route keeps its default decoder.
      return !surface.softwareOutput;
    }
    _softwareDecodeTried = true;
    try {
      if (surface is NativeAndroidSurfaceController) {
        // A texture that never presents an image may be the failing part.
        // Keep the ordinary plugin as the fallback for this player's lifetime.
        return _restorePluginSurface(surface, serial, software: true);
      } else {
        final native = player.platform as dynamic;
        await native.setProperty('hwdec', 'no');
      }
      return !_disposed;
    } catch (_) {
      return false;
    }
  }

  late VideoController surfaceController;
  VoidCallback? onSurfaceChanged;
  ValueChanged<int>? onSurfaceUnavailable;
  VideoController Function(VideoControllerConfiguration)? _createFallback;
  Future<bool>? _surfaceResult;
  VoidCallback? _detachOutputListener;

  void _observeSurface(int Function()? readOpenSerial) {
    final output = surfaceController;
    if (output is! NativeAndroidSurfaceController) {
      void failOutput() {
        if (_disposed ||
            !identical(surfaceController, output) ||
            _surfaceResult != null) {
          return;
        }
        _surfaceResult = Future.value(false);
        // The output belongs to the player, including gaps between media
        // generations (e.g. probing the new line with old audio still live).
        if (onSurfaceUnavailable == null) return;
        final serial = readOpenSerial?.call() ?? events._openSerial;
        if (serial != null) onSurfaceUnavailable?.call(serial);
      }

      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
        // The Windows renderer reserves id 0 for terminal output loss. A
        // null id during startup or a provisional 0x0 size is still pending.
        final id = output.id;
        void checkTexture() {
          if (id.value == 0) failOutput();
        }

        id.addListener(checkTexture);
        _detachOutputListener = () => id.removeListener(checkTexture);
        checkTexture();
      }

      // The plugin completes this future after the first Flutter frame, even
      // if the player has already failed or the page has been closed. Observe
      // it immediately. A failed output cannot be repaired by changing URL.
      unawaited(
        output.platform.future.then<void>(
          (_) {},
          onError: (Object _) => failOutput(),
        ),
      );
      return;
    }
    _firstFrameWatchdog.setSuspended(output.suspended);
    output.onSuspensionChanged = (suspended) {
      if (_disposed || !identical(surfaceController, output)) return;
      _firstFrameWatchdog.setSuspended(suspended);
      if (suspended) _forgetSurfaceFrame(_activeSerial);
    };
    output.onOutputFailure = (serial) {
      if (_disposed ||
          !identical(surfaceController, output) ||
          serial != _activeSerial) {
        return;
      }
      if (output.gpu) {
        _forgetSurfaceFrame(serial);
        unawaited(_restorePluginSurface(output, serial));
      } else {
        // Direct output is used on devices where the regular plugin failed.
        // Let the page close this player instead of continuing with audio only.
        onSurfaceUnavailable?.call(serial);
      }
    };
  }

  // The plugin registers a controller by native player handle before setup
  // finishes. A second attempt on that handle can return a partial controller.
  Future<bool> _restorePluginSurface(
    NativeAndroidSurfaceController previous,
    int serial, {
    bool software = false,
  }) => _surfaceResult ??= () async {
    try {
      await previous.dispose(replacing: true);
      if (_disposed) return false;
      final configuration = VideoControllerConfiguration(
        hwdec: software ? 'no' : 'auto-safe',
      );
      final output =
          _createFallback?.call(configuration) ??
          VideoController(player, configuration: configuration);
      surfaceController = output;
      _firstFrameWatchdog.setSuspended(false);
      onSurfaceChanged?.call();
      // AndroidVideoController.create sets vo, wid and vid for the new output.
      await output.platform.future;
      return !_disposed;
    } catch (_) {
      if (!_disposed && _activeSerial == serial) {
        onSurfaceUnavailable?.call(serial);
      }
      return false;
    }
  }();
  late final NativeResumeSeekController resumeSeek;
  NativeStartupAudioSync? _startupSync;
  bool _readingStartupSync = false;
  final NativeFirstFrameWatchdog _firstFrameWatchdog =
      NativeFirstFrameWatchdog();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  bool _disposed = false;

  bool get isDisposed => _disposed;
  bool get awaitingFirstFrame => _firstFrameWatchdog.isActive;
  void reserveReady() => _firstFrameWatchdog.reserveReady();
  void clearSlowStart() => _firstFrameWatchdog.clearSlowStart();

  void track(StreamSubscription<dynamic> subscription) {
    if (_disposed) {
      unawaited(subscription.cancel());
      return;
    }
    _subscriptions.add(subscription);
  }

  void startFirstFrameWatchdog({
    required bool Function() isCurrent,
    required NativePlaybackStartupSnapshot Function() readSnapshot,
    required void Function(NativeStartupTimeoutEvent event) onTimeout,
    void Function()? onNeedsBackup,
    Future<void>? Function()? onSlowIndex,
    bool prepareSilentOpen = false,
    bool watchSlowStart = false,
    bool Function()? canSwitchSlow,
    bool watchSilentRecovery = false,
    Duration resumePosition = Duration.zero,
    required void Function(NativePlaybackStartupSnapshot snapshot) onFirstFrame,
  }) {
    if (_disposed) return;
    _cancelSurfaceProbe();
    _missingSurfaceSerial = null;
    _decodedFrame = false;
    _decodedFrames.start(
      isCurrent: isCurrent,
      canRead: () {
        if (_activeSerial < 0) return false;
        final output = surfaceController;
        if (output is NativeAndroidSurfaceController && output.suspended) {
          return false;
        }
        final snapshot = readSnapshot();
        // A seek can expose exactly the target and an image left on the
        // output before data arrives. Wait for a real clock tick when playing.
        return snapshot.position > Duration.zero &&
            (!snapshot.playing ||
                (snapshot.position.inMilliseconds !=
                        resumePosition.inMilliseconds &&
                    !resumeSeek.blocksStallRecovery));
      },
      usesTextureCounter: () =>
          surfaceController is NativeAndroidSurfaceController &&
          (surfaceController as NativeAndroidSurfaceController).gpu,
      readFrame: _readDecodedFrame ?? _probeFrame,
      onProbe: (reason) {
        if (reason == 'probe_failed' || reason == 'probe_timeout') {
          _recordFrameProbe(reason);
        }
      },
      onFrame: () {
        _decodedFrame = true;
        _firstFrameWatchdog.cancel();
        onFirstFrame(readSnapshot());
      },
    );
    _firstFrameWatchdog.start(
      isCurrent: isCurrent,
      onNeedsBackup: onNeedsBackup,
      onSlowIndex: onSlowIndex,
      pendingIndexKiB: () => _mediaTransport.pendingIndexKiB,
      prepareSilentOpen: prepareSilentOpen,
      watchSlowStart: watchSlowStart && resumePosition == Duration.zero,
      recoveryTarget: watchSilentRecovery ? resumePosition : null,
      canSwitchSlow: () =>
          (canSwitchSlow?.call() ?? false) &&
          (!watchSilentRecovery ||
              (_mediaTransport.usesPublicWorker &&
                  // Do not infer a silent HLS open from the absence of decoded
                  // bytes while a first segment is being fetched or prepared.
                  _mediaTransport.firstSegmentRanged == null &&
                  _mediaTransport.segmentsPrepared == 0 &&
                  _mediaTransport.segmentsServed == 0 &&
                  _mediaTransport.openingBytes == 0 &&
                  _mediaTransport.deliveredKiB == 0)),
      readCache: () async {
        final native = player.platform as dynamic;
        return (await native.getProperty(
              'demuxer-cache-state',
              waitForInitialization: false,
            ))
            as String;
      },
      readSnapshot: readSnapshot,
      onTimeout: (event) {
        _decodedFrames.cancel();
        final output = surfaceController;
        if (output is NativeAndroidSurfaceController &&
            output.lastFrame?.openSerial == _activeSerial &&
            output.lastFrame?.reason == 'texture_consume_failed' &&
            onSurfaceUnavailable != null) {
          // Let a transient texture error recover throughout the normal
          // startup window. A persistent consumer failure is not a bad URL.
          onSurfaceUnavailable!(_activeSerial);
          return;
        }
        onTimeout(event);
      },
      onFirstFrame: onFirstFrame,
    );
  }

  bool handlePlaybackProgress({
    required Duration previousPosition,
    required Duration currentPosition,
  }) {
    if (!_decodedFrame && currentPosition > previousPosition) {
      _decodedFrames.onProgress();
    }
    if (_mediaTransport.usesPublicWorker && _decodedFrame) {
      _mediaTransport.updateBufferedAhead(
        player.state.playing &&
                !player.state.buffering &&
                !resumeSeek.isPending &&
                !resumeSeek.isSeeking &&
                currentPosition >= previousPosition &&
                currentPosition - previousPosition < const Duration(seconds: 2)
            ? playbackWallTime(
                player.state.buffer - currentPosition,
                player.state.rate,
              )
            : Duration.zero,
      );
    }
    final sync = _startupSync;
    if (sync != null &&
        !_readingStartupSync &&
        sync.needsSample(currentPosition.inMilliseconds) &&
        player.state.playing &&
        !player.state.buffering) {
      unawaited(_checkStartupSync(sync, currentPosition.inMilliseconds));
    }
    return _firstFrameWatchdog.handleProgress(
      previousPosition: previousPosition,
      currentPosition: currentPosition,
      decodedFrame: _decodedFrame,
    );
  }

  void cancelFirstFrameWatchdog() {
    _cancelSurfaceProbe();
    _decodedFrames.cancel();
    _firstFrameWatchdog.cancel();
  }

  Future<void> _checkStartupSync(NativeStartupAudioSync sync, int ms) async {
    _readingStartupSync = true;
    final native = player.platform as dynamic;
    Future<String> read(String name) async =>
        (await native.getProperty(name, waitForInitialization: false))
            as String;
    int? millis(String raw) {
      final seconds = double.tryParse(raw);
      return seconds == null || !seconds.isFinite
          ? null
          : (seconds * 1000).round();
    }

    try {
      final audio = millis(await read('audio-pts'));
      if (!sync.usingVideoClock &&
          (audio != null ||
              !(await read('mpv-version')).contains('652a1dd') ||
              await read('video-sync') != 'audio' ||
              millis(await read('audio-delay')) != 0 ||
              (int.tryParse(await read('audio-out-params/samplerate')) ?? 0) <=
                  0)) {
        sync.end();
        return;
      }
      final change = millis(await read('total-avsync-change'));
      if (_disposed || !identical(sync, _startupSync) || !sync.observing) {
        return;
      }
      final mode = sync.sample(
        positionMs: ms,
        audioMs: audio,
        correctionMs: change,
      );
      if (mode != null) await _setLocalOption('video-sync', mode);
    } catch (_) {
      if (identical(sync, _startupSync)) finishStartupSync();
    } finally {
      _readingStartupSync = false;
    }
  }

  Future<void> _setLocalOption(String property, String mode) async {
    // Dispatch synchronously on an already initialized player. File-local
    // options are reset by mpv even if a new open interrupts this one.
    final native = player.platform as dynamic;
    try {
      await native.setProperty(
        'file-local-options/$property',
        mode,
        waitForInitialization: false,
      );
    } catch (_) {
      // The file may already have been unloaded.
    }
  }

  void finishStartupSync() {
    final restore = _startupSync?.end();
    if (restore != null && !_disposed) {
      unawaited(_setLocalOption('video-sync', restore));
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _detachOutputListener?.call();
    _detachOutputListener = null;
    _firstFrameWatchdog.dispose();
    _cancelSurfaceProbe();
    _decodedFrames.dispose();
    _onHlsCorrection = null;
    resumeSeek.dispose();
    _startupSync?.end();
    final subscriptions = List.of(_subscriptions);
    _subscriptions.clear();
    try {
      await Future.wait<void>([
        _transportRelease ??= _mediaTransport.dispose(),
        ?_surfaceResult,
        for (final subscription in subscriptions) subscription.cancel(),
      ]);
    } finally {
      try {
        final surface = surfaceController;
        if (surface is NativeAndroidSurfaceController) {
          await surface.dispose();
        } else {
          await drainNativeVideoOutput(surface);
        }
      } finally {
        await player.dispose();
      }
    }
  }
}
