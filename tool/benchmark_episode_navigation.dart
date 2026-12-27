// Run with dart run tool/benchmark_episode_navigation.dart.
// Existing player behavior is the control on contiguous, ordered catalogs.
// Compare only identical neighbors. Include construction as a separate cost.
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/episode_matching.dart';

int _sink = 0;

int _timed(int Function() run) {
  final watch = Stopwatch()..start();
  final result = run();
  watch.stop();
  _sink ^= result;
  return watch.elapsedMicroseconds;
}

void main() {
  const calls = 100000;
  for (final size in [24, 200, 1200, 3000]) {
    final rows = List.generate(
      size,
      (index) => AnimeEpisode(
        id: 500 + index,
        subjectId: 7,
        number: index + 1,
        title: '第${index + 1}集',
        airdate: null,
        duration: '24:00',
        description: '',
      ),
    );
    final order = List.generate(127, (i) => rows[(i * 761 + 41) % (size - 1)]);
    final index = EpisodeSequence(rows);
    AnimeEpisode? old(AnimeEpisode current) {
      final i = rows.indexWhere((e) => e.id == current.id);
      return i < 0 || i >= rows.length - 1 ? null : rows[i + 1];
    }

    for (final item in rows) {
      if (!identical(old(item), index.next(item))) {
        throw StateError('neighbor mismatch at ${item.id}');
      }
    }
    // Measure both continuous navigation and repeated UI reads during playback.
    for (final reads in [1, 250]) {
      int lookup(AnimeEpisode? Function(AnimeEpisode) get, int count) {
        var checksum = 0;
        for (var i = 0; i < count ~/ reads; i++) {
          final current = order[i % order.length];
          for (var r = 0; r < reads; r++) {
            checksum += get(current)!.id;
          }
        }
        return checksum;
      }

      final before = <int>[], after = <int>[], build = <int>[];
      for (var r = -2; r < 7; r++) {
        int control() => _timed(() => lookup(old, calls));
        int candidate() => _timed(() => lookup(index.next, calls));
        final a = r.isEven ? control() : candidate();
        final b = r.isEven ? candidate() : control();
        final cost = _timed(() => EpisodeSequence(rows).next(rows.first)!.id);
        if (r < 0) continue;
        before.add(r.isEven ? a : b);
        after.add(r.isEven ? b : a);
        build.add(cost);
      }
      int median(List<int> values) =>
          (values.toList()..sort())[values.length ~/ 2];
      stdout.writeln(
        jsonEncode({
          'episodes': size,
          'calls': calls,
          'reads_per_episode': reads,
          'baseline_us': before,
          'index_us': after,
          'construction_us': build,
          'median_ratio': median(before) / median(after),
          'amortize_calls': median(before) <= median(after)
              ? null
              : median(build) * calls / (median(before) - median(after)),
          'check': _sink,
        }),
      );
    }
  }
}
