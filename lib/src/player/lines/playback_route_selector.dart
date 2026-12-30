import 'dart:async';

import '../../domain/anime_models.dart';
import '../../playback/anime_route_order.dart';
import '../../playback/local_route_ranker.dart';
import '../../playback/playback_discovery_controller.dart'
    show probePlaybackLinesProgressively;
import '../../playback/reviewed_playback_requests.dart';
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
  AnimeRouteOrder? animeOrder,
  Duration budget = const Duration(seconds: 12),
  int concurrency = 3,
}) async {
  if (parent.isCancelled || animeOrder?.isCurrent == false) return const [];
  final ranker = LocalRouteRanker.instance;
  final checked = <PlaybackLine>[];
  final work = <PlaybackLine>[];
  final token = parent.fork();
  final unlink = parent.register(token.cancel);
  final deadline = Timer(budget, token.cancel);
  Timer? backupDeadline;
  int? best;

  // Eligibility applies even before the first preference has been saved.
  // Reordering itself remains opt-in inside preferReady/prioritizeForProbe.
  List<PlaybackLine> reviewed(List<PlaybackLine> rows) => animeOrder == null
      ? rows
      : ReviewedRequests.view(rows, animeOrder.catalogKey);

  List<PlaybackLine> result() {
    if (parent.isCancelled || animeOrder?.isCurrent == false) return const [];
    final ranked = ranker.fallbacksLast(reviewed(checked));
    if (ranked.length < 2) return ranked;
    final preferred = animeOrder?.preferReady(ranked);
    if (preferred != null) {
      final index = ranked.indexOf(preferred);
      if (index > 0) ranked.insert(0, ranked.removeAt(index));
    }
    return ranked;
  }

  void consider(PlaybackLine line) {
    if (animeOrder != null && line.episodeId != animeOrder.episodeId) return;
    if (!line.available || (line.url?.isEmpty ?? true)) {
      checked.add(line);
      return;
    }
    // Check both cache hits and newly returned probes before publishing
    // even a single row. Manual choices never shorten an automatic probe.
    if (animeOrder != null && !animeOrder.isReady(line)) {
      if (animeOrder.isSelectable(line)) checked.add(line);
      return;
    }
    checked.add(line);
    final penalty = ranker.autoplayPenalty(line);
    if (best == null || penalty < best!) best = penalty;
    // A last-resort movie mirror must not shorten a cleaner route's budget.
    if (penalty != 0 && !ranker.isLastResort(line)) {
      backupDeadline ??= Timer(LocalRouteRanker.alternativeWait, token.cancel);
    }
  }

  try {
    for (final line in reviewed(candidates)) {
      if (playbackLineNeedsPreDisplayVerification(line)) {
        if (animeOrder == null || animeOrder.canProbe(line)) work.add(line);
      } else {
        consider(line);
      }
    }
    if (best == 0 || work.isEmpty) return result();
    // Re-evaluate the cutoff as each slot frees up. A better route can
    // retire lower-ranked work without interrupting probes already running.
    final better = ranker
        .fallbacksLast(animeOrder?.prioritizeForProbe(work) ?? work)
        .takeWhile(
          (line) =>
              animeOrder?.isCurrent != false &&
              (best == null || ranker.autoplayPenalty(line) < best!),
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
    return result();
  } finally {
    deadline.cancel();
    backupDeadline?.cancel();
    unlink();
    token.cancel();
  }
}
