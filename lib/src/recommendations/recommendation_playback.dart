import 'dart:math' as math;

import '../domain/anime_models.dart' show playbackReachedEnd;

/// A watch becomes effective at 25% or ten minutes, whichever arrives first.
Duration recommendationEffectiveWatchThreshold(Duration duration) {
  if (duration <= Duration.zero) return Duration.zero;
  return Duration(
    milliseconds: math.min(
      const Duration(minutes: 10).inMilliseconds,
      (duration.inMilliseconds * 0.25).round(),
    ),
  );
}

/// Recommendation completion uses 90% or the guarded two-minute credits window.
bool recommendationPlaybackReachedCompletion({
  required Duration position,
  required Duration duration,
}) => playbackReachedEnd(
  position,
  duration,
  ratio: 0.90,
  margin: const Duration(minutes: 2),
);
