import 'dart:math';

import '../core/identity/stable_identity.dart';
import '../domain/subject_content_type.dart';
import 'canonical_work_key.dart';
import 'recommendation_controller.dart';
import 'recommendation_models.dart';
import 'recommendation_profile.dart';

const recommendationColdStartQuotaPerType = 8;
const recommendationWarmingMinimumPerType = 4;
const recommendationWarmingMaximumPerType = 12;
const recommendationMatureMinimumPerType = 2;
const recommendationMatureMaximumPerType = 16;
const recommendationDefaultTotalSlots = 24;
const recommendationExplorationRatio = 0.12;

class RankedCatalogCandidate {
  const RankedCatalogCandidate({
    required this.candidate,
    required this.score,
    required this.chartScore,
    required this.personalizationScore,
    required this.explorationScore,
    required this.exploration,
  });

  final CatalogCandidate candidate;
  final double score;
  final double chartScore;
  final double personalizationScore;
  final double explorationScore;
  final bool exploration;

  RankedCatalogCandidate copyWith({bool? exploration}) =>
      RankedCatalogCandidate(
        candidate: candidate,
        score: score,
        chartScore: chartScore,
        personalizationScore: personalizationScore,
        explorationScore: explorationScore,
        exploration: exploration ?? this.exploration,
      );
}

class RecommendationRankingResult {
  RecommendationRankingResult({
    required Map<SubjectContentType, List<RankedCatalogCandidate>> byType,
    required List<RankedCatalogCandidate> ordered,
    required Map<SubjectContentType, int> quotas,
    required this.explorationCount,
    required this.mature,
    required this.seed,
  }) : byType = immutableMap(<SubjectContentType, List<RankedCatalogCandidate>>{
         for (final entry in byType.entries)
           entry.key: List<RankedCatalogCandidate>.unmodifiable(entry.value),
       }),
       ordered = List<RankedCatalogCandidate>.unmodifiable(ordered),
       quotas = immutableMap(quotas);

