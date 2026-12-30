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

export 'recommendation_models.dart' show recommendationDailyRotationStorageKey;

const _maxPersistedDailyShownKeys = 360;
const _sampleDays = 10;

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
    this.pages = const {},
    this.samples = const {},
    this.hidden = const {},
  });

  factory RecommendationDailyRotationState.initial(DateTime now) =>
      RecommendationDailyRotationState(dayKey: recommendationLocalDayKey(now));

  factory RecommendationDailyRotationState.fromStorage(
    Object? raw, {
    required DateTime now,
    String? scope,
    bool Function(AnimeSubject)? canAccessSubject,
  }) {
    final today = recommendationLocalDayKey(now);
    if (raw is! Map || raw['scope'] != scope) {
      return RecommendationDailyRotationState(dayKey: today);
    }
    final sameDay = raw['dayKey']?.toString().trim() == today;
    final counter = raw['nonce'];
    final nonce = counter is num && counter.isFinite ? counter.toInt() : 0;
    final rawKeys = sameDay ? raw['shownWorkKeys'] : null;
    final keys = <String>{};
    if (rawKeys is Iterable) {
      for (final value in rawKeys) {
        final key = value?.toString().trim() ?? '';
        if (key.isNotEmpty) keys.add(key);
        if (keys.length >= _maxPersistedDailyShownKeys) break;
      }
    }
    try {
      final todayNumber = recommendationTurn(now, 0);
      final pages = <String, List<AnimeSubject>>{};
      final samples = <String, (AnimeSubject, int)>{};
      final lists = raw['pages'] as Map? ?? const {};
      for (final e in lists.entries) {
        final rows = <AnimeSubject>[];
        for (final row in e.value as List) {
          final data = (row as Map).cast<String, dynamic>();
          if (data['adult'] == true || data['nsfw'] == true) continue;
          final stamp = data['sampledOn'];
          final keep =
              stamp is int &&
              stamp <= todayNumber &&
              stamp > todayNumber - _sampleDays;
          if (!sameDay && !keep) continue;
          final subject = AnimeSubject.fromJson(data);
          if (!(canAccessSubject?.call(subject) ?? !subject.isRestricted)) {
            continue;
          }
          if (subject.title.trim().isEmpty) continue;
          if (sameDay) rows.add(subject);
          if (keep) samples[subject.identityKey] = (subject, stamp);
        }
        if (sameDay && (rows.isNotEmpty || e.value.isEmpty)) {
          if (e.key == 'home' &&
              rows.length > recommendationDefaultTotalSlots + 1) {
            rows.length = recommendationDefaultTotalSlots + 1;
          }
          pages[e.key as String] = rows;
        }
      }
      return RecommendationDailyRotationState(
        dayKey: today,
        nonce: sameDay ? max(0, nonce) : 0,
        shownWorkKeys: keys.toList(growable: false),
        hidden: sameDay
            ? Set<String>.from(raw['hidden'] as List? ?? const [])
            : const {},
        pages: pages,
        samples: samples,
      );
    } catch (_) {
      // A damaged local cache must not prevent opening the catalogue.
      return RecommendationDailyRotationState(dayKey: today);
    }
  }

  final String dayKey;
  final int nonce;
  final List<String> shownWorkKeys;
  final Map<String, List<AnimeSubject>> pages;
  final Set<String> hidden;
  final Map<String, (AnimeSubject, int)> samples;
  bool get ready => pages.containsKey('home');
  bool isReadyAt(DateTime now) =>
      ready && dayKey == recommendationLocalDayKey(now);

  AnimeHomeFeed pin(AnimeHomeFeed base) =>
      base.withPicks(pages['home']!, hidden);

  Set<String> get shownWorkKeySet => shownWorkKeys.toSet();

  RecommendationDailyRotationState advance({
    required DateTime now,
    required Iterable<String> justShownWorkKeys,
    int totalEligibleCount = _maxPersistedDailyShownKeys,
    bool nextTurn = true,
  }) {
    final today = recommendationLocalDayKey(now);
    final recent = <String>{if (today == dayKey) ...shownWorkKeys};
    for (final value in justShownWorkKeys) {
      final key = value.trim();
      if (key.isNotEmpty) {
        recent
          ..remove(key)
          ..add(key);
      }
    }
    final count = totalEligibleCount.clamp(
      recommendationDefaultTotalSlots,
      _maxPersistedDailyShownKeys,
    );
    return RecommendationDailyRotationState(
      dayKey: today,
      nonce: (today == dayKey ? nonce : 0) + (nextTurn ? 1 : 0),
      pages: today == dayKey ? pages : const {},
      samples: samples,
      hidden: today == dayKey ? hidden : const {},
      shownWorkKeys: List.unmodifiable(
        recent.skip(max(0, recent.length - count)),
      ),
    );
  }

  Map<String, Object> toJson({String? scope}) => {
    'version': 1,
    'dayKey': dayKey,
    'nonce': nonce,
    'scope': ?scope,
    'shownWorkKeys': shownWorkKeys,
    'hidden': hidden.toList(),
    'pages': {
      for (final e in pages.entries)
        e.key: [
          for (final s in e.value)
            {...s.toJson(), 'sampledOn': ?samples[s.identityKey]?.$2},
        ],
    },
  };

  Iterable<AnimeSubject> _visible(String surface) =>
      (pages[surface] ?? const <AnimeSubject>[]).take(
        surface == 'home'
            ? recommendationDefaultTotalSlots + 1
            : recommendationShelfSize,
      );

  Iterable<RecommendationServedEvent> impressions(
    String name,
    DateTime now,
  ) sync* {
    if (!isReadyAt(now)) return;
    for (final s in _visible(name)) {
      yield RecommendationServedEvent(
        workKey: canonicalWorkKey(s),
        servedAt: now,
        contentType: subjectContentTypeOf(s),
        surface: name,
      );
    }
  }

  // Rebuild ranking features only when selecting a new batch. The primary
  // charts keep their own metadata and decide which categories are enabled.
  CatalogSnapshot withRecent(CatalogSnapshot feed, DateTime now) {
    if (samples.isEmpty) return feed;
    final today = recommendationTurn(now, 0);
    return feed.supplementedBy([
      for (final (subject, day) in samples.values)
        if (day <= today && day > today - _sampleDays)
          CatalogCandidate(subject: subject, sampledOn: day),
    ]);
  }

  /// Select the four ordered lists together. A manual refresh replaces just
  /// its own list. Only a surface actually opened is charged as an impression.
  RecommendationDailyRotationState select({
    required CatalogSnapshot catalog,
    required RecommendationSnapshot? profile,
    required DateTime now,
    String? only,
  }) {
    catalog = withRecent(catalog, now);
    if (!isReadyAt(now)) only = null;
    final prior = only == null
        ? <String>{}
        : _visible(only).map(canonicalWorkKey).toSet();
    final rotation = advance(
      now: now,
      justShownWorkKeys: profile == null ? const [] : prior,
      nextTurn: only != null,
    );
    final lists = {...rotation.pages};
    final shown = {...rotation.shownWorkKeys, ...prior};
    var blocked = rotation.hidden;
    Map<SubjectContentType, List<RankedCatalogCandidate>>? shelves;
    if (only == null || only == 'home') {
      for (final type in SubjectContentType.values) {
        final top = lists[type.name]?.take(recommendationShelfSize);
        if (top != null) shown.addAll(top.map(canonicalWorkKey));
      }
      final feed = _rankHome(catalog, profile, now, rotation.nonce, shown);
      shelves = feed.$2;
      lists['home'] = feed.$1.visiblePicks;
      blocked = feed.$1.hiddenBannerSubjectKeys;
    }
    final homeKeys = lists['home']!.map(canonicalWorkKey).toSet();
    for (final entry in catalog.homeCandidates.entries) {
      if (only != null && entry.key.name != only) continue;
      lists[entry.key.name] = recommendedShelf(
        ranked: shelves?[entry.key],
        home: homeKeys,
        type: entry.key,
        candidates: entry.value,
        snapshot: profile,
        nonce: rotation.nonce,
        shown: shown,
        now: now,
      );
    }
    return RecommendationDailyRotationState(
      dayKey: rotation.dayKey,
      nonce: rotation.nonce,
      shownWorkKeys: rotation.shownWorkKeys,
      pages: lists,
      samples: {
        for (final group in catalog.homeCandidates.values)
          for (final c in group)
            if (c.sampledOn != null &&
                c.hasEstablishedRating &&
                c.subject.coverUrl?.isNotEmpty == true)
              c.subject.identityKey: (c.subject, c.sampledOn!),
      },
      hidden: blocked,
    );
  }

  RecommendationDailyRotationState dismiss(
    AnimeSubject subject,
    RecommendationProfile profile,
    DateTime now,
  ) {
    final key = canonicalWorkKey(subject);
    bool match(AnimeSubject item) => canonicalWorkKey(item) == key;
    final lists = {...pages};
    final type = subjectContentTypeOf(subject).name;
    final shelf = lists[type] ?? const [];
    final home = lists['home']!;
    if (shelf.any(match)) {
      lists[type] = [...shelf.where((s) => !match(s)), ...shelf.where(match)];
    }
    if (home.any(match)) {
      final used = home.map(canonicalWorkKey).toSet();
      final picks = home.where((item) => !match(item)).toList();
      final series = picks.map(canonicalFranchiseKey).nonNulls.toSet();
      final replacement = shelf.where((item) {
        final id = canonicalWorkKey(item);
        return !used.contains(id) &&
            !series.contains(canonicalFranchiseKey(item)) &&
            !profile.knownWorkKeys.contains(id) &&
            !profile.isBlocked(id, now);
      }).firstOrNull;
      if (replacement != null) picks.add(replacement);
      lists['home'] = picks;
    }
    return RecommendationDailyRotationState(
      dayKey: dayKey,
      nonce: nonce,
      shownWorkKeys: shownWorkKeys,
      samples: samples,
      pages: lists,
      hidden: {...hidden, subject.identityKey},
    );
  }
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
      RecommendationEvent(
        id: 'recommendation:library:$source:$workKey',
        type: type,
        workKey: workKey,
        contentType: subjectContentTypeOf(entry.subject),
        features: recommendationFeaturesForSubject(entry.subject),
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
    generatedAt: now,
  );
}

