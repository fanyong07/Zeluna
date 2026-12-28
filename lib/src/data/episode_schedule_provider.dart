import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/anime_models.dart';
import '../domain/episode_schedule.dart';

final episodeClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

// One timer per visible catalogue, shared by detail, picker and player.
// Recheck on resume when the OS may have suspended timers or changed zone.
final episodeScheduleProvider = Provider.autoDispose.family((
  Ref ref,
  (AnimeSubject, List<AnimeEpisode>) key,
) {
  final now = ref.watch(episodeClockProvider)();
  final schedule = EpisodeSchedule(key.$1, key.$2, now);
  final next = schedule.next;
  if (next != null) {
    final delay = next.time.difference(now);
    const maxDelay = Duration(days: 24); // Web timers use signed 32-bit ms.
    final timer = Timer(
      delay > maxDelay ? maxDelay : delay,
      ref.invalidateSelf,
    );
    final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
    ref.onDispose(timer.cancel);
    ref.onDispose(lifecycle.dispose);
  }
  return schedule;
});
