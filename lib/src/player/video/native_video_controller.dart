import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../playback/verified_vod_manifests.dart';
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
    final playlist = playerState.playlist;
    final index = playlist.index;
    final uri = index >= 0 && index < playlist.medias.length
        ? playlist.medias[index].uri
        : null;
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

/// Owns delayed native resume seeks and rejects work from stale media opens.
final class NativeResumeSeekController {
  NativeResumeSeekController({
    required int Function() readOpenSerial,
    required Future<void> Function(Duration) seek,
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
  final Duration _initialDelay;
  final Duration _retryDelay;
  final Duration _seekTimeout;
  final int _maxAttempts;

  Timer? _timer;
  Timer? _seekDeadlineTimer;
  Timer? _nativeStartGrace;
  bool _seekTimedOut = false;
  bool _waitingForNativeStart = false;
  bool _segmentedStart = false;
  bool _correctingOvershoot = false;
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
    final position = target != null && target > current ? target : current;
    return playbackRecoveryPosition(position);
  }

  void arm({
    required int openSerial,
    required Duration position,
    bool startRequested = false,
    bool segmented = false,
  }) {
    if (_disposed) return;
    cancel();
    _target = position;
    _openSerial = openSerial;
    _waitingForNativeStart = startRequested;
    _segmentedStart = startRequested && segmented;
    if (startRequested) {
      // The demuxer may echo --start, then never produce a real tick. Let
      // the stall watchdog take over after the grace period. Keep the target
      // for a backup or late first tick without issuing a blind seek.
      _nativeStartGrace = Timer(_seekTimeout, () => _nativeStartGrace = null);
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
      _waitingForNativeStart = false;
      _segmentedStart = false;
      _correctingOvershoot = false;
      _nativeStartGrace?.cancel();
      _nativeStartGrace = null;
    }
  }

  void nudge({bool mediaReady = false}) {
    if (_disposed || _seekTimedOut || _openSerial != _readOpenSerial()) return;
    if (_waitingForNativeStart || _correctingOvershoot) return;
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
    if (_waitingForNativeStart &&
        value.inMilliseconds == target.inMilliseconds) {
      return;
    }
    if (_waitingForNativeStart && value > Duration.zero) {
      _nativeStartGrace?.cancel();
      _nativeStartGrace = null;
    }
    if (_segmentedStart && value > target + const Duration(seconds: 2)) {
      if (_waitingForNativeStart) {
        _waitingForNativeStart = false;
        _correctingOvershoot = true;
        _schedule(Duration.zero);
        return;
      }
      if (_correctingOvershoot && (_attempts == 0 || _seeking)) return;
    }
    if (value >= target - const Duration(seconds: 2)) {
      cancel();
      return;
    }
    if (value > Duration.zero) {
      _waitingForNativeStart = false;
      nudge();
    }
  }

  void cancel() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _seekDeadlineTimer?.cancel();
    _seekDeadlineTimer = null;
    _nativeStartGrace?.cancel();
    _nativeStartGrace = null;
    _seekTimedOut = false;
    _waitingForNativeStart = false;
    _segmentedStart = false;
    _correctingOvershoot = false;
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
      _generation++;
      _seekTimedOut = true;
      _seeking = false;
    });
    try {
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
      if (_correctingOvershoot) {
        _timer = Timer(_retryDelay, cancel);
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
  });

  final NativeStartupTimeoutPhase phase;
  final bool hasAlternative;
}

/// Owns native first-frame timeout polling independently from page state.
final class NativeFirstFrameWatchdog {
  Timer? _timer;
  Timer? _hardDeadline;
  var _generation = 0;
  var _disposed = false;

  bool get isActive => _timer != null || _hardDeadline != null;
  bool get isDisposed => _disposed;

