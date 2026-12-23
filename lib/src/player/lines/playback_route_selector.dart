import 'dart:async';

import '../../domain/anime_models.dart';
import '../../playback/local_route_ranker.dart';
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
  bool allowBurnedInFallback = false,
}) async {
  final checked = candidates
      .where((l) => !playbackLineNeedsPreDisplayVerification(l))
      .toList();
  bool ready(PlaybackLine l) => l.available && (l.url?.isNotEmpty ?? false);
  if (parent.isCancelled) return const [];
  final ranker = LocalRouteRanker.instance;
  int? best;
  void consider(PlaybackLine line) {
    if (!ready(line)) return;
    final penalty = ranker.autoplayPenalty(line);
    if (best == null || penalty < best!) best = penalty;
  }

  checked.forEach(consider);
  if (best == 0) return ranker.fallbacksLast(checked);
  final work = ranker.fallbacksLast(
    candidates.where(playbackLineNeedsPreDisplayVerification),
  );
  final token = RulePlaybackCancellationToken();
  final unlink = parent.register(token.cancel);
  final stopped = Completer<({int index, PlaybackLine? line})>();
  final unregister = token.register(() {
    if (!stopped.isCompleted) stopped.complete((index: -1, line: null));
  });
  final deadline = Timer(budget, token.cancel);
  Timer? backupDeadline;
  final pending = <int, Future<({int index, PlaybackLine? line})>>{};
  var next = 0;
  void fill() {
    // A captioned mirror is visible for manual use only. Cancelling a
    // slower ordinary peer here can strand the viewer on the warning,
    // even though there is still time left in the original lookup budget.
    if (best != null &&
        checked.any(
          (line) =>
              ready(line) &&
              !ranker.manualOnly(
                line,
                allowBurnedInFallback: allowBurnedInFallback,
              ),
        )) {
      backupDeadline ??= Timer(LocalRouteRanker.alternativeWait, token.cancel);
    }
    while (!token.isCancelled &&
        next < work.length &&
        pending.length < concurrency) {
      if (best != null && ranker.autoplayPenalty(work[next]) >= best!) return;
      final index = next++;
      pending[index] = Future.sync(() => verify(work[index], token)).then(
        (line) => (index: index, line: line),
        onError: (Object _, StackTrace _) => (index: index, line: null),
      );
    }
  }

  try {
    fill();
    while (pending.isNotEmpty && !token.isCancelled) {
      final result = await Future.any([...pending.values, stopped.future]);
      if (result.index < 0 || token.isCancelled) break;
      pending.remove(result.index);
      final line = result.line;
      if (line != null) {
        checked.add(line);
        consider(line);
        if (best == 0) break;
      }
      fill();
    }
    return parent.isCancelled ? const [] : ranker.fallbacksLast(checked);
  } finally {
    deadline.cancel();
    backupDeadline?.cancel();
    unlink();
    unregister();
    token.cancel();
  }
}
