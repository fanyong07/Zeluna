import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'package:anime/src/data/playback_prefetch_cache.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_continuity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('visible Windows playback survives loss of keyboard focus', () {
    for (final state in AppLifecycleState.values) {
      expect(
        playbackWindowIsVisible(state, nativeWindows: true),
        const {
          AppLifecycleState.resumed,
          AppLifecycleState.inactive,
        }.contains(state),
        reason: state.name,
      );
      expect(
        playbackWindowIsVisible(state, nativeWindows: false),
        state == AppLifecycleState.resumed,
        reason: state.name,
      );
    }
  });

  test('next-episode lookup yields bandwidth until current buffer is safe', () {
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 6),
        buffer: const Duration(seconds: 30),
      ),
      isTrue,
    );
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 6),
        buffer: const Duration(seconds: 18),
      ),
      isFalse,
    );
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 3),
        buffer: const Duration(seconds: 5),
      ),
      isFalse,
    );
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 3),
        buffer: const Duration(seconds: 30),
      ),
      isFalse,
    );
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 20),
        buffer: const Duration(seconds: 25),
      ),
      isFalse,
    );
    expect(
      canSpendBandwidthOnNextEpisode(
        position: const Duration(seconds: 20),
        buffer: const Duration(seconds: 32),
      ),
      isTrue,
    );
  });

  final preparedAt = DateTime.utc(2026, 8, 9, 12);

  PlaybackLine line({
    required String id,
    required DateTime? expiresAt,
    String providerId = 'zeluna:primary',
    bool serverVerified = true,
    bool clientVerified = false,
  }) {
    return PlaybackLine(
      id: id,
      episodeId: 2,
      providerId: providerId,
      providerName: providerId,
      title: id,
      quality: '1080P',
      format: 'hls',
      url: 'https://$id.example/video.m3u8',
      available: true,
      serverVerified: serverVerified,
      clientVerified: clientVerified,
      expiresAt: expiresAt,
    );
  }

  NextEpisodeWarmupBundle bundle({
    required PlaybackLine primary,
    Iterable<PlaybackLine> fallbacks = const <PlaybackLine>[],
  }) {
    final cache = NextEpisodeWarmupCache(now: () => preparedAt);
    return cache.write(
      'episode:2',
      episodeIdentity: 'subject:1|episode:2',
      primary: primary,
      fallbacks: fallbacks,
      preparedAt: preparedAt,
    )!;
  }

  group('required warmup validity', () {
    test('adds the remaining playback time and safety margin', () {
      expect(
        calculateRequiredWarmupValidity(
          duration: const Duration(minutes: 24),
          position: const Duration(minutes: 19, seconds: 30),
          safetyMargin: const Duration(seconds: 45),
        ),
        const Duration(minutes: 5, seconds: 15),
      );
    });

    test('does not guess when duration is unknown or non-positive', () {
      expect(
        calculateRequiredWarmupValidity(
          duration: null,
          position: const Duration(minutes: 3),
          safetyMargin: const Duration(seconds: 30),
        ),
        isNull,
      );
      expect(
        calculateRequiredWarmupValidity(
          duration: Duration.zero,
          position: Duration.zero,
          safetyMargin: const Duration(seconds: 30),
        ),
        isNull,
      );
      expect(
        calculateRequiredWarmupValidity(
          duration: const Duration(seconds: -1),
          position: Duration.zero,
          safetyMargin: const Duration(seconds: 30),
        ),
        isNull,
      );
    });

    test('clamps positions before and after the media range', () {
      expect(
        calculateRequiredWarmupValidity(
          duration: const Duration(minutes: 10),
          position: const Duration(seconds: -15),
          safetyMargin: const Duration(seconds: 30),
        ),
        const Duration(minutes: 10, seconds: 30),
      );
      expect(
        calculateRequiredWarmupValidity(
          duration: const Duration(minutes: 10),
          position: const Duration(minutes: 12),
          safetyMargin: const Duration(seconds: 30),
        ),
        const Duration(seconds: 30),
      );
    });

    test('rejects a negative safety margin', () {
      expect(
        () => calculateRequiredWarmupValidity(
          duration: const Duration(minutes: 10),
          position: Duration.zero,
          safetyMargin: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });
  });

  group('next-episode warmup schedule', () {
    test('delays and coalesces the stable-play warmup', () {
      final timers = <_ManualTimer>[];
      final delays = <Duration>[];
      final coordinator = NextEpisodeWarmupCoordinator(
        timerFactory: (delay, callback) {
          delays.add(delay);
          final timer = _ManualTimer(callback);
          timers.add(timer);
          return timer;
        },
      );
      var starts = 0;

      bool schedule() => coordinator.scheduleInitial(
        canStart: () => true,
        onStart: () {
          expect(coordinator.markLookupStarted(), isTrue);
          starts += 1;
        },
      );

      expect(schedule(), isTrue);
      expect(schedule(), isFalse);
      expect(starts, 0);
      expect(delays, [NextEpisodeWarmupCoordinator.stablePlaybackDelay]);

      timers.single.fire();

      expect(starts, 1);
      expect(coordinator.lookupStarted, isTrue);
      expect(coordinator.initialDelayScheduled, isFalse);
      expect(schedule(), isFalse);
    });

    test('reset cancels a delayed callback and permits a new cycle', () {
      final timers = <_ManualTimer>[];
      final coordinator = NextEpisodeWarmupCoordinator(
        timerFactory: (_, callback) {
          final timer = _ManualTimer(callback);
          timers.add(timer);
          return timer;
        },
      );
      var starts = 0;

      expect(
        coordinator.scheduleInitial(
          canStart: () => true,
          onStart: () => starts += 1,
        ),
        isTrue,
      );
      coordinator.reset();
      timers.single.fire();

      expect(starts, 0);
      expect(coordinator.lookupStarted, isFalse);
      expect(
        coordinator.scheduleInitial(
          canStart: () => true,
          onStart: () => starts += 1,
        ),
        isTrue,
      );
    });

    test('requests exactly one refresh inside the transition window', () {
      final coordinator = NextEpisodeWarmupCoordinator();
      expect(coordinator.markLookupStarted(), isTrue);

      expect(
        coordinator.requestNearTransitionRefresh(
          duration: const Duration(minutes: 24),
          position: const Duration(minutes: 20, seconds: 59),
        ),
        isFalse,
      );
      expect(
        coordinator.requestNearTransitionRefresh(
          duration: const Duration(minutes: 24),
          position: const Duration(minutes: 21),
        ),
        isTrue,
      );
      expect(
        coordinator.requestNearTransitionRefresh(
          duration: const Duration(minutes: 24),
          position: const Duration(minutes: 23),
        ),
        isFalse,
      );
      expect(coordinator.refreshRequested, isTrue);

      coordinator.reset();
      expect(coordinator.refreshRequested, isFalse);
      expect(
        coordinator.requestNearTransitionRefresh(
          duration: const Duration(minutes: 24),
          position: const Duration(minutes: 23),
        ),
        isFalse,
      );
    });
  });

  group('warmup bundle coverage', () {
    test('accepts a primary valid strictly beyond the threshold', () {
      final candidate = bundle(
        primary: line(
          id: 'primary',
          expiresAt: preparedAt.add(const Duration(minutes: 10, seconds: 1)),
        ),
      );

      expect(
        warmupBundleCoversExpectedTransition(
          candidate,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          requiredValidity: const Duration(minutes: 10),
        ),
        isTrue,
      );
    });

    test('rejects an expired or exactly-at-threshold primary', () {
      final expired = bundle(
        primary: line(
          id: 'expired',
          expiresAt: preparedAt.add(const Duration(minutes: 1)),
        ),
      );
      final boundary = bundle(
        primary: line(
          id: 'boundary',
          expiresAt: preparedAt.add(const Duration(minutes: 10)),
        ),
      );

      expect(
        warmupBundleCoversExpectedTransition(
          expired,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt.add(const Duration(minutes: 2)),
          requiredValidity: Duration.zero,
        ),
        isFalse,
      );
      expect(
        warmupBundleCoversExpectedTransition(
          boundary,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          requiredValidity: const Duration(minutes: 10),
        ),
        isFalse,
      );
    });

    test('only requires a verified fallback when requested', () {
      final primary = line(
        id: 'primary',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final noFallback = bundle(primary: primary);
      final staleFallback = bundle(
        primary: primary,
        fallbacks: <PlaybackLine>[
          line(
            id: 'fallback-boundary',
            providerId: 'zeluna:fallback',
            expiresAt: preparedAt.add(const Duration(minutes: 10)),
          ),
        ],
      );
      final validFallback = bundle(
        primary: primary,
        fallbacks: <PlaybackLine>[
          line(
            id: 'fallback-valid',
            providerId: 'zeluna:fallback',
            expiresAt: preparedAt.add(const Duration(minutes: 10, seconds: 1)),
            serverVerified: false,
            clientVerified: true,
          ),
        ],
      );

      for (final candidate in <NextEpisodeWarmupBundle>[
        noFallback,
        staleFallback,
      ]) {
        expect(
          warmupBundleCoversExpectedTransition(
            candidate,
            expectedEpisodeIdentity: 'subject:1|episode:2',
            now: preparedAt,
            requiredValidity: const Duration(minutes: 10),
          ),
          isTrue,
        );
        expect(
          warmupBundleCoversExpectedTransition(
            candidate,
            expectedEpisodeIdentity: 'subject:1|episode:2',
            now: preparedAt,
            requiredValidity: const Duration(minutes: 10),
            requireVerifiedFallback: true,
          ),
          isFalse,
        );
      }
      expect(
        warmupBundleCoversExpectedTransition(
          validFallback,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          requiredValidity: const Duration(minutes: 10),
          requireVerifiedFallback: true,
        ),
        isTrue,
      );
    });

    test('rejects a negative required validity', () {
      final candidate = bundle(primary: line(id: 'primary', expiresAt: null));

      expect(
        () => warmupBundleCoversExpectedTransition(
          candidate,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          requiredValidity: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });

    test('rejects a bundle for a different episode identity', () {
      final candidate = bundle(primary: line(id: 'primary', expiresAt: null));

      expect(
        warmupBundleCoversExpectedTransition(
          candidate,
          expectedEpisodeIdentity: 'subject:1|episode:3',
          now: preparedAt,
          requiredValidity: Duration.zero,
        ),
        isFalse,
      );
    });
  });

  group('warmup transition inventory', () {
    test('keeps the primary and at most one valid fallback immutable', () {
      final primary = line(
        id: 'primary',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final fallback = line(
        id: 'fallback',
        providerId: 'zeluna:fallback',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final ignored = line(
        id: 'ignored',
        providerId: 'zeluna:ignored',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final candidate = bundle(
        primary: primary,
        fallbacks: <PlaybackLine>[fallback, ignored],
      );

      final inventory = buildWarmupTransitionInventory(
        candidate,
        expectedEpisodeIdentity: 'subject:1|episode:2',
        now: preparedAt,
        minValidity: const Duration(minutes: 10),
      );

      expect(inventory, orderedEquals([same(primary), same(fallback)]));
      expect(() => inventory.add(ignored), throwsUnsupportedError);
    });

    test('drops a fallback that is exactly at the validity boundary', () {
      final primary = line(
        id: 'primary',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final fallback = line(
        id: 'fallback-boundary',
        providerId: 'zeluna:fallback',
        expiresAt: preparedAt.add(const Duration(minutes: 10)),
      );
      final candidate = bundle(primary: primary, fallbacks: [fallback]);

      expect(
        buildWarmupTransitionInventory(
          candidate,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          minValidity: const Duration(minutes: 10),
        ),
        orderedEquals([same(primary)]),
      );
    });

    test('promotes a valid fallback when the primary is stale', () {
      final primary = line(
        id: 'primary-boundary',
        expiresAt: preparedAt.add(const Duration(minutes: 10)),
      );
      final fallback = line(
        id: 'fallback-valid',
        providerId: 'zeluna:fallback',
        expiresAt: preparedAt.add(const Duration(minutes: 20)),
      );
      final candidate = bundle(primary: primary, fallbacks: [fallback]);

      final inventory = buildWarmupTransitionInventory(
        candidate,
        expectedEpisodeIdentity: 'subject:1|episode:2',
        now: preparedAt,
        minValidity: const Duration(minutes: 10),
      );

      expect(inventory, orderedEquals([same(fallback)]));
      expect(() => inventory.add(primary), throwsUnsupportedError);
    });

    test('accepts a client-verified route without a known expiry', () {
      final primary = line(
        id: 'client-primary',
        expiresAt: null,
        serverVerified: false,
        clientVerified: true,
      );
      final candidate = bundle(primary: primary);

      expect(
        buildWarmupTransitionInventory(
          candidate,
          expectedEpisodeIdentity: 'subject:1|episode:2',
          now: preparedAt,
          minValidity: const Duration(seconds: 30),
        ),
        orderedEquals([same(primary)]),
      );
    });
  });

  group('warmup fallback immediate recovery', () {
    test('accepts only the expected verified and fresh fallback', () {
      final fallback = line(
        id: 'fallback',
        expiresAt: preparedAt.add(const Duration(minutes: 2)),
      );

      expect(
        warmupFallbackReadyForImmediateRecovery(
          fallback,
          expectedLineId: 'fallback',
          now: preparedAt,
          minValidity: const Duration(seconds: 30),
        ),
        isTrue,
      );
      expect(
        warmupFallbackReadyForImmediateRecovery(
          fallback,
          expectedLineId: 'another-line',
          now: preparedAt,
        ),
        isFalse,
      );
    });

    test('rejects an expired, unverified, or missing fallback', () {
      expect(
        warmupFallbackReadyForImmediateRecovery(
          line(id: 'expired', expiresAt: preparedAt),
          expectedLineId: 'expired',
          now: preparedAt,
        ),
        isFalse,
      );
      expect(
        warmupFallbackReadyForImmediateRecovery(
          line(id: 'unverified', expiresAt: null, serverVerified: false),
          expectedLineId: 'unverified',
          now: preparedAt,
        ),
        isFalse,
      );
      expect(
        warmupFallbackReadyForImmediateRecovery(
          null,
          expectedLineId: 'fallback',
          now: preparedAt,
        ),
        isFalse,
      );
    });
  });
}

final class _ManualTimer implements Timer {
  _ManualTimer(this._callback);

  final void Function() _callback;
  var _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }
}
