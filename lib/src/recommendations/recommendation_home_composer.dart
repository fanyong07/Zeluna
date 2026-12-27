import 'dart:math';

import '../catalog/catalog_controller.dart';
import '../catalog/catalog_sorting.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../library/library_controller.dart';
import 'canonical_work_key.dart';
import 'recommendation_controller.dart';
import 'recommendation_models.dart';
import 'recommendation_playback.dart';
import 'recommendation_profile.dart';
import 'recommendation_ranker.dart';

const recommendationDailyRotationStorageKey =
    'recommendation.daily_rotation.v1';
const _maxPersistedDailyShownKeys = 360;

String recommendationLocalDayKey(DateTime date) {
  final local = date.toLocal();
  return '${local.year.toString().padLeft(4, '0')}-'
      '${local.month.toString().padLeft(2, '0')}-'
      '${local.day.toString().padLeft(2, '0')}';
}

/// Persisted same-day rotation cursor so reopening the app after pressing
/// "换一批" keeps the fresh batch instead of snapping back to batch 0, while
/// automatically resetting when the local calendar date changes.
class RecommendationDailyRotationState {
  const RecommendationDailyRotationState({
    required this.dayKey,
    this.nonce = 0,
    this.shownWorkKeys = const <String>[],
  });

  factory RecommendationDailyRotationState.initial(DateTime now) =>
      RecommendationDailyRotationState(dayKey: recommendationLocalDayKey(now));

  factory RecommendationDailyRotationState.fromStorage(
    Object? raw, {
    required DateTime now,
  }) {
    final today = recommendationLocalDayKey(now);
    if (raw is! Map) return RecommendationDailyRotationState(dayKey: today);
    final storedDay = raw['dayKey']?.toString().trim() ?? '';
    if (storedDay != today) {
      return RecommendationDailyRotationState(dayKey: today);
    }
    final counter = raw['nonce'];
    final nonce = counter is num && counter.isFinite ? counter.toInt() : 0;
    final rawKeys = raw['shownWorkKeys'];
    final keys = <String>[];
    final seen = <String>{};
    if (rawKeys is Iterable) {
      for (final item in rawKeys) {
        final key = item?.toString().trim() ?? '';
        if (key.isEmpty || !seen.add(key)) continue;
        keys.add(key);
        if (keys.length >= _maxPersistedDailyShownKeys) break;
      }
    }
    return RecommendationDailyRotationState(
      dayKey: today,
      nonce: nonce < 0 ? 0 : nonce,
      shownWorkKeys: List<String>.unmodifiable(keys),
    );
  }

  final String dayKey;
  final int nonce;
  final List<String> shownWorkKeys;

  Set<String> get shownWorkKeySet => shownWorkKeys.toSet();

  RecommendationDailyRotationState advance({
    required DateTime now,
    required Iterable<String> justShownWorkKeys,
    required int totalEligibleCount,
  }) {
    final today = recommendationLocalDayKey(now);
    final nextKeys = <String>[if (dayKey == today) ...shownWorkKeys];
    final seen = nextKeys.toSet();
    for (final key in justShownWorkKeys) {
      final trimmed = key.trim();
      if (trimmed.isEmpty || !seen.add(trimmed)) continue;
      nextKeys.add(trimmed);
    }
    // Once almost every eligible candidate has been seen today, start a fresh
    // cycle while still remembering the immediately preceding batch so the
    // very next rotation never repeats what is currently on screen.
    if (totalEligibleCount > recommendationDefaultTotalSlots &&
        nextKeys.length >=
            max(
              recommendationDefaultTotalSlots,
              totalEligibleCount - (recommendationDefaultTotalSlots ~/ 3),
            )) {
      final recentOnly = justShownWorkKeys
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toSet()
          .toList(growable: false);
      return RecommendationDailyRotationState(
        dayKey: today,
        nonce: (dayKey == today ? nonce : 0) + 1,
        shownWorkKeys: List<String>.unmodifiable(recentOnly),
      );
    }
    final bounded = nextKeys.length <= _maxPersistedDailyShownKeys
        ? nextKeys
        : nextKeys.sublist(nextKeys.length - _maxPersistedDailyShownKeys);
    return RecommendationDailyRotationState(
      dayKey: today,
      nonce: (dayKey == today ? nonce : 0) + 1,
      shownWorkKeys: List<String>.unmodifiable(bounded),
    );
  }

