import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

AnimeSubject _subject(int id, SubjectContentType type, {String? category}) =>
    AnimeSubject(
      id: id,
      title: '${type.name} $id',
      originalTitle: '${type.name} original $id',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: '2026-01-01',
      platform: switch (type) {
        SubjectContentType.anime => 'TV',
        SubjectContentType.series => 'Series',
        SubjectContentType.movie => 'Movie',
      },
      language: 'ja',
      region: 'JP',
      status: '',
      categories: category == null ? const [] : [AnimeCategory(name: category)],
      tags: const [],
      totalEpisodes: 12,
      source: switch (type) {
        SubjectContentType.anime => 'bangumi',
        SubjectContentType.series => 'tmdb:tv:$id',
        SubjectContentType.movie => 'tmdb:movie:$id',
      },
    );

CatalogCandidate _candidate(
  int id,
  SubjectContentType type, {
  double score = 0.5,
  Set<String> features = const {'tag:neutral'},
  String? workKey,
  String? category,
}) => CatalogCandidate(
  subject: _subject(id, type, category: category),
  contentType: type,
  workKey: workKey ?? '${type.name}-$id',
  features: features,
  evidence: CatalogRankingEvidence(globalScore: score),
);

RecommendationEvent _event(
  RecommendationEventType type,
  String workKey,
  DateTime at, {
  SubjectContentType contentType = SubjectContentType.anime,
  Set<String> features = const {'tag:fantasy'},
}) => RecommendationEvent(
  type: type,
  workKey: workKey,
  occurredAt: at,
  contentType: contentType,
  features: features,
);

RecommendationSnapshot _snapshot({
  required DateTime now,
  List<RecommendationEvent> behaviors = const [],
  List<RecommendationServedEvent> served = const [],
  String? accountId = 'account-a',
}) => RecommendationSnapshot(
  accountId: accountId,
  contextVersion: 1,
  behaviors: behaviors,
  served: served,
  profile: RecommendationProfile.fromEvents(
    behaviors: behaviors,
    served: served,
    now: now,
  ),
  generatedAt: now,
);

List<CatalogCandidate> _catalog({int perType = 16}) => [
  for (final type in SubjectContentType.values)
    for (var i = 0; i < perType; i++)
      _candidate(type.index * 1000 + i, type, score: 1 - i / (perType * 2)),
];