  final Map<SubjectContentType, List<RankedCatalogCandidate>> byType;
  final List<RankedCatalogCandidate> ordered;
  final Map<SubjectContentType, int> quotas;
  final int explorationCount;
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
  Set<String> sessionShownWorkKeys = const <String>{},
}) {
  if (totalSlots <= 0) {
    throw ArgumentError.value(totalSlots, 'totalSlots', 'Must be positive.');
  }
  final profile = snapshot.profile;
  final seed = recommendationStableSeed(
    accountId: snapshot.accountId,
    date: now,
    nonce: nonce,
  );
  final unique = _eligibleCandidates(
    candidates,
    profile,
    now,
    excludeKnownWorks: excludeKnownWorks,
  );
  final featureIdf = _computeFeatureIdf(unique);
  // Candidates are unique by work key for this batch. The same franchise
  // governs both sibling replacement and exclusion across content types.
  final franchises = {
    for (final item in unique)
      item.workKey: canonicalFranchiseKey(item.subject),
  };

  final scoredByType = <SubjectContentType, List<RankedCatalogCandidate>>{};
  for (final type in SubjectContentType.values) {
    final typeItems = unique
        .where((item) => item.contentType == type)
        .toList(growable: false);
    final smoothedCharts = _smoothedChartScores(typeItems);
    final scored =
        typeItems
            .map(
              (candidate) => _scoreCandidate(
                candidate,
                profile: profile,
                now: now,
                stage: profile.stage,
                seed: seed,
                featureIdf: featureIdf,
                effectiveChartScore: smoothedCharts[candidate.workKey],
              ),
            )
            .toList(growable: false)
          ..sort((a, b) => _compareRanked(a, b, seed));
    scoredByType[type] = _collapseByFranchise(
      scored,
      franchises: franchises,
      sessionShownWorkKeys: sessionShownWorkKeys,
    );
  }

  final available = <SubjectContentType, int>{
    for (final type in SubjectContentType.values)
      type: scoredByType[type]!.length,
  };
  final targetQuotas = switch (profile.stage) {
    RecommendationProfileStage.cold => _coldStartQuotas(
      available,
      totalSlots: totalSlots,
      seed: seed,
    ),
    RecommendationProfileStage.warming => _personalizedQuotas(
      profile.contentTypeWeights,
      available,
      totalSlots: totalSlots,
      minPerType: recommendationWarmingMinimumPerType,
      maxPerType: recommendationWarmingMaximumPerType,
      negativePreference: profile.negativeContentTypeWeights,
    ),
    RecommendationProfileStage.mature => _personalizedQuotas(
      profile.contentTypeWeights,
      available,
      totalSlots: totalSlots,
      minPerType: recommendationMatureMinimumPerType,
      maxPerType: recommendationMatureMaximumPerType,
      negativePreference: profile.negativeContentTypeWeights,
    ),
  };

  final quotaTotal = targetQuotas.values.fold<int>(0, (a, b) => a + b);
  final totalExplorationTarget = quotaTotal > 0
      ? max(1, (quotaTotal * recommendationExplorationRatio).round())
      : 0;
  final explorationByType = _allocateExplorationSlots(
    targetQuotas,
    totalExplorationTarget,
    seed: seed,
  );

  final byType = <SubjectContentType, List<RankedCatalogCandidate>>{};
  final usedFranchises = <String>{};
  for (final type in SubjectContentType.values) {
    final quota = targetQuotas[type] ?? 0;
    final pool = scoredByType[type]!
        .where((item) {
          final franchise = franchises[item.candidate.workKey];
          return franchise == null || !usedFranchises.contains(franchise);
        })
        .toList(growable: false);
    final selected = _selectTypeBatch(
      pool,
      quota: quota,
      explorationQuota: explorationByType[type] ?? 0,
      nonce: nonce,
      sessionShownWorkKeys: sessionShownWorkKeys,
    );
    for (final item in selected) {
      final franchise = franchises[item.candidate.workKey];
      if (franchise != null) usedFranchises.add(franchise);
    }
    byType[type] = selected;
  }

  final ordered = <RankedCatalogCandidate>[
    for (final type in SubjectContentType.values) ...byType[type]!,
  ];
  final actualQuotas = <SubjectContentType, int>{
    for (final type in SubjectContentType.values) type: byType[type]!.length,
  };
  return RecommendationRankingResult(
    byType: byType,
    ordered: ordered,
    quotas: actualQuotas,
    explorationCount: ordered.where((item) => item.exploration).length,
    mature: profile.isMature,
    seed: seed,
  );
}

/// Re-ranks every eligible candidate without applying homepage quotas.
/// Category pages can use this API and preserve their complete result set.
List<RankedCatalogCandidate> rankAllCandidates({
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot snapshot,
  required DateTime now,
  int nonce = 0,
  bool excludeKnownWorks = false,
}) {
  final profile = snapshot.profile;
  final seed = recommendationStableSeed(
    accountId: snapshot.accountId,
    date: now,
    nonce: nonce,
  );
  final eligible = _eligibleCandidates(
    candidates,
    profile,
    now,
    excludeKnownWorks: excludeKnownWorks,
  );
  final featureIdf = _computeFeatureIdf(eligible);
  final smoothedCharts = _smoothedChartScores(eligible);
  final ranked =
      eligible
          .map(
            (candidate) => _scoreCandidate(
              candidate,
              profile: profile,
              now: now,
              stage: profile.stage,
              seed: seed,
              featureIdf: featureIdf,
              effectiveChartScore: smoothedCharts[candidate.workKey],
              knownWorkPenalty:
                  !excludeKnownWorks &&
                      candidate.matchesWorkKey(profile.knownWorkKeys.contains)
                  ? 0.35
                  : 1.0,
            ),
          )
          .toList(growable: false)
        ..sort((a, b) => _compareRanked(a, b, seed));
  return _markExploration(ranked);
}