  Map<String, Object> toJson() => <String, Object>{
    'version': 1,
    'dayKey': dayKey,
    'nonce': nonce,
    'shownWorkKeys': shownWorkKeys,
  };
}

/// Infers real viewing depth from a persisted [LibraryEntry] so synced or
/// historical watch history contributes properly to profile maturity and known
/// work suppression instead of always being downgraded to `firstFrame`.
RecommendationEventType inferHistoryRecommendationEventType(
  LibraryEntry entry,
) {
  if (entry.isFirstFrameOnly) return RecommendationEventType.firstFrame;
  final pos = entry.positionSeconds;
  final dur = entry.durationSeconds;
  if (dur > 0 && pos > 0) {
    final position = Duration(seconds: pos);
    final duration = Duration(seconds: dur);
    if (recommendationPlaybackReachedCompletion(
      position: position,
      duration: duration,
    )) {
      return RecommendationEventType.completed;
    }
    if (position >= recommendationEffectiveWatchThreshold(duration)) {
      return RecommendationEventType.effectiveWatch;
    }
    return RecommendationEventType.firstFrame;
  }
  // LibraryEntry clears positionSeconds to 0 once an episode finishes while
  // preserving durationSeconds.
  if (dur > 0 && pos == 0) {
    return RecommendationEventType.completed;
  }
  final episodeNumber = entry.episode?.number ?? 0;
  if (episodeNumber >= 2) {
    if (entry.subject.totalEpisodes > 0 &&
        episodeNumber >= entry.subject.totalEpisodes &&
        pos == 0) {
      return RecommendationEventType.completed;
    }
    return RecommendationEventType.effectiveWatch;
  }
  if (pos >= 600) {
    return RecommendationEventType.effectiveWatch;
  }
  return RecommendationEventType.firstFrame;
}

/// Builds an effective [RecommendationSnapshot] combining local timeline events
/// with current library following/favorites and depth-inferred watch history.
RecommendationSnapshot buildEffectiveRecommendationSnapshot({
  required RecommendationSnapshot stored,
  required LibrarySnapshot librarySnapshot,
  required DateTime now,
}) {
  final storedEffectiveWorks = stored.behaviors
      .where(
        (event) =>
            event.type == RecommendationEventType.effectiveWatch ||
            event.type == RecommendationEventType.completed,
      )
      .map((event) => event.workKey)
      .toSet();
  final storedFirstFrameWorks = stored.behaviors
      .where((event) => event.type == RecommendationEventType.firstFrame)
      .map((event) => event.workKey)
      .toSet();

  final libraryEvents = <RecommendationEvent>[];
  void addLibraryEvent(
    RecommendationEventType type,
    LibraryEntry entry,
    String source,
  ) {
    final workKey = canonicalWorkKey(entry.subject);
    libraryEvents.add(
      RecommendationEvent.forSubject(
        id: 'recommendation:library:$source:$workKey',
        type: type,
        subject: entry.subject,
        occurredAt: entry.updatedAt,
        sessionId: source,
      ),
    );
  }

  for (final entry in librarySnapshot.following) {
    addLibraryEvent(RecommendationEventType.following, entry, 'following');
  }
  for (final entry in librarySnapshot.favorites) {
    addLibraryEvent(RecommendationEventType.favorite, entry, 'favorite');
  }
  for (final entry in librarySnapshot.history) {
    final workKey = canonicalWorkKey(entry.subject);
    if (storedEffectiveWorks.contains(workKey)) continue;
    final inferredType = inferHistoryRecommendationEventType(entry);
    if (inferredType == RecommendationEventType.firstFrame &&
        storedFirstFrameWorks.contains(workKey)) {
      continue;
    }
    addLibraryEvent(inferredType, entry, 'history');
  }
  final behaviors = <RecommendationEvent>[
    ...stored.behaviors,
    ...libraryEvents,
  ];
  return RecommendationSnapshot(
    accountId: stored.accountId,
    contextVersion: stored.contextVersion,
    behaviors: behaviors,
    served: stored.served,
    profile: RecommendationProfile.fromEvents(
      behaviors: behaviors,
      served: stored.served,
      now: now,
    ),
    generatedAt: now,
  );
}

