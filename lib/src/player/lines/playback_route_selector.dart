import 'dart:async';

import '../../domain/anime_models.dart';
import '../../playback/local_route_ranker.dart';
import '../../playback/playback_discovery_controller.dart'
    show probePlaybackLinesProgressively;
import '../../rules/rule_playback_cancellation.dart';
import '../playback_line_display.dart';

/// Interactive entrypoint: return the first locally qualified request without
/// exposing unchecked candidates or waiting for the slowest source. Expanded
/// inventory discovery remains the repository's independent stream.
Future<List<PlaybackLine>> selectFirstReadyPlaybackRoute(
  List<PlaybackLine> candidates, {
  required Future<PlaybackLine> Function(
    PlaybackLine,
    RulePlaybackCancellationToken,
  )
  verify,
  required RulePlaybackCancellationToken parent,
  Duration budget = const Duration(seconds: 12),
  int concurrency = 3,
}) async {
  if (parent.isCancelled) return const [];
  final ranker = LocalRouteRanker.instance;
  final checked = <PlaybackLine>[];
  final work = <PlaybackLine>[];
  final token = RulePlaybackCancellationToken();
  final unlink = parent.register(token.cancel);
  final deadline = Timer(budget, token.cancel);
  Timer? backupDeadline;
  int? best;

  void consider(PlaybackLine line) {
    checked.add(line);
    if (!line.available || (line.url?.isEmpty ?? true)) return;
    final penalty = ranker.autoplayPenalty(line);
    if (best == null || penalty < best!) best = penalty;
    // A last-resort movie mirror must not shorten a cleaner route's budget.
    if (penalty != 0 && !ranker.isLastResort(line)) {
      backupDeadline ??= Timer(LocalRouteRanker.alternativeWait, token.cancel);
    }
  }

  try {
    for (final line in candidates) {
      if (playbackLineNeedsPreDisplayVerification(line)) {
        work.add(line);
      } else {
        consider(line);
      }
    }
    if (best == 0 || work.isEmpty) return ranker.fallbacksLast(checked);
    // Re-evaluate the cutoff as each slot frees up. A better route can
    // retire lower-ranked work without interrupting probes already running.
    final better = ranker
        .fallbacksLast(work)
        .takeWhile(
          (line) => best == null || ranker.autoplayPenalty(line) < best!,
        );
    await for (final line in probePlaybackLinesProgressively(
      better,
      maxConcurrent: concurrency,
      cancellationToken: token,
      reportFailures: false,
      verify: (line) => verify(line, token),
    )) {
      consider(line);
      if (best == 0) break;
    }
    return parent.isCancelled ? const [] : ranker.fallbacksLast(checked);
  } finally {
    deadline.cancel();
    backupDeadline?.cancel();
    unlink();
    token.cancel();
  }
}
