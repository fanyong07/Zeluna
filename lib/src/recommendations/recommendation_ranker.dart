import 'dart:math';

import '../core/identity/stable_identity.dart';
import '../domain/subject_content_type.dart';
import 'recommendation_controller.dart';
import 'recommendation_models.dart';
import 'recommendation_profile.dart';

const recommendationColdStartQuotaPerType = 8;
const recommendationWarmingMinimumPerType = 4;
const recommendationWarmingMaximumPerType = 12;
const recommendationMatureMinimumPerType = 2;
const recommendationMatureMaximumPerType = 16;
const recommendationDefaultTotalSlots = 24;
const recommendationShelfSize = 12;
const recommendationExplorationRatio = 0.12;

class RankedCatalogCandidate {
  const RankedCatalogCandidate({
    required this.candidate,
    required this.score,
    required this.chartScore,
    required this.personalizationScore,
    required this.explorationScore,
    required this.exploration,
    required this.priority,
  });

  final CatalogCandidate candidate;
  final double score;
  final double chartScore;
  final double personalizationScore;
  final double explorationScore;
  final bool exploration;
  final int priority;

  RankedCatalogCandidate copyWith({bool? exploration}) =>
      RankedCatalogCandidate(
        candidate: candidate,
        score: score,
        chartScore: chartScore,
        personalizationScore: personalizationScore,
        explorationScore: explorationScore,
        exploration: exploration ?? this.exploration,
        priority: priority,
      );
}

typedef RecommendationRanks =
    Map<SubjectContentType, List<RankedCatalogCandidate>>;

RecommendationRanks _frozenRanks(RecommendationRanks groups) =>
    Map.unmodifiable({
      for (final e in groups.entries)
        e.key: List<RankedCatalogCandidate>.unmodifiable(e.value),
    });

class RecommendationRankingResult {
  RecommendationRankingResult({
    required RecommendationRanks shelves,
    required RecommendationRanks byType,
    required Map<SubjectContentType, int> quotas,
    required this.mature,
    required this.seed,
  }) : byType = _frozenRanks(byType),
       shelves = _frozenRanks(shelves),
       quotas = immutableMap(quotas);

  final RecommendationRanks shelves;
  final RecommendationRanks byType;
  late final List<RankedCatalogCandidate> ordered = List.unmodifiable(
    byType.values.expand((items) => items),
  );
  int get explorationCount => ordered.where((item) => item.exploration).length;
  final Map<SubjectContentType, int> quotas;
  final bool mature;
  final String seed;

  List<RecommendationServedEvent> servedEvents({
    required DateTime servedAt,
    required String surface,
  }) => ordered
      .map(
        (item) => RecommendationServedEvent.forCandidate(
          candidate: item.candidate,
          servedAt: servedAt,
          surface: surface,
        ),
      )
      .toList(growable: false);
}

String recommendationStableSeed({
  required String? accountId,
  required DateTime date,
  int nonce = 0,
}) {
  final account = accountId?.trim().isNotEmpty == true
      ? accountId!.trim()
      : 'guest';
  final day =
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';
  return stableDigest('recommendation-seed|v2|$account|$day|$nonce');
}