List<CatalogCandidate> deduplicateRecommendationCandidates(
  Iterable<CatalogCandidate> candidates,
) {
  final byKey = <String, CatalogCandidate>{};
  for (final candidate in candidates) {
    if (candidate.subject.title.trim().isEmpty) continue;
    final current = byKey[candidate.workKey];
    byKey[candidate.workKey] = current == null
        ? candidate
        : current.merge(candidate);
  }
  return byKey.values.toList(growable: false);
}

List<CatalogCandidate> catalogCandidatesFromSnapshot(CatalogSnapshot snapshot) {
  final candidates = <CatalogCandidate>[
    for (final values in snapshot.homeCandidates.values) ...values,
  ];
  if (candidates.isNotEmpty) {
    return deduplicateRecommendationCandidates(candidates);
  }
  final feed = snapshot.homeFeed;
  return deduplicateRecommendationCandidates(
    <AnimeSubject>[
      feed.hero,
      ...feed.recommended,
      ...feed.index,
      ...feed.seriesHighlights,
      ...feed.movieHighlights,
    ].map((subject) => CatalogCandidate(subject: subject)),
  );
}

/// Composes the homepage recommendation feed with hero-vs-grid deduplication
/// and genuine batch rotation.
AnimeHomeFeed composeRecommendedHomeFeed({
  required CatalogSnapshot catalogSnapshot,
  required LibrarySnapshot librarySnapshot,
  required RecommendationSnapshot storedRecommendationSnapshot,
  required HomePreferences preferences,
  required DateTime now,
  required int nonce,
  required Set<String> sessionShownWorkKeys,
}) {
  final candidates = catalogCandidatesFromSnapshot(catalogSnapshot);
  if (candidates.isEmpty) return catalogSnapshot.homeFeed;
  RecommendationSnapshot? recommendationSnapshot;
  late final List<CatalogCandidate> ordered;
  if (preferences.personalizedRecommendations) {
    recommendationSnapshot = buildEffectiveRecommendationSnapshot(
      stored: storedRecommendationSnapshot,
      librarySnapshot: librarySnapshot,
      now: now,
    );
    // Request 1 extra slot when available so Hero and the 24-card grid stay
    // disjoint without shrinking the grid below 24 cards.
    final result = rankCatalog(
      candidates: candidates,
      snapshot: recommendationSnapshot,
      now: now,
      nonce: nonce,
      totalSlots: recommendationDefaultTotalSlots + 1,
      sessionShownWorkKeys: sessionShownWorkKeys,
    );
    final queues = <SubjectContentType, List<CatalogCandidate>>{
      for (final type in SubjectContentType.values)
        type: result.byType[type]!
            .map((item) => item.candidate)
            .toList(growable: true),
    };
    ordered = interleaveRecommendationCandidates(queues, seed: result.seed);
  } else {
    ordered = _pureChartHomepageCandidates(
      candidates,
      accountId: storedRecommendationSnapshot.accountId,
      now: now,
      nonce: nonce,
      sessionShownWorkKeys: sessionShownWorkKeys,
    );
  }
  final withBanner = ordered.where(
    (item) => (item.subject.bannerUrl ?? '').trim().isNotEmpty,
  );
  final notRecentlyServed = recommendationSnapshot == null
      ? withBanner
      : withBanner.where(
          (item) => !item.matchesWorkKey(
            recommendationSnapshot!.profile.lastServedAt.containsKey,
          ),
        );
  final heroCandidate = notRecentlyServed.isNotEmpty
      ? notRecentlyServed.first
      : withBanner.isNotEmpty
      ? withBanner.first
      : ordered.firstOrNull;

  // Exclude hero from the grid below it whenever enough distinct candidates
  // remain so the user does not see the exact same title twice at first glance.
  final gridPool = ordered.length > recommendationDefaultTotalSlots
      ? ordered
            .where((item) => item.workKey != heroCandidate?.workKey)
            .toList(growable: false)
      : ordered;
  final recommended = gridPool
      .take(recommendationDefaultTotalSlots)
      .map((item) => item.subject)
      .toList(growable: false);

  final base = catalogSnapshot.homeFeed;
  final profile = recommendationSnapshot?.profile;
  // The carousel also draws from the unfiltered release calendar. Suppress
  // dismissed items there without removing them from normal catalog browsing.
  final hiddenBanners = <String>{
    if (profile != null && profile.blockedUntil.isNotEmpty) ...[
      for (final subject in [
        ...base.recent,
        ...base.seriesHighlights,
        ...base.movieHighlights,
      ])
        if (profile.isBlocked(canonicalWorkKey(subject), now))
          subject.identityKey,
      for (final item in candidates)
        if (profile.isBlocked(item.workKey, now)) item.subject.identityKey,
    ],
  };
  return AnimeHomeFeed(
    hero: heroCandidate?.subject ?? base.hero,
    hiddenBannerSubjectKeys: Set.unmodifiable(hiddenBanners),
    recent: base.recent,
    recommended: recommended,
    index: base.index,
    categories: base.categories,
    tags: base.tags,
    seriesHighlights: base.seriesHighlights,
    movieHighlights: base.movieHighlights,
  );
}