  void start({
    required bool Function() isCurrent,
    required NativePlaybackStartupSnapshot Function() readSnapshot,
    required void Function(NativeStartupTimeoutEvent event) onTimeout,
    void Function()? onNeedsBackup,
    void Function(NativePlaybackStartupSnapshot snapshot)? onFirstFrame,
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
    var waitedForDecoder = false;
    var waitedForPayload = false;
    Duration? previousBuffer;
    var noProgress = Duration.zero;
    var clockWithoutVideo = Duration.zero;
    var hadClock = false;
    void check({required bool hardTimedOut}) {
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
        // With no second route the soft deadline used to be a no-op until
        // the hard timeout. Prepare one alternative, without interrupting a
        // buffering stream or resetting the original startup deadline. Audio
        // progress without an image also merits a backup, even with a buffer.
        if (!requestedBackup &&
            !snapshot.hasAlternative &&
            !snapshot.decodedFrame &&
            (stalled ||
                snapshot.position > Duration.zero ||
                snapshot.buffer <= Duration.zero)) {
          requestedBackup = true;
          onNeedsBackup?.call();
          if (_disposed || generation != _generation) return;
        }
        _timer = Timer(pollInterval, () => check(hardTimedOut: false));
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
        _timer = Timer(
          const Duration(seconds: 3),
          () => check(hardTimedOut: false),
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
        _timer = Timer(
          const Duration(seconds: 3),
          () => check(hardTimedOut: false),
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

    // A busy UI isolate can delay polls. A deadline scheduled once at startup
    // must remain due even when relative poll callbacks are running late.
    _hardDeadline = Timer(hardTimeout, () => check(hardTimedOut: true));
    _timer = Timer(softTimeout, () => check(hardTimedOut: false));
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
    _timer?.cancel();
    _timer = null;
    _hardDeadline?.cancel();
    _hardDeadline = null;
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
  int _generation = 0;
  bool _disposed = false;
  bool _reading = false;

  void start({
    required bool Function() isCurrent,
    required bool Function() canRead,
    required Future<bool> Function() readFrame,
    required void Function() onFrame,
    void Function(String reason)? onProbe,
    Duration interval = const Duration(milliseconds: 400),
    Duration readTimeout = const Duration(seconds: 2),
  }) {
    cancel();
    if (_disposed) return;
    final generation = _generation;
    _timer = Timer.periodic(interval, (_) async {
      if (_disposed || generation != _generation || !isCurrent()) {
        if (generation == _generation) cancel();
        return;
      }
      if (_reading || !canRead()) return;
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
    });
  }

  void cancel() {
    _generation++;
    _reading = false;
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

/// Immutable input to one native open. A media URL never travels without its
/// request headers and trust requirements.
final class NativePlaybackRequest {
  NativePlaybackRequest({
    required this.url,
    required Map<String, String> headers,
    required this.format,
    required this.publicHttpOnly,
    this.serverVerified = false,
    this.verifiedVod,
    this.privateLibraryOrigin,
    this.resumePosition = Duration.zero,
  }) : headers = Map.unmodifiable(headers);
  final String url;
  final Map<String, String> headers;
  final String format;
  final bool publicHttpOnly;
  final bool serverVerified;
  final VerifiedVodManifests? verifiedVod;
  final Uri? privateLibraryOrigin;
  final Duration resumePosition;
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
        configuration: const PlayerConfiguration(bufferSize: 64 * 1024 * 1024),
      ) {
    _configuration = _configureNativePlayer(player);
    surfaceController = NativeVideoCompatibility.instance.usesDirectSurface
        ? NativeAndroidSurfaceController(player: player)
        : VideoController(
            player,
            configuration: NativeVideoCompatibility.instance.configuration,
          );
    resumeSeek = NativeResumeSeekController(
      readOpenSerial: readOpenSerial ?? () => 0,
      seek: player.seek,
    );
  }

  Future<void>? _configuration;
  static const _streamOptions =
      'reconnect=1,reconnect_streamed=1,reconnect_delay_max=2,http_persistent=1,http_multiple=1';

  static Future<void> _configureNativePlayer(Player player) async {
    if (player.platform is! NativePlayer) return;
    final native = player.platform as dynamic;
    const properties = <String, String>{
      'cache': 'yes',
      'demuxer-max-bytes': '67108864',
      'demuxer-max-back-bytes': '16777216',
      'demuxer-readahead-secs': '60',
      'demuxer-lavf-probesize': '524288',
      'demuxer-lavf-analyzeduration': '1.5',
      'hls-bitrate': 'max',
      'stream-lavf-o': '$_streamOptions,rw_timeout=8000000',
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
  Future<void> _configurePublicWorker(bool Function() isCurrent) async {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.windows ||
        player.platform is! NativePlayer) {
      return;
    }
    await _configuration;
    if (_disposed || !isCurrent()) return;
    final native = player.platform as dynamic;
    final worker = _mediaTransport.usesPublicWorker;
    try {
      await native.setProperty('network-timeout', worker ? '24' : '5');
      if (_disposed || !isCurrent()) return;
      await native.setProperty(
        'stream-lavf-o',
        '$_streamOptions,rw_timeout=${worker ? 24000000 : 8000000}',
      );
    } catch (_) {
      // Older native builds may not expose runtime timeout options.
    }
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
  }) : _readDecodedFrame = readDecodedFrame,
       _prepareMediaForTesting = prepareMedia {
    assert(identical(surfaceController.player, player));
    resumeSeek = NativeResumeSeekController(
      readOpenSerial: readOpenSerial,
      seek: player.seek,
    );
  }

  final Player player;
  void Function(MediaTransportFailure)? onTransportFailure;
  final NativeMediaEventGuard events = NativeMediaEventGuard();
  bool _softwareDecodeTried = false;
  Future<bool> Function()? _readDecodedFrame;
  final NativeDecodedFrameMonitor _decodedFrames = NativeDecodedFrameMonitor();
  bool _decodedFrame = false;
  bool get hasDecodedFrame => _decodedFrame;
  bool get receivingMedia => _mediaTransport.receivingMedia;
  void prepareNextIndex(String url, Map<String, String> headers) =>
      _mediaTransport.prepareNextIndex(url, headers);
  void cancelNextIndex() => _mediaTransport.cancelNextIndex();
  final NativeMediaTransport _mediaTransport = NativeMediaTransport();
  NativeMediaPreparer? _prepareMediaForTesting;
  int _activeSerial = -1;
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
      'video_output': surface is NativeAndroidSurfaceController
          ? (surface.directOutput ? 'mediacodec_embed' : 'gpu_software')
          : 'gpu',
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
    bool fromStart = false,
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
          !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
      serverVerified: serverVerified,
      recoverPublicMp4:
          !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
      headers: headers,
      format: format,
      publicHttpOnly: publicHttpOnly,
      privateLibraryOrigin: privateLibraryOrigin,
      verifiedVod: verifiedVod,
      fromStart: fromStart,
      resumePosition: resumePosition,
      onFailure: onFailure,
    );
  }

  /// The page requests an open; transport, ownership, play permission and
  /// resume seek form one operation here rather than independent UI futures.
  Future<bool> openRequest(
    NativePlaybackRequest request, {
    required int serial,
    required bool Function() isCurrent,
    required bool Function() canPlay,
    required void Function() onDispatched,
  }) async {
    if (_disposed || !isCurrent()) return false;
    finishStartupSync();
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
      fromStart: request.resumePosition == Duration.zero,
      resumePosition: request.resumePosition,
      onFailure: (failure) {
        if (!_disposed && isCurrent()) onTransportFailure?.call(failure);
      },
    );
    if (_disposed || !isCurrent()) return false;
    await _configurePublicWorker(isCurrent);
    if (_disposed || !isCurrent()) return false;
    events.beginOpen(openSerial: serial, mediaUri: media.uri);
    _activeSerial = serial;
    _probeCount = 0;
    _probeReason = 'awaiting_image';
    _lastProbeSignature = null;
    final surface = surfaceController;
    if (surface is NativeAndroidSurfaceController) {
      // A previous media may still be draining. Stop it before allocating the
      // new texture, so its last image cannot confirm the replacement open.
      await player.stop();
      if (_disposed || !isCurrent()) return false;
      await surface.beginOpen(serial);
      if (_disposed || !isCurrent()) return false;
    }
    onDispatched();
    // Start network media at the requested offset in the demuxer. Blind
    // seeks during connect can restart downloads, freeze a freshly opened
    // HLS stream and show a frame from the beginning of the episode.
    final useNativeStart =
        request.resumePosition > Duration.zero &&
        (media.uri.startsWith('https://') || media.uri.startsWith('http://'));
    await player.open(
      useNativeStart ? media.copyWith(start: request.resumePosition) : media,
      play: false,
    );
    if (_disposed || !isCurrent() || !canPlay()) return false;
    await playNativeIfCurrent(
      player,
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
    if (request.resumePosition > Duration.zero) {
      final path = Uri.tryParse(request.url)?.path.toLowerCase() ?? '';
      resumeSeek.arm(
        openSerial: serial,
        position: request.resumePosition,
        startRequested: useNativeStart,
        segmented:
            const {'hls', 'm3u8'}.contains(request.format.toLowerCase()) ||
            path.endsWith('.m3u8') ||
            path.contains('/api/v3/playlist/'),
      );
      if (useNativeStart) {
        final list = player.state.playlist;
        if (list.index >= 0 &&
            list.index < list.medias.length &&
            list.medias[list.index].uri == media.uri) {
          resumeSeek.handleProgress(player.state.position);
        }
      }
    }
    return true;
  }

  /// Only decoded-video failure warrants changing the decoder. A missing URL,
  /// DNS failure or inaccessible CDN is not fixed by software decoding.
  Future<bool> trySoftwareDecoding({required int serial}) async {
    final playlist = player.state.playlist;
    final index = playlist.index;
    final uri = index >= 0 && index < playlist.medias.length
        ? playlist.medias[index].uri
        : null;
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
    _softwareDecodeTried = true;
    try {
      final surface = surfaceController;
      if (surface is NativeAndroidSurfaceController) {
        // Preserve a real software fallback instead of repeatedly reopening
        // a direct MediaCodec-only output with an incompatible decoder.
        await surface.useSoftwareOutput();
      } else {
        final native = player.platform as dynamic;
        await native.setProperty('hwdec', 'no');
      }
      return !_disposed;
    } catch (_) {
      return false;
    }
  }

  late final VideoController surfaceController;
  late final NativeResumeSeekController resumeSeek;
  NativeStartupAudioSync? _startupSync;
  bool _readingStartupSync = false;
  final NativeFirstFrameWatchdog _firstFrameWatchdog =
      NativeFirstFrameWatchdog();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  bool _disposed = false;

  bool get isDisposed => _disposed;
  bool get awaitingFirstFrame => _firstFrameWatchdog.isActive;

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
    Duration resumePosition = Duration.zero,
    required void Function(NativePlaybackStartupSnapshot snapshot) onFirstFrame,
  }) {
    if (_disposed) return;
    _decodedFrame = false;
    _decodedFrames.start(
      isCurrent: isCurrent,
      canRead: () {
        if (_activeSerial < 0) return false;
        final snapshot = readSnapshot();
        // A seek can expose exactly the target and an image left on the
        // output before data arrives. Wait for a real clock tick when playing.
        return snapshot.position > Duration.zero &&
            (!snapshot.playing ||
                (snapshot.position.inMilliseconds !=
                        resumePosition.inMilliseconds &&
                    !resumeSeek.blocksStallRecovery));
      },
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
      readSnapshot: readSnapshot,
      onTimeout: (event) {
        _decodedFrames.cancel();
        onTimeout(event);
      },
      onFirstFrame: onFirstFrame,
    );
  }

  bool handlePlaybackProgress({
    required Duration previousPosition,
    required Duration currentPosition,
  }) {
    if (_mediaTransport.usesPublicWorker && _decodedFrame) {
      _mediaTransport.updateBufferedAhead(
        player.state.playing &&
                !player.state.buffering &&
                !resumeSeek.isPending &&
                !resumeSeek.isSeeking &&
                currentPosition >= previousPosition &&
                currentPosition - previousPosition < const Duration(seconds: 2)
            ? player.state.buffer - currentPosition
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
      if (mode != null) await _setLocalSync(mode);
    } catch (_) {
      if (identical(sync, _startupSync)) finishStartupSync();
    } finally {
      _readingStartupSync = false;
    }
  }

  Future<void> _setLocalSync(String mode) async {
    // Dispatch synchronously on an already initialized player. File-local
    // options are reset by mpv even if a new open interrupts this one.
    final native = player.platform as dynamic;
    try {
      await native.setProperty(
        'file-local-options/video-sync',
        mode,
        waitForInitialization: false,
      );
    } catch (_) {
      // The file may already have been unloaded.
    }
  }

  void finishStartupSync() {
    final restore = _startupSync?.end();
    if (restore != null && !_disposed) unawaited(_setLocalSync(restore));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _firstFrameWatchdog.dispose();
    _decodedFrames.dispose();
    resumeSeek.dispose();
    _startupSync?.end();
    final subscriptions = List.of(_subscriptions);
    _subscriptions.clear();
    await Future.wait(subscriptions.map((item) => item.cancel()));
    await _mediaTransport.dispose();
    final surface = surfaceController;
    if (surface is NativeAndroidSurfaceController) {
      await surface.dispose();
    } else {
      await drainNativeVideoOutput(surface);
    }
    await player.dispose();
  }
}