RecommendationRankingResult rankCatalog({
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot snapshot,
  required DateTime now,
  int nonce = 0,
  int totalSlots = recommendationDefaultTotalSlots,
  bool excludeKnownWorks = true,
  Set<String> sessionShownWorkKeys = const {},
  int? chartTurn,
}) {
  if (totalSlots <= 0) {
    throw ArgumentError.value(totalSlots, 'totalSlots', 'Must be positive.');
  }
  final ranking = _Ranking(snapshot, now, nonce, chartTurn);
  final profile = snapshot.profile;
  final order = _order(ranking.seed);
  final series = <String>{};
  // The full catalogue keeps known works accessible. Reuse its scores to
  // pick discovery slots for the home page without season duplicates.
  final shelves = {for (final t in order) t: <RankedCatalogCandidate>[]};
  for (final item in ranking.sorted(
    candidates,
    sessionShownWorkKeys,
    penalizeKnown: excludeKnownWorks,
  )) {
    shelves[item.candidate.contentType]!.add(item);
  }
  final pool = {
    for (final t in order)
      t: shelves[t]!.where((item) {
        final candidate = item.candidate;
        if (excludeKnownWorks &&
            candidate.matchesWorkKey(profile.knownWorkKeys.contains)) {
          return false;
        }
        final key = candidate.franchiseKey;
        return key == null || series.add(key);
      }).toList(),
  };
  final (minCount, maxCount) = switch (profile.stage) {
    RecommendationProfileStage.cold => (
      0,
      max(
        recommendationColdStartQuotaPerType,
        (totalSlots / max(1, pool.values.where((v) => v.isNotEmpty).length))
            .ceil(),
      ),
    ),
    RecommendationProfileStage.warming => (
      recommendationWarmingMinimumPerType,
      recommendationWarmingMaximumPerType,
    ),
    RecommendationProfileStage.mature => (
      recommendationMatureMinimumPerType,
      recommendationMatureMaximumPerType,
    ),
  };
  final quotas = _shares(
    totalSlots,
    {for (final t in order) t: min(maxCount, pool[t]!.length)},
    (t) {
      final weight = profile.contentTypeWeights[t] ?? 0;
      if (weight > 0) return weight;
      return (profile.negativeContentTypeWeights[t] ?? 0) > 0 ? 0.5 : 1.0;
    },
    minimum: minCount,
  );
  final slots = quotas.values.fold(0, (sum, n) => sum + n);
  final discovery = _shares(
    max(1, (slots * recommendationExplorationRatio).round()),
    quotas,
    (t) => quotas[t]!.toDouble(),
  );
  final byType = {
    for (final t in order)
      t: _batch(
        pool[t]!,
        quotas[t]!,
        discovery[t]!,
        chartTurn == null ? nonce : 0,
        sessionShownWorkKeys,
      ),
  };
  return RecommendationRankingResult(
    shelves: shelves,
    byType: byType,
    quotas: quotas,
    mature: profile.isMature,
    seed: ranking.seed,
  );
}

// Use one bounded allocation for both category seats and discovery seats.
Map<SubjectContentType, int> _shares(
  int slots,
  Map<SubjectContentType, int> limits,
  double Function(SubjectContentType) weight, {
  int minimum = 0,
}) {
  final active = limits.keys.where((key) => limits[key]! > 0).toList();
  final floor = min(minimum, slots ~/ max(1, active.length));
  final fill = {for (final key in limits.keys) key: min(floor, limits[key]!)};
  for (
    var left = slots - fill.values.fold(0, (n, v) => n + v);
    left > 0;
    left--
  ) {
    active.removeWhere((key) => fill[key] == limits[key]);
    if (active.isEmpty) break;
    double priority(SubjectContentType t) => weight(t) / (fill[t]! + 1);
    final next = active.reduce((a, b) => priority(a) >= priority(b) ? a : b);
    fill[next] = fill[next]! + 1;
  }
  return fill;
}

List<RankedCatalogCandidate> rankAllCandidates({
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot snapshot,
  required DateTime now,
  int nonce = 0,
  bool excludeKnownWorks = false,
  Set<String> sessionShownWorkKeys = const {},
  int? chartTurn,
}) {
  final rows = _Ranking(
    snapshot,
    now,
    nonce,
    chartTurn,
  ).sorted(candidates, sessionShownWorkKeys, excludeKnown: excludeKnownWorks);
  return _markExplorationCount(
    rows,
    max(1, (rows.length * recommendationExplorationRatio).round()),
  );
}

List<RankedCatalogCandidate> rankCatalogForType({
  required SubjectContentType type,
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot snapshot,
  required DateTime now,
  int nonce = 0,
  bool excludeKnownWorks = false,
  Set<String> sessionShownWorkKeys = const {},
  int? chartTurn,
}) => rankAllCandidates(
  candidates: candidates.where((item) => item.contentType == type),
  snapshot: snapshot,
  now: now,
  nonce: nonce,
  excludeKnownWorks: excludeKnownWorks,
  sessionShownWorkKeys: sessionShownWorkKeys,
  chartTurn: chartTurn,
);