List<CatalogCandidate> _pureChartHomepageCandidates(
  Iterable<CatalogCandidate> candidates, {
  required String? accountId,
  required DateTime now,
  required int nonce,
  required Set<String> sessionShownWorkKeys,
}) {
  final seed = recommendationStableSeed(
    accountId: accountId,
    date: now,
    nonce: nonce,
  );
  final baseSeed = recommendationStableSeed(accountId: accountId, date: now);
  final queues = <SubjectContentType, List<CatalogCandidate>>{};
  for (final type in SubjectContentType.values) {
    final values =
        candidates
            .where((item) => item.contentType == type)
            .toList(growable: true)
          ..sort(comparePopularCatalogCandidates);
    final chartWindow = values
        .take(recommendationColdStartQuotaPerType * 5)
        .toList(growable: false);
    queues[type] = _rotatingChartSelection(
      chartWindow,
      seed: '$baseSeed|${type.name}',
      nonce: nonce,
      sessionShownWorkKeys: sessionShownWorkKeys,
    );
  }
  return interleaveRecommendationCandidates(queues, seed: 'pure:$seed');
}

List<CatalogCandidate> _rotatingChartSelection(
  List<CatalogCandidate> candidates, {
  required String seed,
  required int nonce,
  required Set<String> sessionShownWorkKeys,
}) {
  if (candidates.isEmpty) return const [];
  // Keep a spare banner candidate without consuming one of the grid slots.
  const count = recommendationColdStartQuotaPerType + 1;
  final baseOffset = seed.codeUnits.fold<int>(
    0,
    (value, unit) => (value * 31 + unit) & 0x7fffffff,
  );
  final offset = candidates.length <= count
      ? 0
      : (baseOffset + nonce * count) % candidates.length;
  final rotated = <CatalogCandidate>[
    ...candidates.skip(offset),
    ...candidates.take(offset),
  ];
  if (sessionShownWorkKeys.isEmpty) return rotated.take(count).toList();
  final unseen = <CatalogCandidate>[];
  final seen = <CatalogCandidate>[];
  for (final candidate in rotated) {
    final shown = candidate.matchesWorkKey(sessionShownWorkKeys.contains);
    (shown ? seen : unseen).add(candidate);
  }
  return unseen.followedBy(seen).take(count).toList();
}