/// Full-list convenience API for a single anime/series/movie category.
List<RankedCatalogCandidate> rankCatalogForType({
  required SubjectContentType type,
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot snapshot,
  required DateTime now,
  int nonce = 0,
  bool excludeKnownWorks = false,
}) => rankAllCandidates(
  candidates: candidates.where((item) => item.contentType == type),
  snapshot: snapshot,
  now: now,
  nonce: nonce,
  excludeKnownWorks: excludeKnownWorks,
);

/// Interleaves already ranked queues while avoiding adjacent type and genre
/// repetition whenever another candidate is available.
List<CatalogCandidate> interleaveRecommendationCandidates(
  Map<SubjectContentType, List<CatalogCandidate>> sourceQueues, {
  required String seed,
}) {
  final queues = <SubjectContentType, List<CatalogCandidate>>{
    for (final type in SubjectContentType.values)
      type: List<CatalogCandidate>.of(sourceQueues[type] ?? const []),
  };
  final types = SubjectContentType.values.toList(growable: false);
  final offset =
      seed.codeUnits.fold<int>(0, (sum, value) => sum + value) % types.length;
  final order = <SubjectContentType>[
    ...types.skip(offset),
    ...types.take(offset),
  ];
  final result = <CatalogCandidate>[];
  SubjectContentType? previousType;
  String? previousCategory;
  while (queues.values.any((items) => items.isNotEmpty)) {
    final available = order
        .where((type) => queues[type]!.isNotEmpty)
        .toList(growable: false);
    if (available.isEmpty) break;
    var eligible = available.length > 1
        ? available.where((type) => type != previousType).toList()
        : available;
    if (eligible.isEmpty) eligible = available;
    // Drain longer queues first to avoid exhausting two types prematurely.
    eligible.sort((a, b) {
      final byLength = queues[b]!.length.compareTo(queues[a]!.length);
      return byLength != 0
          ? byLength
          : order.indexOf(a).compareTo(order.indexOf(b));
    });
    var chosenType = eligible.first;
    var chosenIndex = 0;
    if (previousCategory != null) {
      var foundAlternative = false;
      for (final type in eligible) {
        final queue = queues[type]!;
        for (var index = 0; index < queue.length; index++) {
          if (_primaryCategory(queue[index]) == previousCategory) continue;
          chosenType = type;
          chosenIndex = index;
          foundAlternative = true;
          break;
        }
        if (foundAlternative) break;
      }
    }
    final candidate = queues[chosenType]!.removeAt(chosenIndex);
    result.add(candidate);
    previousType = chosenType;
    previousCategory = _primaryCategory(candidate);
  }
  return result;
}

String? _primaryCategory(CatalogCandidate candidate) {
  for (final category in candidate.subject.categories) {
    final normalized = normalizeRecommendationFeature(category.name);
    if (normalized.isNotEmpty) return normalized;
  }
  return null;
}

List<CatalogCandidate> _eligibleCandidates(
  Iterable<CatalogCandidate> candidates,
  RecommendationProfile profile,
  DateTime now, {
  required bool excludeKnownWorks,
}) {
  final unique = <String, CatalogCandidate>{};
  for (final candidate in candidates) {
    if (candidate.workKey.trim().isEmpty) continue;
    final current = unique[candidate.workKey];
    unique[candidate.workKey] = current == null
        ? candidate
        : current.merge(candidate);
  }
  return unique.values
      .where((candidate) {
        if (profile.blockedUntil.isNotEmpty &&
            candidate.matchesWorkKey((key) => profile.isBlocked(key, now))) {
          return false;
        }
        return !excludeKnownWorks ||
            profile.knownWorkKeys.isEmpty ||
            !candidate.matchesWorkKey(profile.knownWorkKeys.contains);
      })
      .toList(growable: false);
}