List<CatalogCandidate> deduplicateRecommendationCandidates(
  Iterable<CatalogCandidate> candidates,
) => mergedCatalogCandidates(candidates).toList(growable: false);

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
  final profile = preferences.personalizedRecommendations
      ? buildEffectiveRecommendationSnapshot(
          stored: storedRecommendationSnapshot,
          librarySnapshot: librarySnapshot,
          now: now,
        )
      : null;
  return _rankHome(
    catalogSnapshot,
    profile,
    now,
    nonce,
    sessionShownWorkKeys,
  ).$1;
}

(AnimeHomeFeed, Map<SubjectContentType, List<RankedCatalogCandidate>>)
_rankHome(
  CatalogSnapshot catalogSnapshot,
  RecommendationSnapshot? preferences,
  DateTime now,
  int nonce,
  Set<String> sessionShownWorkKeys,
) {
  final candidates = catalogCandidatesFromSnapshot(catalogSnapshot);
  if (candidates.isEmpty) return (catalogSnapshot.homeFeed, const {});
  final recommendationSnapshot = preferences ?? RecommendationSnapshot.empty();
  final result = rankCatalog(
    candidates: candidates,
    snapshot: recommendationSnapshot,
    now: now,
    nonce: nonce,
    totalSlots: recommendationDefaultTotalSlots + 1,
    chartTurn: preferences != null ? null : recommendationTurn(now, nonce),
    sessionShownWorkKeys: sessionShownWorkKeys,
  );
  final ordered = interleaveRecommendationCandidates({
    for (final entry in result.byType.entries)
      entry.key: entry.value.map((item) => item.candidate).toList(),
  }, seed: result.seed);
  final profile = recommendationSnapshot.profile;
  final withBanner = ordered.where(
    (x) => x.subject.bannerUrl?.trim().isNotEmpty == true,
  );
  final notRecentlyServed = withBanner.where(
    (x) => !x.matchesWorkKey(profile.lastServedAt.containsKey),
  );
  final heroCandidate =
      notRecentlyServed.firstOrNull ??
      withBanner.firstOrNull ??
      ordered.firstOrNull;
  final picks = [
    if (heroCandidate != null) heroCandidate.subject,
    for (final item in ordered)
      if (item != heroCandidate) item.subject,
  ];

  final base = catalogSnapshot.homeFeed;
  // The carousel also draws from the unfiltered release calendar. Suppress
  // dismissed items there without removing them from normal catalog browsing.
  final hiddenBanners = <String>{
    if (profile.blockedUntil.isNotEmpty) ...[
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
  return (
    base.withPicks(picks, Set.unmodifiable(hiddenBanners)),
    result.shelves,
  );
}

Iterable<(CatalogQuery, String?)> recommendationPages(DateTime now) sync* {
  final day = recommendationTurn(now, 0);
  for (final type in SubjectContentType.values) {
    // Stagger the three feeds. Skip the top rows already on the main charts
    // and the first high-score pages dominated by single votes.
    final turn = day + type.index;
    final cycle = turn ~/ 4;
    final anime = type == SubjectContentType.anime;
    final year = turn % 4 == 3 ? now.year - 1 - cycle % 26 : null;
    final highRated = turn % 4 == 1;
    final popular = turn ~/ 2 % (anime ? 40 : 50);
    final page = year != null
        ? 1
        : highRated
        ? 16 + 3 * (cycle % (anime ? 12 : 21))
        : anime || popular < 15
        ? popular + 3
        : 22 + (popular - 15) * 5;
    final query = CatalogQuery(
      contentType: type,
      sort: highRated ? CatalogSortMode.topRated : CatalogSortMode.popular,
      year: year,
    );
    yield (
      query,
      anime ? 'search:${year ?? now.year}:${(page - 1) * 20}' : '$page',
    );
  }
}

List<AnimeSubject> recommendedShelf({
  List<RankedCatalogCandidate>? ranked,
  Set<String> home = const {},
  required SubjectContentType type,
  required Iterable<CatalogCandidate> candidates,
  required RecommendationSnapshot? snapshot,
  required int nonce,
  required Set<String> shown,
  required DateTime now,
}) {
  ranked ??= rankCatalogForType(
    type: type,
    candidates: candidates,
    snapshot: snapshot ?? RecommendationSnapshot.empty(),
    now: now,
    nonce: nonce,
    sessionShownWorkKeys: shown,
    chartTurn: snapshot == null ? recommendationTurn(now, nonce) : null,
  );
  // Move works already on the home page down within their own quality
  // band. A weaker title must not displace one solely for being unfamiliar.
  final buckets = <int, List<RankedCatalogCandidate>>{};
  for (final item in ranked) {
    final c = item.candidate;
    final bucket =
        item.priority * 2 + (c.matchesWorkKey(home.contains) ? 1 : 0);
    (buckets[bucket] ??= []).add(item);
  }
  final order = buckets.keys.toList()..sort();
  if (order.isNotEmpty) diversifyShelf(buckets[order.first]!);
  final queue = order.expand((key) => buckets[key]!).map((x) => x.candidate);
  final visible = queue
      .take(2 * recommendationShelfSize)
      .map((c) => c.subject)
      .toList();
  final established = <AnimeSubject>[], other = <AnimeSubject>[];
  for (final c in queue.skip(visible.length)) {
    (c.hasEstablishedRating ? established : other).add(c.subject);
  }
  // Below the first two viewports, interleave the two scored queues so a
  // long run of poorly documented releases cannot bury good works.
  final n = established.length + other.length;
  var index = 0;
  for (var i = 0; i < n; i++) {
    visible.add(
      index * n < (i + 1) * established.length
          ? established[index++]
          : other[i - index],
    );
  }
  // Explicit dismissals stay reachable at the end of the complete catalogue.
  if (ranked.length < candidates.length) {
    final rows = deduplicateRecommendationCandidates(candidates);
    final keys = ranked.map((x) => x.candidate.workKey).toSet();
    final remaining = rows.where((x) => !keys.contains(x.workKey)).toList()
      ..sort(comparePopularCatalogCandidates);
    visible.addAll(remaining.map((x) => x.subject));
  }
  return visible;
}