List<SubjectContentType> _order(String seed) {
  const types = SubjectContentType.values;
  final offset = seed.codeUnits.fold(0, (n, v) => n + v) % types.length;
  return [...types.skip(offset), ...types.take(offset)];
}

List<CatalogCandidate> interleaveRecommendationCandidates(
  Map<SubjectContentType, List<CatalogCandidate>> sourceQueues, {
  required String seed,
}) {
  final order = _order(seed);
  final queues = {
    for (final t in order) t: [...?sourceQueues[t]],
  };
  final result = <CatalogCandidate>[];
  String? last;
  while (true) {
    final available = order.where((t) => queues[t]!.isNotEmpty).toList();
    if (available.isEmpty) return result;
    if (available.length > 1) available.remove(result.lastOrNull?.contentType);
    available.sort((a, b) => queues[b]!.length.compareTo(queues[a]!.length));
    var type = available.first;
    var index = 0;
    if (last != null) {
      for (final t in available) {
        final next = queues[t]!.indexWhere((x) => _primaryCategory(x) != last);
        if (next >= 0) {
          type = t;
          index = next;
          break;
        }
      }
    }
    final item = queues[type]!.removeAt(index);
    last = _primaryCategory(item);
    result.add(item);
  }
}

String? _primaryCategory(CatalogCandidate candidate) {
  for (final category in candidate.subject.categories) {
    final normalized = normalizeRecommendationFeature(category.name);
    if (normalized.isNotEmpty &&
        !isGenericRecommendationFeature('category:$normalized')) {
      return normalized;
    }
  }
  return null;
}

// Keep discovery inside the same quality and availability band.
List<RankedCatalogCandidate> _batch(
  List<RankedCatalogCandidate> pool,
  int count,
  int discover,
  int nonce,
  Set<String> shown,
) {
  if (count == 0) return const [];
  if (shown.isEmpty &&
      nonce > 0 &&
      pool.length > count &&
      pool.first.priority == pool.last.priority) {
    final start =
        nonce * count * (pool.length >= 4 * count ? 2 : 1) % pool.length;
    pool = [...pool.skip(start), ...pool.take(start)];
  }
  // Share the first ranks between the landing page and the category.
  // Stop at a quality boundary and never bring back a seen item to fill it.
  final top = pool.take(count).toList();
  if (top.length == count &&
      pool.length >= 2 * count &&
      pool[2 * count - 1].priority == top.first.priority) {
    for (var i = 1; i < count; i++) {
      top[i] = pool[2 * i];
    }
  }
  return _markExplorationCount(top, discover);
}

final class _Ranking {
  _Ranking(RecommendationSnapshot snapshot, this.now, int nonce, this.chartTurn)
    : profile = snapshot.profile,
      seed = recommendationStableSeed(
        accountId: snapshot.accountId,
        date: now,
        nonce: nonce,
      );

  final int? chartTurn;
  final String seed;
  final RecommendationProfile profile;
  final DateTime now;

  List<RankedCatalogCandidate> sorted(
    Iterable<CatalogCandidate> source,
    Set<String> shown, {
    bool excludeKnown = false,
    bool penalizeKnown = true,
  }) {
    final order = <RankedCatalogCandidate>[];
    for (final c in mergedCatalogCandidates(source, includeUntitled: true)) {
      if (profile.blockedUntil.isNotEmpty &&
          c.matchesWorkKey((key) => profile.isBlocked(key, now))) {
        continue;
      }
      final known =
          profile.knownWorkKeys.isNotEmpty &&
          c.matchesWorkKey(profile.knownWorkKeys.contains);
      if (excludeKnown && known) continue;
      final s = c.subject;
      final votes = s.ratingTotal ?? 0;
      final rating = s.ratingScore ?? 0;
      final dated = DateTime.tryParse(s.date ?? '');
      final available = dated == null || !dated.isAfter(now);
      final reliable = c.hasEstablishedRating;
      final recent = dated != null && now.difference(dated).inDays < 366;
      final promising = votes >= 40 && rating >= 7.8;
      final grade = !available
          ? 4
          : s.coverUrl?.isNotEmpty != true
          ? 3
          : reliable || recent && promising
          ? 0
          : promising
          ? 1
          : 2;
      final priority = grade * 2 + (c.matchesWorkKey(shown.contains) ? 1 : 0);
      order.add(score(c, known && penalizeKnown, priority));
    }
    order.sort((a, b) {
      final group = a.priority.compareTo(b.priority);
      if (group != 0) return group;
      final byScore = b.score.compareTo(a.score);
      return byScore != 0
          ? byScore
          : a.candidate.workKey.compareTo(b.candidate.workKey);
    });
    return order;
  }

