import 'dart:math';

import '../domain/subject_content_type.dart';
import 'recommendation_models.dart';

const recommendationProfileHalfLife = Duration(days: 90);
const recommendationNotInterestedRetention = Duration(days: 180);

const recommendationEventWeights = <RecommendationEventType, double>{
  RecommendationEventType.following: 5,
  RecommendationEventType.favorite: 4,
  RecommendationEventType.completed: 3,
  RecommendationEventType.effectiveWatch: 2,
  RecommendationEventType.firstFrame: 1,
};

double recommendationFeatureStrength(String feature) {
  final separator = feature.indexOf(':');
  final kind = separator < 0 ? feature : feature.substring(0, separator);
  return switch (kind) {
    'category' || 'tag' => 1.0,
    'language' || 'region' => 0.6,
    'platform' || 'year' => 0.25,
    _ => 0.5,
  };
}

const _genericTasteValues = <String>{
  'tv',
  'ova',
  'oad',
  'web',
  'anime',
  'animation',
  'drama',
  'movie',
  'film',
  'series',
  '动画',
  '動畫',
  '动漫',
  '番剧',
  '电影',
  '剧场版',
  '劇場版',
  '剧集',
  '剧情',
  '日本',
  '国产',
  '中国',
  '美国',
  '神作',
  '漫画改',
  '漫改',
  '轻改',
  '轻小说改',
  '小说改',
  '游戏改',
  '原创',
};

final _dateOnlyTagPattern = RegExp(r'^(?:19|20)\d{2}(?:年\d{1,2}月?)?$');

/// Whether [feature] is an overly broad structural/format label (such as
/// `tag:tv`, `tag:日本`, or `tag:2023年10月`) that appears on a large fraction
/// of works and would otherwise dilute discriminative taste signals.
bool isGenericRecommendationFeature(String feature) {
  final separator = feature.indexOf(':');
  if (separator < 0) return false;
  final kind = feature.substring(0, separator);
  final value = feature.substring(separator + 1);
  if (kind == 'platform' || kind == 'year') return true;
  if (kind == 'language' || kind == 'region') return true;
  if (_genericTasteValues.contains(value)) return true;
  if (_dateOnlyTagPattern.hasMatch(value)) return true;
  return false;
}

enum RecommendationProfileStage { cold, warming, mature }

class RecommendationProfile {
  RecommendationProfile._({
    required Map<String, double> workWeights,
    required Map<String, double> featureWeights,
    required Map<String, double> negativeFeatureWeights,
    required Map<SubjectContentType, double> contentTypeWeights,
    required Map<SubjectContentType, double> negativeContentTypeWeights,
    required Set<String> knownWorkKeys,
    required Map<String, DateTime> blockedUntil,
    required Map<String, int> servedCounts,
    required Map<String, DateTime> lastServedAt,
    required this.strongSignalCount,
    required this.effectiveSignalCount,
  }) : workWeights = immutableMap(workWeights),
       featureWeights = immutableMap(featureWeights),
       negativeFeatureWeights = immutableMap(negativeFeatureWeights),
       contentTypeWeights = immutableMap(contentTypeWeights),
       negativeContentTypeWeights = immutableMap(negativeContentTypeWeights),
       knownWorkKeys = Set<String>.unmodifiable(knownWorkKeys),
       blockedUntil = immutableMap(blockedUntil),
       servedCounts = immutableMap(servedCounts),
       lastServedAt = immutableMap(lastServedAt);

  factory RecommendationProfile.empty() => RecommendationProfile._(
    workWeights: const <String, double>{},
    featureWeights: const <String, double>{},
    negativeFeatureWeights: const <String, double>{},
    contentTypeWeights: const <SubjectContentType, double>{},
    negativeContentTypeWeights: const <SubjectContentType, double>{},
    knownWorkKeys: const <String>{},
    blockedUntil: const <String, DateTime>{},
    servedCounts: const <String, int>{},
    lastServedAt: const <String, DateTime>{},
    strongSignalCount: 0,
    effectiveSignalCount: 0,
  );

