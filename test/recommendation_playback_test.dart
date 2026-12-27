import 'package:anime/src/domain/anime_models.dart' show playbackReachedEnd;
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'credits and percentage boundaries are inclusive at original clock precision',
    () {
      for (final (ratio, margin, seconds, edge) in [
        (0.98, 15, 100, 85),
        (0.98, 15, 600, 585),
        (0.98, 15, 1200, 1176),
        (0.90, 120, 60, 51),
        (0.90, 120, 900, 780),
        (0.90, 120, 1800, 1620),
      ]) {
        final total = Duration(seconds: seconds);
        final boundary = Duration(seconds: edge);
        bool reached(Duration value) => playbackReachedEnd(
          value,
          total,
          ratio: ratio,
          margin: Duration(seconds: margin),
        );
        expect(reached(boundary - const Duration(microseconds: 1)), isFalse);
        expect(reached(boundary), isTrue);
        expect(reached(boundary + const Duration(milliseconds: 1)), isTrue);
        expect(reached(total), isTrue);
        expect(reached(total + const Duration(milliseconds: 1)), isTrue);
      }
    },
  );

  test('a trailer is not completed by its first frame or by a short tail', () {
    for (final seconds in [1, 15, 60, 119, 120, 121, 300]) {
      final duration = Duration(seconds: seconds);
      for (final ratio in [0.0, 0.25, 0.75, 0.849]) {
        expect(
          recommendationPlaybackReachedCompletion(
            position: duration * ratio,
            duration: duration,
          ),
          isFalse,
          reason: 'duration=$seconds ratio=$ratio',
        );
      }
      expect(
        recommendationPlaybackReachedCompletion(
          position: duration,
          duration: duration,
        ),
        isTrue,
      );
    }
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 13),
        duration: const Duration(minutes: 15),
      ),
      isTrue,
    );
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 12, seconds: 59),
        duration: const Duration(minutes: 15),
      ),
      isFalse,
    );
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 27),
        duration: const Duration(minutes: 30),
      ),
      isTrue,
    );
    expect(
      recommendationPlaybackReachedCompletion(
        position: Duration.zero,
        duration: Duration.zero,
      ),
      isFalse,
    );
  });

  test('effective watch uses the earlier of 25 percent and ten minutes', () {
    expect(
      recommendationEffectiveWatchThreshold(const Duration(minutes: 24)),
      const Duration(minutes: 6),
    );
    expect(
      recommendationEffectiveWatchThreshold(const Duration(minutes: 60)),
      const Duration(minutes: 10),
    );
  });

  test('completion follows 90 percent or two minutes remaining', () {
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 26),
        duration: const Duration(minutes: 30),
      ),
      isFalse,
    );
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 27),
        duration: const Duration(minutes: 30),
      ),
      isTrue,
    );
    expect(
      recommendationPlaybackReachedCompletion(
        position: const Duration(minutes: 58),
        duration: const Duration(minutes: 60),
      ),
      isTrue,
    );
  });
}