  RankedCatalogCandidate score(
    CatalogCandidate candidate,
    bool known,
    int priority,
  ) {
    final stage = profile.stage;
    final raw = candidate.evidence.chartScore;
    final rating = candidate.subject.ratingScore;
    final votes = max(0, candidate.subject.ratingTotal ?? 0);
    // Shrink tiny vote samples towards a common prior. Discovery pages may have
    // no chart position, so an unlisted work must not start at a score of zero.
    final confidence = votes / (votes + 100);
    final chart = rating != null && rating.isFinite && rating > 0
        ? (0.35 + confidence * (rating.clamp(0, 10) - 7) * 0.32).clamp(0.0, 1.0)
        : raw;
    final taste = stage == RecommendationProfileStage.cold
        ? 0.0
        : profile.personalizationScore(candidate);
    final discovery = candidate.sampledOn != null && priority < 2;
    final explore = discovery ? 1.0 : chart * 0.8;
    final blend = switch (stage) {
      RecommendationProfileStage.cold => chart * 0.85 + explore * 0.15,
      RecommendationProfileStage.warming =>
        chart * 0.60 + taste * 0.28 + explore * 0.12,
      RecommendationProfileStage.mature =>
        chart * 0.38 + taste * 0.50 + explore * 0.12,
    };
    final penalty = profile.servedCounts.isEmpty
        ? 1.0
        : min(
            profile.servedPenalty(candidate.workKey, now),
            profile.servedPenalty(candidate.subjectWorkKey, now),
          );
    final turn = chartTurn;
    // With tracking off, distribute established chart works over a week.
    // No browsing history or persistent IDs are needed for this schedule.
    final tie = _stableUnit(
      '${turn == null ? seed : turn ~/ 7}|${candidate.workKey}',
    );
    final cadence = turn == null
        ? 1.0
        : 1 - ((tie * 7).floor() - 3 * turn) % 7 / 7;
    return RankedCatalogCandidate(
      candidate: candidate,
      score: blend * penalty * cadence * (known ? 0.35 : 1) + tie * 1e-9,
      chartScore: chart,
      personalizationScore: taste,
      explorationScore: explore,
      exploration: false,
      priority: priority,
    );
  }
}

/// Promote contrasting genres only from nearby, comparably strong works.
void diversifyShelf(List<RankedCatalogCandidate> order) {
  final genres = <String>{};
  final series = <String>{};
  for (var i = 0; i < min(order.length, recommendationShelfSize); i++) {
    for (var j = i; j < order.length; j++) {
      final option = order[j];
      if (option.score < order[i].score * 0.85) break;
      if (series.contains(option.candidate.franchiseKey) ||
          genres.contains(_primaryCategory(option.candidate))) {
        continue;
      }
      if (j != i) order.insert(i, order.removeAt(j));
      break;
    }
    final c = order[i].candidate;
    if (_primaryCategory(c) case final genre?) genres.add(genre);
    if (c.franchiseKey case final key?) series.add(key);
  }
}

List<RankedCatalogCandidate> _markExplorationCount(
  List<RankedCatalogCandidate> ranked,
  int count,
) {
  if (ranked.isEmpty || count <= 0) return ranked;
  // The discovery score participates in the ranking itself. Identify the
  // strongest such picks without sorting or copying the whole result twice.
  final best = [...ranked]
    ..sort((a, b) => b.explorationScore.compareTo(a.explorationScore));
  final picks = best.take(count).toSet();
  return [
    for (final r in ranked)
      picks.contains(r) ? r.copyWith(exploration: true) : r,
  ];
}

double _stableUnit(String input) {
  final prefix = stableDigest(input).substring(0, 13);
  final value = int.parse(prefix, radix: 16);
  return value / 0xFFFFFFFFFFFFF;
}