Map<String, double> _computeFeatureIdf(List<CatalogCandidate> candidates) {
  final count = candidates.length;
  if (count < 4) return const <String, double>{};
  final docFreq = <String, int>{};
  for (final candidate in candidates) {
    for (final feature in candidate.features) {
      docFreq.update(feature, (value) => value + 1, ifAbsent: () => 1);
    }
  }
  final denominator = log(count + 1);
  if (denominator <= 0) return const <String, double>{};
  return <String, double>{
    for (final entry in docFreq.entries)
      entry.key:
          ((log((count + 1) / (entry.value + 1)) / denominator) * 1.45 + 0.35)
              .clamp(0.25, 1.80),
  };
}

/// Blends raw `chartScore` with within-pool chart rank percentile when the
/// pool has a steep popularity cliff (as in Bangumi/TMDB feeds) so high-quality
/// rank #15–#60 works are not drowned out by a few 1.0 outliers.
Map<String, double> _smoothedChartScores(List<CatalogCandidate> candidates) {
  if (candidates.length < 4) return const <String, double>{};
  var minChart = double.infinity;
  var maxChart = double.negativeInfinity;
  for (final item in candidates) {
    final score = item.evidence.chartScore;
    if (score < minChart) minChart = score;
    if (score > maxChart) maxChart = score;
  }
  if (!minChart.isFinite || !maxChart.isFinite || maxChart - minChart <= 0.05) {
    return const <String, double>{};
  }
  final ordered = candidates.toList(growable: false)
    ..sort((a, b) {
      final byChart = b.evidence.chartScore.compareTo(a.evidence.chartScore);
      return byChart != 0 ? byChart : a.workKey.compareTo(b.workKey);
    });
  final denom = max(1, ordered.length - 1);
  return <String, double>{
    for (var index = 0; index < ordered.length; index++)
      ordered[index].workKey:
          (ordered[index].evidence.chartScore * 0.50 +
                  (1.0 - index / denom) * 0.50)
              .clamp(0.0, 1.0),
  };
}

/// Keeps at most one representative per franchise in homepage batches. When
/// rotating within a session, prefers an unseen entry from that franchise so
/// sequels do not both appear on the same screen.
List<RankedCatalogCandidate> _collapseByFranchise(
  List<RankedCatalogCandidate> sorted, {
  required Map<String, String?> franchises,
  required Set<String> sessionShownWorkKeys,
}) {
  if (sorted.length <= 1) return sorted;
  final kept = <RankedCatalogCandidate>[];
  final franchiseIndex = <String, int>{};
  for (final item in sorted) {
    final franchise = franchises[item.candidate.workKey];
    if (franchise == null) {
      kept.add(item);
      continue;
    }
    final existingIdx = franchiseIndex[franchise];
    if (existingIdx == null) {
      franchiseIndex[franchise] = kept.length;
      kept.add(item);
      continue;
    }
    final existing = kept[existingIdx];
    final existingShown = existing.candidate.matchesWorkKey(
      sessionShownWorkKeys.contains,
    );
    final candidateShown = item.candidate.matchesWorkKey(
      sessionShownWorkKeys.contains,
    );
    if (existingShown && !candidateShown) {
      kept[existingIdx] = item;
    }
  }
  return kept;
}

