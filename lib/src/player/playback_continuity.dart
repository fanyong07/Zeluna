import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import '../data/playback_prefetch_cache.dart';
import '../domain/anime_models.dart';
import '../playback/playback_request_identity.dart';
import 'playback_budget.dart';

/// Keep the first tap and a quick double tap immediate. On key repeat the
/// selection still changes on every tap, but only the final one needs a scan
/// or a decoder. Stopping the old media can overlap this settling interval.
final class EpisodeSelectionGate {
  Timer? _window;
  Completer<bool>? _pending;
  int _count = 0;

  Future<bool> select() {
    _window?.cancel();
    _pending?.complete(false);
    _pending = ++_count > 2 ? Completer<bool>() : null;
    _window = Timer(const Duration(milliseconds: 220), () => _finish(true));
    return _pending?.future ?? Future.value(true);
  }

  void _finish(bool open) {
    _count = 0;
    _pending?.complete(open);
    _pending = null;
  }

  void dispose() {
    _window?.cancel();
    _finish(false);
  }
}

const _lastFrameDrift = Duration(milliseconds: 100);

// Native players can raise buffering just before EOF, while the last
// frames are still in the decoder. Retain only the already bounded live
// request. This never starts a request or authorizes an episode change.
bool retainOpeningAtBufferBoundary({
  required Duration position,
  required Duration duration,
  required Duration buffer,
  required double rate,
}) =>
    position > Duration.zero &&
    duration >= position &&
    buffer >= position &&
    duration - buffer <= _lastFrameDrift &&
    playbackWallTime(duration - position, rate) <=
        const Duration(milliseconds: 250);

/// EOF alone is not a completion certificate. Allow bounded duration and
/// trailing-credit drift, tightening the bound after a known demux failure.
bool prematurePlaybackEnd({
  required Duration duration,
  required Duration position,
  required Duration buffer,
  required bool readError,
  required bool timelineReset,
}) {
  if (duration <= Duration.zero || position >= duration) return false;
  final left = duration - position;
  if (timelineReset && left > const Duration(seconds: 15)) return true;
  if (duration - buffer <= const Duration(seconds: 5)) return false;
  final tolerance = (duration.inMilliseconds ~/ 6).clamp(
    2000,
    readError || timelineReset ? 15000 : 30000,
  );
  return left > Duration(milliseconds: tolerance);
}

/// A visible Windows player loses keyboard focus when the viewer uses a
/// second window. Keep its recovery and next-episode work alive until the
/// player is actually hidden. Mobile interruptions still suspend that work.
bool playbackWindowIsVisible(
  AppLifecycleState state, {
  required bool nativeWindows,
}) =>
    state == AppLifecycleState.resumed ||
    nativeWindows && state == AppLifecycleState.inactive;

/// Current playback owns the network until it has both progressed and built
/// a small reserve. Route-only warmup must not compete with the first segments.
bool canSpendBandwidthOnNextEpisode({
  required Duration position,
  required Duration buffer,
  double rate = 1,
  bool bufferedToEnd = false,
}) {
  final ahead = playbackWallTime(buffer - position, rate);
  final played = playbackWallTime(position, rate);
  // A fast connection can prepare the next lookup earlier once it has
  // twice the normal reserve. Leave a slow start its full head start.
  return (played >= const Duration(seconds: 6) &&
          (ahead >= const Duration(seconds: 24) || bufferedToEnd)) ||
      (played >= const Duration(seconds: 12) &&
          ahead >= const Duration(seconds: 12));
}

typedef NextEpisodeWarmupTimerFactory =
    Timer Function(Duration delay, void Function() callback);

/// Owns the bounded two-stage warmup schedule for one playback cycle.
///
/// Network work remains owned by the player/discovery controllers. This class
/// only coalesces the delayed initial trigger and guarantees that the
/// near-transition force refresh is requested at most once before [reset].
final class NextEpisodeWarmupCoordinator {
  NextEpisodeWarmupCoordinator({
    NextEpisodeWarmupTimerFactory? timerFactory,
    DateTime Function()? now,
  }) : _timerFactory = timerFactory ?? Timer.new,
       _now = now ?? DateTime.now;

  static const stablePlaybackDelay = Duration(seconds: 3);
  static const nearTransitionRefreshWindow = Duration(minutes: 3);