  factory RecommendationProfile.fromEvents({
    required Iterable<RecommendationEvent> behaviors,
    required Iterable<RecommendationServedEvent> served,
    required DateTime now,
  }) {
    final ordered = behaviors.toList(growable: false)
      ..sort((a, b) {
        final byTime = a.occurredAt.compareTo(b.occurredAt);
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
    final activeFollowing = <String, RecommendationEvent>{};
    final activeFavorites = <String, RecommendationEvent>{};
    final milestones = <RecommendationEvent>[];
    final notInterested = <String, RecommendationEvent>{};
    final latestExplicitPositive = <String, DateTime>{};

    for (final event in ordered) {
      switch (event.type) {
        case RecommendationEventType.following:
          activeFollowing[event.workKey] = event;
          latestExplicitPositive[event.workKey] = event.occurredAt;
        case RecommendationEventType.unfollowed:
          activeFollowing.remove(event.workKey);
        case RecommendationEventType.favorite:
          activeFavorites[event.workKey] = event;
          latestExplicitPositive[event.workKey] = event.occurredAt;
        case RecommendationEventType.unfavorited:
          activeFavorites.remove(event.workKey);
        case RecommendationEventType.completed ||
            RecommendationEventType.effectiveWatch:
          milestones.add(event);
          latestExplicitPositive[event.workKey] = event.occurredAt;
        case RecommendationEventType.firstFrame:
          milestones.add(event);
        case RecommendationEventType.notInterested:
          notInterested[event.workKey] = event;
      }
    }

    final positiveEvents = <RecommendationEvent>[
      ...activeFollowing.values,
      ...activeFavorites.values,
      ...milestones,
    ];
    final workWeights = <String, double>{};
    final featureWeights = <String, double>{};
    final contentTypeWeights = <SubjectContentType, double>{};
    final knownWorkKeys = <String>{};
    final strongWorkKeys = <String>{};
    final effectiveWorkKeys = <String>{};

    for (final event in positiveEvents) {
      final baseWeight = recommendationEventWeights[event.type];
      if (baseWeight == null) continue;
      final weight =
          baseWeight * recommendationTimeDecay(event.occurredAt, now);
      if (weight <= 0) continue;
      workWeights.update(
        event.workKey,
        (value) => value + weight,
        ifAbsent: () => weight,
      );
      contentTypeWeights.update(
        event.contentType,
        (value) => value + weight,
        ifAbsent: () => weight,
      );
      for (final feature in event.features) {
        final featureWeight = weight * recommendationFeatureStrength(feature);
        featureWeights.update(
          feature,
          (value) => value + featureWeight,
          ifAbsent: () => featureWeight,
        );
      }
      if (event.type != RecommendationEventType.firstFrame) {
        knownWorkKeys.add(event.workKey);
      }
      if (event.type == RecommendationEventType.following ||
          event.type == RecommendationEventType.favorite) {
        strongWorkKeys.add(event.workKey);
      }
      if (event.type == RecommendationEventType.completed ||
          event.type == RecommendationEventType.effectiveWatch) {
        effectiveWorkKeys.add(event.workKey);
      }
    }

    final blockedUntil = <String, DateTime>{};
    final negativeFeatureWeights = <String, double>{};
    final negativeContentTypeWeights = <SubjectContentType, double>{};
    for (final entry in notInterested.entries) {
      final positiveAt = latestExplicitPositive[entry.key];
      if (positiveAt != null && positiveAt.isAfter(entry.value.occurredAt)) {
        continue;
      }
      final until = entry.value.occurredAt.add(
        recommendationNotInterestedRetention,
      );
      if (!until.isAfter(now)) continue;
      blockedUntil[entry.key] = until;
      final decay = recommendationTimeDecay(entry.value.occurredAt, now);
      if (decay <= 0) continue;
      negativeContentTypeWeights.update(
        entry.value.contentType,
        (value) => value + 1.2 * decay,
        ifAbsent: () => 1.2 * decay,
      );
      for (final feature in entry.value.features) {
        if (isGenericRecommendationFeature(feature)) continue;
        final strength = recommendationFeatureStrength(feature);
        if (strength < 0.9) continue;
        final delta = 2.5 * decay * strength;
        negativeFeatureWeights.update(
          feature,
          (value) => value + delta,
          ifAbsent: () => delta,
        );
      }
    }

    final servedCounts = <String, int>{};
    final lastServedAt = <String, DateTime>{};
    for (final event in served) {
      // Today's display records must not perturb today's deterministic order.
      // They become eligible for repeat suppression after the date changes.
      if (_sameLocalDate(event.servedAt, now)) continue;
      servedCounts.update(
        event.workKey,
        (value) => value + 1,
        ifAbsent: () => 1,
      );
      final current = lastServedAt[event.workKey];
      if (current == null || event.servedAt.isAfter(current)) {
        lastServedAt[event.workKey] = event.servedAt;
      }
    }

    return RecommendationProfile._(
      workWeights: workWeights,
      featureWeights: featureWeights,
      negativeFeatureWeights: negativeFeatureWeights,
      contentTypeWeights: contentTypeWeights,
      negativeContentTypeWeights: negativeContentTypeWeights,
      knownWorkKeys: knownWorkKeys,
      blockedUntil: blockedUntil,
      servedCounts: servedCounts,
      lastServedAt: lastServedAt,
      strongSignalCount: strongWorkKeys.length,
      effectiveSignalCount: effectiveWorkKeys.length,
    );
  }

  final Map<String, double> workWeights;
  final Map<String, double> featureWeights;
  final Map<String, double> negativeFeatureWeights;
  final Map<SubjectContentType, double> contentTypeWeights;
  final Map<SubjectContentType, double> negativeContentTypeWeights;
  final Set<String> knownWorkKeys;
  final Map<String, DateTime> blockedUntil;
  final Map<String, int> servedCounts;
  final Map<String, DateTime> lastServedAt;
  final int strongSignalCount;
  final int effectiveSignalCount;

  RecommendationProfileStage get stage {
    if (isMature) return RecommendationProfileStage.mature;
    if (strongSignalCount > 0 || effectiveSignalCount > 0) {
      return RecommendationProfileStage.warming;
    }
    return RecommendationProfileStage.cold;
  }

  /// Three currently followed/favorited works or five effectively watched or
  /// completed works unlock mature quotas. First-frame events never mature a
  /// profile by themselves.
  bool get isMature => strongSignalCount >= 3 || effectiveSignalCount >= 5;

  bool isBlocked(String workKey, DateTime at) =>
      blockedUntil[workKey]?.isAfter(at) == true;

  // The weight maps belong to this immutable profile. Compute their scales
  // once, keeping per-catalogue feature frequencies out of the snapshot.
  late final _normalizers = _computeNormalizers();

  (double, double, double) _computeNormalizers() {
    var discriminativeMax = 0.0;
    var overallMax = 0.0;
    for (final entry in featureWeights.entries) {
      if (entry.value > overallMax) overallMax = entry.value;
      if (!isGenericRecommendationFeature(entry.key) &&
          entry.value > discriminativeMax) {
        discriminativeMax = entry.value;
      }
    }
    final positiveNormalizer = discriminativeMax > 0
        ? discriminativeMax
        : overallMax;
    final maxType = contentTypeWeights.values.fold<double>(0, max);
    return (overallMax, positiveNormalizer, maxType);
  }

  double personalizationScore(
    CatalogCandidate candidate, {
    Map<String, double>? featureIdf,
  }) {
    if (featureWeights.isEmpty &&
        contentTypeWeights.isEmpty &&
        negativeFeatureWeights.isEmpty) {
      return 0;
    }
    final (overallMax, positiveNormalizer, maxType) = _normalizers;
    var discriminativeScore = 0.0;
    var discriminativeMatches = 0;
    var genericScore = 0.0;
    if (positiveNormalizer > 0) {
      for (final feature in candidate.features) {
        final weight = featureWeights[feature];
        if (weight == null || weight <= 0) continue;
        final isGeneric = isGenericRecommendationFeature(feature);
        final strength = recommendationFeatureStrength(feature);
        if (isGeneric) {
          final normalized = (weight / max(overallMax, positiveNormalizer))
              .clamp(0.0, 1.0);
          genericScore += normalized * strength * 0.10;
        } else {
          final idf = featureIdf?[feature] ?? 1.0;
          final normalized = sqrt(
            (weight / positiveNormalizer).clamp(0.0, 1.5),
          );
          discriminativeScore += normalized * strength * idf;
          discriminativeMatches++;
        }
      }
    }
    if (discriminativeMatches > 0) {
      discriminativeScore /= sqrt(discriminativeMatches);
    }
    final featureScore = (discriminativeScore + genericScore.clamp(0.0, 0.18))
        .clamp(0.0, 1.0);

    final typeScore = maxType <= 0
        ? 0.0
        : ((contentTypeWeights[candidate.contentType] ?? 0) / maxType).clamp(
            0.0,
            1.0,
          );
    var score = (featureScore * 0.78 + typeScore * 0.22).clamp(0.0, 1.0);

    // Apply mild negative feedback from active "not interested" dismissals on
    // distinctive categories/tags that are not already strongly liked.
    if (negativeFeatureWeights.isNotEmpty) {
      var negTotal = 0.0;
      var negHits = 0;
      for (final feature in candidate.features) {
        final neg = negativeFeatureWeights[feature];
        if (neg == null || neg <= 0) continue;
        final pos = featureWeights[feature] ?? 0.0;
        if (pos >= neg) continue;
        final idf = featureIdf?[feature] ?? 1.0;
        negTotal += ((neg - pos) / (neg + 2.5)) * idf;
        negHits++;
      }
      if (negHits > 0) {
        final negPenalty = (negTotal / sqrt(negHits) * 0.42).clamp(0.0, 0.45);
        score -= negPenalty;
      }
    }
    if ((contentTypeWeights[candidate.contentType] ?? 0) <= 0 &&
        (negativeContentTypeWeights[candidate.contentType] ?? 0) > 0) {
      final negType = negativeContentTypeWeights[candidate.contentType]!;
      score -= (negType / (negType + 3.0) * 0.14).clamp(0.0, 0.14);
    }
    return score.clamp(0.0, 1.0);
  }

  /// Suppresses works shown on earlier days by combining recency cooldown
  /// (strongly cooling items shown 1–3 days ago) with repeat-count decay so
  /// high-chart works cannot camp at the top of the homepage all week.
  double servedPenalty(String workKey, DateTime now) {
    final count = servedCounts[workKey] ?? 0;
    if (count == 0) return 1;
    final lastServed = lastServedAt[workKey];
    final daysSince = lastServed == null
        ? 1.0
        : max(0.0, now.difference(lastServed).inMinutes / 1440.0);
    final recencyFactor = (1.0 - 0.68 * exp(-daysSince / 2.8)).clamp(0.32, 1.0);
    final countFactor = 1.0 / (1.0 + 0.35 * count);
    return (recencyFactor * countFactor).clamp(0.12, 1.0);
  }
}

double recommendationTimeDecay(DateTime occurredAt, DateTime now) {
  final age = now.difference(occurredAt);
  if (age <= Duration.zero) return 1;
  return pow(
    0.5,
    age.inMilliseconds / recommendationProfileHalfLife.inMilliseconds,
  ).toDouble();
}

bool _sameLocalDate(DateTime first, DateTime second) {
  final localFirst = first.toLocal();
  final localSecond = second.toLocal();
  return localFirst.year == localSecond.year &&
      localFirst.month == localSecond.month &&
      localFirst.day == localSecond.day;
}