/// Selects [quota] works for one content type with genuine rotation and real
/// mid-pool exploration injection.
List<RankedCatalogCandidate> _selectTypeBatch(
  List<RankedCatalogCandidate> sortedPool, {
  required int quota,
  required int explorationQuota,
  required int nonce,
  required Set<String> sessionShownWorkKeys,
}) {
  if (quota <= 0 || sortedPool.isEmpty) return const [];
  final effectiveQuota = min(quota, sortedPool.length);

  // Build the active rotation order:
  // 1) If the caller tracks works already shown in this session ("换一批"),
  //    prioritize unseen works first so each rotation yields a fresh batch.
  // 2) Otherwise, when nonce > 0, slide deterministically through the top
  //    relevance window so stateless nonce increments still surface mostly new
  //    works even when chart scores drop steeply.
  late final List<RankedCatalogCandidate> activePool;
  if (sessionShownWorkKeys.isNotEmpty) {
    final unseen = <RankedCatalogCandidate>[];
    final seen = <RankedCatalogCandidate>[];
    for (final item in sortedPool) {
      final shown = item.candidate.matchesWorkKey(
        sessionShownWorkKeys.contains,
      );
      (shown ? seen : unseen).add(item);
    }
    // Exploration may replace a fresh title only with another fresh title.
    if (unseen.length < effectiveQuota) {
      return _markExplorationCount([
        ...unseen,
        ...seen.take(effectiveQuota - unseen.length),
      ], explorationQuota);
    }
    activePool = unseen;
  } else if (nonce > 0 && sortedPool.length > effectiveQuota) {
    final windowSize = min(sortedPool.length, max(effectiveQuota * 4, 40));
    final window = sortedPool.take(windowSize).toList(growable: false);
    final stride = max(1, effectiveQuota);
    final offset = (nonce * stride) % windowSize;
    activePool = <RankedCatalogCandidate>[
      ...window.skip(offset),
      ...window.take(offset),
      ...sortedPool.skip(windowSize),
    ];
  } else {
    activePool = sortedPool;
  }

  final effectiveExploration = min(explorationQuota, effectiveQuota);
  if (effectiveExploration <= 0) {
    return activePool.take(effectiveQuota).toList(growable: false);
  }

  final exploitCount = max(0, effectiveQuota - effectiveExploration);
  final exploit = activePool.take(exploitCount).toList(growable: true);
  final remainder = activePool.skip(exploitCount).toList(growable: false);

  if (remainder.isEmpty) {
    return _markExplorationCount(exploit, effectiveExploration);
  }

  // Quality & relevance floor for exploration injection: draw from the upper
  // mid-pool whose score and taste affinity stay close to the exploitation
  // boundary so exploration feels serendipitous without leaking off-taste items.
  final exploreWindowLength = min(
    remainder.length,
    max(effectiveQuota * 3, (remainder.length * 0.65).ceil()),
  );
  final windowRemainder = remainder
      .take(exploreWindowLength)
      .toList(growable: false);
  final boundary = windowRemainder.first;
  final scoreFloor = boundary.score * 0.85;
  final tasteFloor = boundary.personalizationScore > 0.30
      ? boundary.personalizationScore * 0.55
      : 0.0;
  final highRelevanceSlice = windowRemainder
      .where(
        (item) =>
            item.score >= scoreFloor && item.personalizationScore >= tasteFloor,
      )
      .toList(growable: false);
  final candidateSlice = highRelevanceSlice.length >= effectiveExploration
      ? highRelevanceSlice
      : windowRemainder;
  final exploitCategories = <String>{
    for (final item in exploit)
      if (_primaryCategory(item.candidate) != null)
        _primaryCategory(item.candidate)!,
  };
  final explorationCandidates = candidateSlice.toList(growable: false)
    ..sort((a, b) {
      final aNovel =
          _primaryCategory(a.candidate) != null &&
              !exploitCategories.contains(_primaryCategory(a.candidate))
          ? 0.12
          : 0.0;
      final bNovel =
          _primaryCategory(b.candidate) != null &&
              !exploitCategories.contains(_primaryCategory(b.candidate))
          ? 0.12
          : 0.0;
      final byExplore = (b.explorationScore + bNovel).compareTo(
        a.explorationScore + aNovel,
      );
      if (byExplore != 0) return byExplore;
      return a.candidate.workKey.compareTo(b.candidate.workKey);
    });
  final injected = explorationCandidates
      .take(effectiveExploration)
      .map((item) => item.copyWith(exploration: true))
      .toList(growable: false);
  return <RankedCatalogCandidate>[...exploit, ...injected];
}