  final NextEpisodeWarmupTimerFactory _timerFactory;
  final DateTime Function() _now;
  DateTime? _lastValidityCheck;
  bool _pendingIndex = false;
  bool _pendingOpening = false;
  Timer? _initialDelayTimer;
  var _lookupStarted = false;
  var _refreshRequested = false;

  bool get initialDelayScheduled => _initialDelayTimer != null;
  bool get lookupStarted => _lookupStarted;
  bool get refreshRequested => _refreshRequested;

  bool scheduleInitial({
    required bool Function() canStart,
    required void Function() onStart,
    Duration delay = stablePlaybackDelay,
  }) {
    _requireNonNegative(delay, 'delay');
    if (_lookupStarted || _initialDelayTimer != null) return false;

    late final Timer timer;
    timer = _timerFactory(delay, () {
      if (!identical(_initialDelayTimer, timer)) return;
      _initialDelayTimer = null;
      if (canStart()) onStart();
    });
    _initialDelayTimer = timer;
    return true;
  }

  bool markLookupStarted({bool forceRefresh = false}) {
    if (_lookupStarted && !forceRefresh) return false;
    _pendingOpening = _pendingIndex = false;
    _lookupStarted = true;
    return true;
  }

  void routeReady() => _pendingOpening = _pendingIndex = _lookupStarted;
  bool get awaitingOpening => _pendingOpening;

  bool get awaitingReserve => _pendingIndex;

  bool takeIndexOpportunity({
    required Duration ahead,
    required double rate,
    required bool bufferedToEnd,
  }) {
    if (!_pendingIndex ||
        ahead <= Duration.zero ||
        (!bufferedToEnd &&
            playbackWallTime(ahead, rate) < healthyPlaybackReserve)) {
      return false;
    }
    _pendingIndex = false;
    return true;
  }

  // One speculative read per verified route. Compute the window in wall
  // time so a changed playback rate or terminal credits cannot strand it.
  bool takeOpeningOpportunity({
    required Duration remaining,
    required Duration untilEnd,
    required Duration ahead,
    required double rate,
  }) {
    // Audio and video end timestamps can differ by a frame. Windows HLS
    // reported the final buffered time 27 ms short of the container. This
    // tolerance is only for spending bandwidth, never proof of completion.
    if (!_pendingOpening ||
        remaining <= Duration.zero ||
        remaining > untilEnd ||
        ahead <= Duration.zero) {
      return false;
    }
    final wall = playbackWallTime(remaining, rate);
    if (wall > const Duration(seconds: 5) ||
        wall < const Duration(seconds: 1)) {
      return false;
    }
    if (untilEnd - ahead > _lastFrameDrift &&
        playbackWallTime(ahead, rate) < healthyPlaybackReserve) {
      return false;
    }
    _pendingOpening = false;
    return true;
  }

  bool requestNearTransitionRefresh({
    required Duration duration,
    required Duration position,
    double rate = 1,
    bool busy = false,
    bool Function()? isReady,
  }) {
    if (!_lookupStarted ||
        _refreshRequested ||
        busy ||
        duration <= Duration.zero) {
      return false;
    }
    final remaining = calculateRequiredWarmupValidity(
      duration: duration,
      position: position,
      safetyMargin: Duration.zero,
      rate: rate,
    )!;
    if (remaining > nearTransitionRefreshWindow) return false;
    if (isReady != null) {
      // A long pause can consume a signed URL's lifetime. Recheck after
      // resuming without rebuilding the cache key on every position event.
      final now = _now();
      final last = _lastValidityCheck;
      if (last != null &&
          !now.isBefore(last) &&
          now.difference(last) < const Duration(seconds: 15)) {
        return false;
      }
      _lastValidityCheck = now;
      if (isReady()) return false;
    }
    _refreshRequested = true;
    return true;
  }

  void cancelInitialDelay() {
    _initialDelayTimer?.cancel();
    _initialDelayTimer = null;
  }

  void reset() {
    cancelInitialDelay();
    _lookupStarted = false;
    _refreshRequested = false;
    _lastValidityCheck = null;
    _pendingOpening = _pendingIndex = false;
  }
}