void main() {
  test('generated and supplied candidate features are frozen once', () {
    final tags = [
      const AnimeTag(name: '  NIGHT\tSky  '),
      const AnimeTag(name: 'night sky'),
      const AnimeTag(name: '  '),
    ];
    final subject = _subject(
      12,
      SubjectContentType.anime,
      category: ' SCI　 FI ',
    ).copyWith(tags: tags);
    final generated = CatalogCandidate(subject: subject);
    final features = {' TAG:Moon   Rise ', 'tag:moon rise', ''};
    final supplied = CatalogCandidate(subject: subject, features: features);
    final merged = generated.merge(supplied);

    tags.clear();
    features.clear();
    expect(generated.features, {
      'category:sci fi',
      'tag:night sky',
      'language:ja',
      'region:jp',
      'platform:tv',
      'year:2026',
    });
    expect(supplied.features, {'tag:moon rise'});
    expect(merged.features, {...generated.features, ...supplied.features});
    for (final item in [generated, supplied, merged]) {
      expect(() => item.features.add('tag:other'), throwsUnsupportedError);
    }
  });

  test(
    'an exhausted pool does not restore dismissed picks from the raw feed',
    () {
      final now = DateTime(2026, 12, 6);
      final subject = _subject(1, SubjectContentType.anime);
      final feed = composeRecommendedHomeFeed(
        catalogSnapshot: CatalogSnapshot(
          homeFeed: AnimeHomeFeed(
            hero: subject,
            recent: [subject],
            recommended: [subject],
            index: [subject],
            categories: const [],
            tags: const [],
          ),
        ),
        librarySnapshot: const LibrarySnapshot(),
        storedRecommendationSnapshot: _snapshot(
          now: now,
          behaviors: [
            RecommendationEvent.forSubject(
              type: RecommendationEventType.notInterested,
              subject: subject,
              occurredAt: now,
            ),
          ],
        ),
        preferences: const HomePreferences(personalizedRecommendations: true),
        now: now,
        nonce: 0,
        sessionShownWorkKeys: const {},
      );
      expect(feed.recommended, isEmpty);
      expect(feed.visiblePicks, isEmpty);
      expect(feed.hiddenBannerSubjectKeys, contains(subject.identityKey));
      expect(feed.recent, [subject]);
      expect(feed.index, [subject]);
    },
  );

  test(
    'exploration does not displace fresh titles with previously shown ones',
    () {
      final now = DateTime(2026, 12, 6);
      final pool = _catalog();
      for (final shownPerType in [8, 9]) {
        final shown = _catalog(
          perType: shownPerType,
        ).map((item) => item.workKey).toSet();
        for (var nonce = 1; nonce <= 5; nonce++) {
          final batch = rankCatalog(
            candidates: pool,
            snapshot: _snapshot(now: now),
            now: now,
            nonce: nonce,
            sessionShownWorkKeys: shown,
          );
          expect(batch.ordered, hasLength(24));
          expect(
            batch.ordered.where(
              (item) => !shown.contains(item.candidate.workKey),
            ),
            hasLength(pool.length - shown.length),
          );
        }
      }
    },
  );

  test('personalized minimum quotas respect small slot budgets', () {
    final now = DateTime(2026, 12, 6);
    final snapshot = _snapshot(
      now: now,
      behaviors: [_event(RecommendationEventType.favorite, 'favorite', now)],
    );
    for (final slots in [1, 5, 11]) {
      final batch = rankCatalog(
        candidates: _catalog(),
        snapshot: snapshot,
        now: now,
        totalSlots: slots,
      );
      expect(batch.ordered, hasLength(slots));
    }
  });

  test('subject feedback applies to candidates carrying provider IDs', () {
    final now = DateTime(2026, 12, 6);
    final pool = [
      for (var id = 1; id <= 3; id++)
        CatalogCandidate(
          subject: _subject(id, SubjectContentType.anime),
          externalIds: {'imdb': 'tt00000$id'},
        ),
    ];
    final snapshot = _snapshot(
      now: now,
      behaviors: [
        RecommendationEvent.forSubject(
          type: RecommendationEventType.notInterested,
          subject: pool.first.subject,
          occurredAt: now,
        ),
        RecommendationEvent.forSubject(
          type: RecommendationEventType.favorite,
          subject: pool[1].subject,
          occurredAt: now,
        ),
      ],
    );
    final home = rankCatalog(candidates: pool, snapshot: snapshot, now: now);
    expect(home.ordered.map((item) => item.candidate), [pool.last]);
    final all = rankAllCandidates(
      candidates: pool,
      snapshot: snapshot,
      now: now,
    );
    expect(all.map((item) => item.candidate), unorderedEquals(pool.skip(1)));
  });

  test('invalid persisted rotation counters do not break homepage startup', () {
    final now = DateTime(2026, 12, 6);
    for (final invalid in ['oops', double.nan, double.infinity]) {
      final state = RecommendationDailyRotationState.fromStorage({
        'dayKey': recommendationLocalDayKey(now),
        'nonce': invalid,
      }, now: now);
      expect(state.nonce, 0);
    }
  });

  test('balanced categories stay interleaved to the end of the feed', () {
    final ordered = interleaveRecommendationCandidates({
      for (final type in SubjectContentType.values)
        type: _catalog(
          perType: 5,
        ).where((item) => item.contentType == type).toList(),
    }, seed: 'balanced');
    for (var i = 1; i < ordered.length; i++) {
      expect(ordered[i].contentType, isNot(ordered[i - 1].contentType));
    }
  });

  test('cold start returns 8/8/8 with stable exploration injection', () {
    final now = DateTime(2026, 8, 9, 9);
    final result = rankCatalog(
      candidates: _catalog(),
      snapshot: _snapshot(now: now),
      now: now,
    );

    expect(result.mature, isFalse);
    expect(result.quotas, {
      SubjectContentType.anime: 8,
      SubjectContentType.series: 8,
      SubjectContentType.movie: 8,
    });
    expect(result.ordered, hasLength(24));
    expect(result.explorationCount, 3);
  });

  test('interleaving scans past a same-genre queue head', () {
    final ordered = interleaveRecommendationCandidates({
      SubjectContentType.anime: [
        _candidate(1, SubjectContentType.anime, category: '奇幻'),
        _candidate(2, SubjectContentType.anime, category: '奇幻'),
        _candidate(3, SubjectContentType.anime, category: '科幻'),
      ],
    }, seed: 'genre-test');

    expect(ordered.map((item) => item.subject.categories.single.name), [
      '奇幻',
      '科幻',
      '奇幻',
    ]);
  });

  test('cold, warming and mature stages use 85/0, 60/28 and 38/50 blends', () {
    final now = DateTime(2026, 8, 9);
    final candidate = _candidate(
      5000,
      SubjectContentType.anime,
      score: 0.8,
      features: const {'tag:fantasy'},
    );
    final cold = rankCatalog(
      candidates: [candidate],
      snapshot: _snapshot(now: now),
      now: now,
    ).ordered.single;
    final warmingEvents = [
      _event(RecommendationEventType.favorite, 'seed', now),
    ];
    final warming = rankCatalog(
      candidates: [candidate],
      snapshot: _snapshot(now: now, behaviors: warmingEvents),
      now: now,
    ).ordered.single;
    final matureEvents = [
      for (var i = 0; i < 3; i++)
        _event(RecommendationEventType.favorite, 'seed-$i', now),
    ];
    final mature = rankCatalog(
      candidates: [candidate],
      snapshot: _snapshot(now: now, behaviors: matureEvents),
      now: now,
    ).ordered.single;

    expect(
      cold.score,
      closeTo(cold.chartScore * 0.85 + cold.explorationScore * 0.15, 0.000001),
    );
    expect(
      warming.score,
      closeTo(
        warming.chartScore * 0.60 +
            warming.personalizationScore * 0.28 +
            warming.explorationScore * 0.12,
        0.000001,
      ),
    );
    expect(
      mature.score,
      closeTo(
        mature.chartScore * 0.38 +
            mature.personalizationScore * 0.50 +
            mature.explorationScore * 0.12,
        0.000001,
      ),
    );
  });

  test('mature quotas remain 2..16 and follow strong type preference', () {
    final now = DateTime(2026, 8, 9);
    final events = [
      for (var i = 0; i < 3; i++)
        _event(
          RecommendationEventType.following,
          'seed-$i',
          now,
          contentType: SubjectContentType.anime,
        ),
    ];
    final result = rankCatalog(
      candidates: _catalog(),
      snapshot: _snapshot(now: now, behaviors: events),
      now: now,
    );

    expect(result.mature, isTrue);
    expect(result.quotas[SubjectContentType.anime], 16);
    for (final quota in result.quotas.values) {
      expect(quota, inInclusiveRange(2, 16));
    }
    expect(result.quotas.values.reduce((a, b) => a + b), 24);
    expect(result.explorationCount, 3);
  });

  test('warming profiles also use flexible 4..12 type quotas', () {
    final now = DateTime(2026, 8, 9);
    final result = rankCatalog(
      candidates: _catalog(perType: 20),
      snapshot: _snapshot(
        now: now,
        behaviors: [
          _event(
            RecommendationEventType.favorite,
            'favorite-series',
            now,
            contentType: SubjectContentType.series,
          ),
        ],
      ),
      now: now,
    );

    expect(result.mature, isFalse);
    expect(result.quotas[SubjectContentType.series], 12);
    expect(result.quotas[SubjectContentType.anime], 6);
    expect(result.quotas[SubjectContentType.movie], 6);
  });

  test(
    'same account/date/nonce is deterministic regardless of time of day',
    () {
      final candidates = _catalog();
      final morning = DateTime(2026, 8, 9, 8);
      final evening = DateTime(2026, 8, 9, 22);
      List<String> run(DateTime now, int nonce) => rankCatalog(
        candidates: candidates,
        snapshot: _snapshot(now: now),
        now: now,
        nonce: nonce,
      ).ordered.map((item) => item.candidate.workKey).toList();

      expect(run(morning, 7), run(evening, 7));
      expect(run(morning, 7), isNot(run(morning, 8)));
    },
  );

  test('nonce and date each replace at least 25% of top 24 from 60 works', () {
    final candidates = <CatalogCandidate>[
      for (final type in SubjectContentType.values)
        for (var i = 0; i < 20; i++)
          _candidate(type.index * 1000 + i, type, score: 0.7),
    ];
    final day = DateTime(2026, 8, 9);
    Set<String> run(DateTime now, int nonce) => rankCatalog(
      candidates: candidates,
      snapshot: _snapshot(now: now),
      now: now,
      nonce: nonce,
    ).ordered.map((item) => item.candidate.workKey).toSet();
    final baseline = run(day, 0);
    final nonceChanged = run(day, 1);
    final dateChanged = run(day.add(const Duration(days: 1)), 0);

    expect(baseline.difference(nonceChanged).length, greaterThanOrEqualTo(6));
    expect(baseline.difference(dateChanged).length, greaterThanOrEqualTo(6));
  });

  test('different account profiles produce isolated top recommendations', () {
    final now = DateTime(2026, 8, 9);
    final candidates = <CatalogCandidate>[
      for (var index = 0; index < 24; index++)
        _candidate(
          index,
          SubjectContentType.anime,
          score: 0.5,
          features: const {'tag:fantasy'},
        ),
      for (var index = 24; index < 48; index++)
        _candidate(
          index,
          SubjectContentType.anime,
          score: 0.5,
          features: const {'tag:romance'},
        ),
    ];
    Set<String> run(String accountId, String feature) => rankCatalog(
      candidates: candidates,
      snapshot: _snapshot(
        now: now,
        accountId: accountId,
        behaviors: [
          _event(
            RecommendationEventType.favorite,
            'profile-$accountId',
            now,
            features: {'tag:$feature'},
          ),
        ],
      ),
      now: now,
    ).ordered.map((item) => item.candidate.workKey).toSet();

    final fantasy = run('account-fantasy', 'fantasy');
    final romance = run('account-romance', 'romance');
    expect(fantasy, hasLength(12));
    expect(romance, hasLength(12));
    expect(fantasy.intersection(romance), isEmpty);
  });

  test('warm local ranking of 360 candidates completes within 100ms', () {
    final now = DateTime(2026, 8, 9);
    final candidates = _catalog(perType: 120);
    final snapshot = _snapshot(
      now: now,
      behaviors: [
        for (var index = 0; index < 3; index++)
          _event(RecommendationEventType.favorite, 'profile-$index', now),
      ],
    );
    rankCatalog(candidates: candidates, snapshot: snapshot, now: now);

    final stopwatch = Stopwatch()..start();
    final result = rankCatalog(
      candidates: candidates,
      snapshot: snapshot,
      now: now,
      nonce: 1,
    );
    stopwatch.stop();

    expect(result.ordered, hasLength(24));
    expect(stopwatch.elapsedMilliseconds, lessThan(100));
  });

  test('full-list APIs re-rank without homepage truncation', () {
    final now = DateTime(2026, 8, 9);
    final candidates = [
      for (var i = 0; i < 20; i++)
        _candidate(i, SubjectContentType.series, score: 0.5),
    ];
    final snapshot = _snapshot(now: now);

    expect(
      rankAllCandidates(candidates: candidates, snapshot: snapshot, now: now),
      hasLength(20),
    );
    expect(
      rankCatalogForType(
        type: SubjectContentType.series,
        candidates: candidates,
        snapshot: snapshot,
        now: now,
      ),
      hasLength(20),
    );
  });

  test(
    'full-list recommendations downrank known works without hiding them',
    () {
      final now = DateTime(2026, 8, 9);
      final ranked = rankAllCandidates(
        candidates: [
          _candidate(
            1,
            SubjectContentType.series,
            workKey: 'known',
            score: 0.9,
          ),
          _candidate(
            2,
            SubjectContentType.series,
            workKey: 'fresh',
            score: 0.9,
          ),
        ],
        snapshot: _snapshot(
          now: now,
          behaviors: [
            _event(
              RecommendationEventType.favorite,
              'known',
              now,
              contentType: SubjectContentType.series,
            ),
          ],
        ),
        now: now,
      );

      expect(ranked, hasLength(2));
      expect(ranked.first.candidate.workKey, 'fresh');
      expect(ranked.last.candidate.workKey, 'known');
    },
  );

  test('not interested, known works and canonical duplicates are excluded', () {
    final now = DateTime(2026, 8, 9);
    final events = [
      _event(RecommendationEventType.favorite, 'known', now),
      _event(RecommendationEventType.notInterested, 'blocked', now),
    ];
    final result = rankCatalog(
      candidates: [
        _candidate(1, SubjectContentType.anime, workKey: 'known'),
        _candidate(2, SubjectContentType.anime, workKey: 'blocked'),
        _candidate(3, SubjectContentType.anime, workKey: 'duplicate'),
        _candidate(
          4,
          SubjectContentType.anime,
          workKey: 'duplicate',
          score: 0.9,
        ),
      ],
      snapshot: _snapshot(now: now, behaviors: events),
      now: now,
    );

    expect(result.ordered.single.candidate.workKey, 'duplicate');
    expect(result.ordered.single.chartScore, 0.9);
  });

  test('recently served candidates receive a repeat penalty', () {
    final now = DateTime(2026, 8, 9, 12);
    final served = [
      RecommendationServedEvent(
        workKey: 'repeated',
        servedAt: now.subtract(const Duration(days: 1, hours: 1)),
        contentType: SubjectContentType.anime,
        surface: 'home',
      ),
    ];
    final result = rankCatalog(
      candidates: [
        _candidate(
          1,
          SubjectContentType.anime,
          workKey: 'repeated',
          score: 0.9,
        ),
        _candidate(2, SubjectContentType.anime, workKey: 'fresh', score: 0.8),
      ],
      snapshot: _snapshot(now: now, served: served),
      now: now,
    );

    expect(result.ordered.first.candidate.workKey, 'fresh');
  });

  test('same-day served records do not reorder a normal reopen', () {
    final now = DateTime(2026, 8, 9, 12);
    final candidates = _catalog(perType: 12);
    final initial = rankCatalog(
      candidates: candidates,
      snapshot: _snapshot(now: now),
      now: now,
    ).ordered.map((item) => item.candidate.workKey).toList();
    final served = [
      for (final key in initial)
        RecommendationServedEvent(
          workKey: key,
          servedAt: now.subtract(const Duration(hours: 1)),
          contentType: SubjectContentType.anime,
          surface: 'home',
        ),
    ];
    final reopened = rankCatalog(
      candidates: candidates,
      snapshot: _snapshot(now: now, served: served),
      now: now,
    ).ordered.map((item) => item.candidate.workKey).toList();

    expect(reopened, initial);
  });

  test(
    'rotation replaces at least 75% of cards even on steep real-world score curves',
    () {
      final now = DateTime(2026, 12, 6, 12);
      // Mirror api.zeluna.top's steep top-heavy globalScore distribution.
      final skewedCandidates = <CatalogCandidate>[
        for (final type in SubjectContentType.values)
          for (var i = 0; i < 80; i++)
            _candidate(
              type.index * 1000 + i,
              type,
              score: i < 8
                  ? 1.0 - i * 0.04
                  : (0.45 * (1 - (i - 8) / 80)).clamp(0.05, 0.45),
              features: {
                'tag:tv',
                if (i % 3 == 0) 'category:科幻',
                if (i % 4 == 0) 'category:悬疑',
              },
            ),
      ];
      final matureSnapshot = _snapshot(
        now: now,
        behaviors: [
          for (var i = 0; i < 4; i++)
            _event(
              RecommendationEventType.favorite,
              'liked-$i',
              now,
              features: const {'tag:tv', 'category:科幻', 'category:悬疑'},
            ),
        ],
      );

      final batch0 = rankCatalog(
        candidates: skewedCandidates,
        snapshot: matureSnapshot,
        now: now,
        nonce: 0,
      ).ordered.map((item) => item.candidate.workKey).toSet();
      final batch1Stateless = rankCatalog(
        candidates: skewedCandidates,
        snapshot: matureSnapshot,
        now: now,
        nonce: 1,
      ).ordered.map((item) => item.candidate.workKey).toSet();
      final batch1Session = rankCatalog(
        candidates: skewedCandidates,
        snapshot: matureSnapshot,
        now: now,
        nonce: 1,
        sessionShownWorkKeys: batch0,
      ).ordered.map((item) => item.candidate.workKey).toSet();

      expect(
        batch1Stateless.difference(batch0).length,
        greaterThanOrEqualTo(18),
      );
      expect(batch1Session.intersection(batch0), isEmpty);
      expect(batch1Session, hasLength(24));
    },
  );

  test(
    'franchise deduplication keeps at most one season per series per batch',
    () {
      final now = DateTime(2026, 12, 6);
      CatalogCandidate animeNamed(int id, String title, double score) =>
          CatalogCandidate(
            subject: AnimeSubject(
              id: id,
              title: title,
              originalTitle: title,
              summary: '',
              coverUrl: null,
              bannerUrl: null,
              date: '2010-01-01',
              platform: 'TV',
              language: '日语',
              region: '日本',
              status: '',
              categories: const [AnimeCategory(name: '治愈')],
              tags: const [],
              totalEpisodes: 12,
              source: 'bangumi',
            ),
            workKey: 'work-$id',
            evidence: CatalogRankingEvidence(globalScore: score),
          );

      final result = rankCatalog(
        candidates: [
          animeNamed(1, 'CLANNAD 〜AFTER STORY〜', 0.95),
          animeNamed(2, 'CLANNAD', 0.85),
          animeNamed(3, '轻音少女 第二季', 0.80),
          animeNamed(4, '轻音少女', 0.78),
          animeNamed(5, '命运石之门', 0.75),
        ],
        snapshot: _snapshot(now: now),
        now: now,
      );

      final titles = result.ordered.map((item) => item.candidate.subject.title);
      expect(titles, contains('CLANNAD 〜AFTER STORY〜'));
      expect(titles, isNot(contains('CLANNAD')));
      expect(titles, contains('轻音少女 第二季'));
      expect(titles, isNot(contains('轻音少女')));
      expect(titles, contains('命运石之门'));
    },
  );

  test(
    'history depth inference upgrades watched entries and excludes them',
    () {
      final now = DateTime(2026, 12, 6);
      AnimeSubject makeSubject(int id) =>
          _subject(id, SubjectContentType.anime);
      final effectiveHistory = LibraryEntry(
        subject: makeSubject(101),
        updatedAt: now.subtract(const Duration(days: 1)),
        positionSeconds: 700,
        durationSeconds: 1440,
      );
      final completedHistory = LibraryEntry(
        subject: makeSubject(102),
        updatedAt: now.subtract(const Duration(days: 1)),
        positionSeconds: 1380,
        durationSeconds: 1440,
      );
      final multiEpisodeHistory = LibraryEntry(
        subject: makeSubject(103),
        updatedAt: now.subtract(const Duration(days: 1)),
        episode: const AnimeEpisode(
          id: 10303,
          subjectId: 103,
          number: 3,
          title: '第3集',
          airdate: null,
          duration: '',
          description: '',
        ),
      );
      final briefPreview = LibraryEntry(
        subject: makeSubject(104),
        updatedAt: now.subtract(const Duration(days: 1)),
        positionSeconds: 30,
        durationSeconds: 1440,
      );

      expect(
        inferHistoryRecommendationEventType(effectiveHistory),
        RecommendationEventType.effectiveWatch,
      );
      expect(
        inferHistoryRecommendationEventType(completedHistory),
        RecommendationEventType.completed,
      );
      expect(
        inferHistoryRecommendationEventType(multiEpisodeHistory),
        RecommendationEventType.effectiveWatch,
      );
      expect(
        inferHistoryRecommendationEventType(briefPreview),
        RecommendationEventType.firstFrame,
      );

      final effective = buildEffectiveRecommendationSnapshot(
        stored: _snapshot(now: now),
        librarySnapshot: LibrarySnapshot(
          history: [
            effectiveHistory,
            completedHistory,
            multiEpisodeHistory,
            briefPreview,
          ],
        ),
        now: now,
      );
      expect(
        effective.profile.knownWorkKeys,
        containsAll(<String>[
          canonicalWorkKey(effectiveHistory.subject),
          canonicalWorkKey(completedHistory.subject),
          canonicalWorkKey(multiEpisodeHistory.subject),
        ]),
      );
      expect(
        effective.profile.knownWorkKeys,
        isNot(contains(canonicalWorkKey(briefPreview.subject))),
      );
    },
  );

  test('daily rotation persists same-day batches and resets on a new day', () {
    final day1 = DateTime(2026, 12, 6, 10);
    final day2 = DateTime(2026, 12, 7, 9);
    final initial = RecommendationDailyRotationState.initial(day1);
    final rotated = initial.advance(
      now: day1,
      justShownWorkKeys: const ['w1', 'w2', 'w3'],
      totalEligibleCount: 100,
    );

    final restoredSameDay = RecommendationDailyRotationState.fromStorage(
      rotated.toJson(),
      now: day1.add(const Duration(hours: 5)),
    );
    expect(restoredSameDay.nonce, 1);
    expect(restoredSameDay.shownWorkKeys, ['w1', 'w2', 'w3']);

    final restoredNextDay = RecommendationDailyRotationState.fromStorage(
      rotated.toJson(),
      now: day2,
    );
    expect(restoredNextDay.nonce, 0);
    expect(restoredNextDay.shownWorkKeys, isEmpty);
  });

  test(
    'home rotation keeps hero and grid distinct with or without personalization',
    () {
      final now = DateTime(2026, 12, 6);
      AnimeSubject bannerSubject(int id, SubjectContentType type) =>
          AnimeSubject(
            id: id,
            title: '${type.name} banner $id',
            originalTitle: '${type.name} banner $id',
            summary: '',
            coverUrl: 'https://example.com/c/$id.jpg',
            bannerUrl: 'https://example.com/b/$id.jpg',
            date: '2026-01-01',
            platform: switch (type) {
              SubjectContentType.anime => 'TV',
              SubjectContentType.series => 'Series',
              SubjectContentType.movie => 'Movie',
            },
            language: 'ja',
            region: 'JP',
            status: '',
            categories: const [AnimeCategory(name: '奇幻')],
            tags: const [],
            totalEpisodes: 12,
            source: switch (type) {
              SubjectContentType.anime => 'bangumi',
              SubjectContentType.series => 'tmdb:tv:$id',
              SubjectContentType.movie => 'tmdb:movie:$id',
            },
          );
      final byType = <SubjectContentType, List<CatalogCandidate>>{
        for (final type in SubjectContentType.values)
          type: [
            for (var i = 0; i < 20; i++)
              CatalogCandidate(
                subject: bannerSubject(type.index * 100 + i, type),
                contentType: type,
                externalIds: {'imdb': 'tt${type.index}000$i'},
                evidence: CatalogRankingEvidence(globalScore: 1 - i * 0.03),
              ),
          ],
      };
      final fallbackHero = byType[SubjectContentType.anime]!.first.subject;
      final catalogSnapshot = CatalogSnapshot(
        homeFeed: AnimeHomeFeed(
          hero: fallbackHero,
          recent: const [],
          recommended: const [],
          index: const [],
          categories: const [],
          tags: const [],
        ),
        homeCandidates: byType,
      );

      for (final personalized in [false, true]) {
        final shown = <String>{};
        for (var nonce = 0; nonce < 2; nonce++) {
          final feed = composeRecommendedHomeFeed(
            catalogSnapshot: catalogSnapshot,
            librarySnapshot: const LibrarySnapshot(),
            storedRecommendationSnapshot: _snapshot(now: now),
            preferences: HomePreferences(
              personalizedRecommendations: personalized,
            ),
            now: now,
            nonce: nonce,
            sessionShownWorkKeys: shown,
          );
          expect(feed.recommended, hasLength(24));
          final keys = [
            feed.hero,
            ...feed.recommended,
          ].map(canonicalWorkKey).toSet();
          expect(keys, hasLength(25));
          expect(keys.intersection(shown), isEmpty);
          shown.addAll(keys);
        }
      }
    },
  );
}