Map<SubjectContentType, int> _allocateExplorationSlots(
  Map<SubjectContentType, int> quotas,
  int totalExploration, {
  required String seed,
}) {
  final result = <SubjectContentType, int>{
    for (final type in SubjectContentType.values) type: 0,
  };
  if (totalExploration <= 0) return result;
  final nonEmpty = SubjectContentType.values
      .where((type) => (quotas[type] ?? 0) > 0)
      .toList(growable: false);
  if (nonEmpty.isEmpty) return result;
  final offset =
      seed.codeUnits.fold<int>(0, (sum, value) => sum + value) %
      nonEmpty.length;
  final order = <SubjectContentType>[
    ...nonEmpty.skip(offset),
    ...nonEmpty.take(offset),
  ]..sort((a, b) => (quotas[b] ?? 0).compareTo(quotas[a] ?? 0));

  var remaining = totalExploration;
  var cursor = 0;
  while (remaining > 0) {
    var allocated = false;
    for (var step = 0; step < order.length && remaining > 0; step++) {
      final type = order[(cursor + step) % order.length];
      final cap = max(1, (quotas[type]! * 0.25).floor());
      if (result[type]! < min(cap, quotas[type]!)) {
        result[type] = result[type]! + 1;
        remaining--;
        allocated = true;
      }
    }
    cursor++;
    if (!allocated) break;
  }
  return result;
}

RankedCatalogCandidate _scoreCandidate(
  CatalogCandidate candidate, {
  required RecommendationProfile profile,
  required DateTime now,
  required RecommendationProfileStage stage,
  required String seed,
  Map<String, double>? featureIdf,
  double? effectiveChartScore,
  double knownWorkPenalty = 1.0,
}) {
  final rawChartScore = candidate.evidence.chartScore;
  final chartScore = effectiveChartScore ?? rawChartScore;
  final personalizationScore = stage == RecommendationProfileStage.cold
      ? 0.0
      : profile.personalizationScore(candidate, featureIdf: featureIdf);
  final explorationScore = _stableUnit(
    '$seed|exploration-score|${candidate.workKey}',
  );
  final blend = switch (stage) {
    RecommendationProfileStage.cold =>
      chartScore * 0.85 + explorationScore * 0.15,
    RecommendationProfileStage.warming =>
      chartScore * 0.60 + personalizationScore * 0.28 + explorationScore * 0.12,
    RecommendationProfileStage.mature =>
      chartScore * 0.38 + personalizationScore * 0.50 + explorationScore * 0.12,
  };
  final servedPenalty = profile.servedCounts.isEmpty
      ? 1.0
      : min(
          profile.servedPenalty(candidate.workKey, now),
          profile.servedPenalty(candidate.subjectWorkKey, now),
        );
  final tieBreaker = _stableUnit('$seed|rank|${candidate.workKey}') * 1e-9;
  return RankedCatalogCandidate(
    candidate: candidate,
    score: blend * servedPenalty * knownWorkPenalty + tieBreaker,
    chartScore: rawChartScore,
    personalizationScore: personalizationScore,
    explorationScore: explorationScore,
    exploration: false,
  );
}

Map<SubjectContentType, int> _coldStartQuotas(
  Map<SubjectContentType, int> available, {
  required int totalSlots,
  required String seed,
}) {
  final typeCount = SubjectContentType.values.length;
  final basePerType = min(
    recommendationColdStartQuotaPerType,
    totalSlots ~/ typeCount,
  );
  final maxPerType = max(
    recommendationColdStartQuotaPerType,
    (totalSlots / typeCount).ceil(),
  );
  final quotas = <SubjectContentType, int>{
    for (final type in SubjectContentType.values)
      type: min(basePerType, available[type] ?? 0),
  };
  final types = SubjectContentType.values.toList(growable: false);
  final offset =
      seed.codeUnits.fold<int>(0, (sum, value) => sum + value) % types.length;
  final order = <SubjectContentType>[
    ...types.skip(offset),
    ...types.take(offset),
  ];
  var remaining = totalSlots - quotas.values.fold<int>(0, (a, b) => a + b);
  while (remaining > 0) {
    var allocated = false;
    for (final type in order) {
      if (remaining <= 0) break;
      final cap = min(maxPerType, available[type] ?? 0);
      if (quotas[type]! < cap) {
        quotas[type] = quotas[type]! + 1;
        remaining--;
        allocated = true;
      }
    }
    if (!allocated) break;
  }
  return quotas;
}