/// Calculates how long a warmed route must remain valid before it can be used
/// for the expected episode transition.
///
/// An unknown or non-positive media duration returns `null` so callers do not
/// accidentally treat an unknown transition time as an immediate transition.
/// Positions outside the media range are clamped before the remaining time is
/// calculated.
Duration? calculateRequiredWarmupValidity({
  required Duration? duration,
  required Duration position,
  required Duration safetyMargin,
  double rate = 1,
}) {
  _requireNonNegative(safetyMargin, 'safetyMargin');
  if (duration == null || duration <= Duration.zero) return null;

  final normalizedPosition = position < Duration.zero
      ? Duration.zero
      : position > duration
      ? duration
      : position;
  return playbackWallTime(duration - normalizedPosition, rate) + safetyMargin;
}

/// Whether [bundle] can safely cover the expected episode transition.
///
/// The primary route must still be available, verified, backed by an HTTP(S)
/// URL and valid strictly beyond the required threshold. When
/// [requireVerifiedFallback] is true, the bundle must also contain a fallback
/// that satisfies the same checks.
bool warmupBundleCoversExpectedTransition(
  NextEpisodeWarmupBundle bundle, {
  required String expectedEpisodeIdentity,
  required DateTime now,
  required Duration requiredValidity,
  bool requireVerifiedFallback = false,
}) {
  _requireNonNegative(requiredValidity, 'requiredValidity');
  if (!_matchesEpisodeIdentity(bundle, expectedEpisodeIdentity)) return false;
  if (!_isVerifiedRouteValidBeyond(bundle.primary, now, requiredValidity)) {
    return false;
  }
  if (!requireVerifiedFallback) return true;
  final fallback = bundle.fallback;
  return fallback != null &&
      _isVerifiedRouteValidBeyond(fallback, now, requiredValidity);
}

/// Builds the bounded route inventory consumed at an episode transition.
///
/// Invalid routes are removed at transition time. If the original primary is
/// stale but its verified fallback remains fresh, that fallback is promoted so
/// the player can recover without starting a cold discovery first. The
/// returned list cannot be mutated by its caller.
List<PlaybackLine> buildWarmupTransitionInventory(
  NextEpisodeWarmupBundle bundle, {
  required String expectedEpisodeIdentity,
  required DateTime now,
  required Duration minValidity,
}) {
  _requireNonNegative(minValidity, 'minValidity');
  if (!_matchesEpisodeIdentity(bundle, expectedEpisodeIdentity)) {
    return const <PlaybackLine>[];
  }
  return List<PlaybackLine>.unmodifiable(
    bundle.allLines
        .where((line) => _isVerifiedRouteValidBeyond(line, now, minValidity))
        .take(2),
  );
}

/// Re-checks the prepared fallback immediately before recovery.
///
/// The expected id prevents a newly discovered line from being mistaken for
/// the bounded warmup fallback, while the route checks prevent an expired or
/// unverified cached line from delaying cold discovery.
bool warmupFallbackReadyForImmediateRecovery(
  PlaybackLine? line, {
  required PlaybackLine? expected,
  required DateTime now,
  Duration minValidity = Duration.zero,
}) {
  _requireNonNegative(minValidity, 'minValidity');
  return samePlaybackRoute(line, expected) &&
      line!.id.trim().isNotEmpty &&
      _isVerifiedRouteValidBeyond(line, now, minValidity);
}

bool _matchesEpisodeIdentity(
  NextEpisodeWarmupBundle bundle,
  String expectedEpisodeIdentity,
) {
  final expected = expectedEpisodeIdentity.trim();
  return expected.isNotEmpty && bundle.episodeIdentity == expected;
}

bool _isVerifiedRouteValidBeyond(
  PlaybackLine line,
  DateTime now,
  Duration requiredValidity,
) {
  if (!line.available || (!line.serverVerified && !line.clientVerified)) {
    return false;
  }
  final rawUrl = line.url?.trim() ?? '';
  final uri = Uri.tryParse(rawUrl);
  if (uri == null ||
      !uri.hasAuthority ||
      (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final expiresAt = line.expiresAt;
  return expiresAt == null || expiresAt.isAfter(now.add(requiredValidity));
}

void _requireNonNegative(Duration value, String name) {
  if (value < Duration.zero) {
    throw ArgumentError.value(value, name, 'must not be negative');
  }
}