Map<SubjectContentType, int> _personalizedQuotas(
  Map<SubjectContentType, double> preference,
  Map<SubjectContentType, int> available, {
  required int totalSlots,
  required int minPerType,
  required int maxPerType,
  Map<SubjectContentType, double> negativePreference = const {},
}) {
  final activeTypes = available.values.where((count) => count > 0).length;
  final floor = min(minPerType, totalSlots ~/ max(1, activeTypes));
  final quotas = <SubjectContentType, int>{
    for (final type in SubjectContentType.values)
      type: min(floor, available[type] ?? 0),
  };
  final target = min(
    totalSlots,
    SubjectContentType.values.fold<int>(
      0,
      (sum, type) => sum + min(maxPerType, available[type] ?? 0),
    ),
  );
  while (quotas.values.fold<int>(0, (a, b) => a + b) < target) {
    SubjectContentType? best;
    var bestPriority = -1.0;
    for (final type in SubjectContentType.values) {
      final quota = quotas[type] ?? 0;
      final cap = min(maxPerType, available[type] ?? 0);
      if (quota >= cap) continue;
      final rawPreference = preference[type] ?? 0;
      final neg = negativePreference[type] ?? 0;
      final effectivePreference = rawPreference > 0
          ? rawPreference
          : (neg > 0 ? 0.5 : 1.0);
      final priority = effectivePreference / (quota + 1);
      if (priority > bestPriority) {
        best = type;
        bestPriority = priority;
      }
    }
    if (best == null) break;
    quotas[best] = (quotas[best] ?? 0) + 1;
  }
  return quotas;
}

int _compareRanked(
  RankedCatalogCandidate first,
  RankedCatalogCandidate second,
  String seed,
) {
  final byScore = second.score.compareTo(first.score);
  if (byScore != 0) return byScore;
  return _stableToken(
    '$seed|rank|${first.candidate.workKey}',
  ).compareTo(_stableToken('$seed|rank|${second.candidate.workKey}'));
}

List<RankedCatalogCandidate> _markExploration(
  List<RankedCatalogCandidate> ranked,
) {
  if (ranked.isEmpty) return const [];
  final count = max(
    1,
    (ranked.length * recommendationExplorationRatio).round(),
  );
  return _markExplorationCount(ranked, count);
}

List<RankedCatalogCandidate> _markExplorationCount(
  List<RankedCatalogCandidate> ranked,
  int count,
) {
  if (ranked.isEmpty || count <= 0) return ranked;
  final keys =
      (ranked.toList(growable: false)..sort((a, b) {
            final byExploration = b.explorationScore.compareTo(
              a.explorationScore,
            );
            return byExploration != 0
                ? byExploration
                : a.candidate.workKey.compareTo(b.candidate.workKey);
          }))
          .take(count)
          .map((item) => item.candidate.workKey)
          .toSet();
  return ranked
      .map(
        (item) => keys.contains(item.candidate.workKey)
            ? item.copyWith(exploration: true)
            : item,
      )
      .toList(growable: false);
}

String _stableToken(String input) => stableDigest(input);

double _stableUnit(String input) {
  final prefix = stableDigest(input).substring(0, 13);
  final value = int.parse(prefix, radix: 16);
  return value / 0xFFFFFFFFFFFFF;
}
