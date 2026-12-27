import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

RecommendationEvent _event(
  RecommendationEventType type,
  String work,
  DateTime at, {
  SubjectContentType contentType = SubjectContentType.anime,
  Set<String> features = const {'tag:fantasy'},
  String? sessionId,
}) => RecommendationEvent(
  type: type,
  workKey: work,
  occurredAt: at,
  contentType: contentType,
  features: features,
  sessionId: sessionId,
);

void main() {
  test('profile applies the specified event weights', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [
        _event(RecommendationEventType.following, 'follow', now),
        _event(RecommendationEventType.favorite, 'favorite', now),
        _event(RecommendationEventType.completed, 'completed', now),
        _event(RecommendationEventType.effectiveWatch, 'effective', now),
        _event(RecommendationEventType.firstFrame, 'first', now),
      ],
      served: const [],
      now: now,
    );

    expect(profile.workWeights['follow'], 5);
    expect(profile.workWeights['favorite'], 4);
    expect(profile.workWeights['completed'], 3);
    expect(profile.workWeights['effective'], 2);
    expect(profile.workWeights['first'], 1);
  });

  test('ninety days halves a signal weight', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [
        _event(
          RecommendationEventType.following,
          'work',
          now.subtract(const Duration(days: 90)),
        ),
      ],
      served: const [],
      now: now,
    );

    expect(profile.workWeights['work'], closeTo(2.5, 0.000001));
  });

  test('unfollow and unfavorite remove stateful positive signals', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [
        _event(
          RecommendationEventType.following,
          'work',
          now.subtract(const Duration(days: 2)),
        ),
        _event(
          RecommendationEventType.favorite,
          'work',
          now.subtract(const Duration(days: 2)),
        ),
        _event(
          RecommendationEventType.unfollowed,
          'work',
          now.subtract(const Duration(days: 1)),
        ),
        _event(
          RecommendationEventType.unfavorited,
          'work',
          now.subtract(const Duration(days: 1)),
        ),
      ],
      served: const [],
      now: now,
    );

    expect(profile.workWeights, isEmpty);
    expect(profile.knownWorkKeys, isEmpty);
  });

  test(
    'not interested lasts 180 days and a later explicit positive unblocks',
    () {
      final now = DateTime.utc(2026, 8, 9);
      final blocked = RecommendationProfile.fromEvents(
        behaviors: [
          _event(
            RecommendationEventType.notInterested,
            'work',
            now.subtract(const Duration(days: 179)),
          ),
        ],
        served: const [],
        now: now,
      );
      final restored = RecommendationProfile.fromEvents(
        behaviors: [
          _event(
            RecommendationEventType.notInterested,
            'work',
            now.subtract(const Duration(days: 3)),
          ),
          _event(
            RecommendationEventType.favorite,
            'work',
            now.subtract(const Duration(days: 1)),
          ),
        ],
        served: const [],
        now: now,
      );

      expect(blocked.isBlocked('work', now), isTrue);
      expect(restored.isBlocked('work', now), isFalse);
    },
  );

  test('three strong works or five effective works mature the profile', () {
    final now = DateTime.utc(2026, 8, 9);
    RecommendationProfile build(int count, RecommendationEventType type) =>
        RecommendationProfile.fromEvents(
          behaviors: [
            for (var i = 0; i < count; i++) _event(type, 'work-$i', now),
          ],
          served: const [],
          now: now,
        );

    expect(build(2, RecommendationEventType.favorite).isMature, isFalse);
    expect(build(3, RecommendationEventType.favorite).isMature, isTrue);
    expect(build(4, RecommendationEventType.effectiveWatch).isMature, isFalse);
    expect(build(5, RecommendationEventType.effectiveWatch).isMature, isTrue);
    expect(build(8, RecommendationEventType.firstFrame).isMature, isFalse);
    expect(build(5, RecommendationEventType.completed).isMature, isTrue);
  });

  test('maturity counts distinct works instead of episodes', () {
    final now = DateTime.utc(2026, 8, 9);
    final behaviors = <RecommendationEvent>[
      for (var episode = 1; episode <= 5; episode++) ...[
        _event(
          RecommendationEventType.effectiveWatch,
          'same-work',
          now,
          sessionId: 'episode:$episode',
        ),
        _event(
          RecommendationEventType.completed,
          'same-work',
          now,
          sessionId: 'episode:$episode',
        ),
      ],
    ];
    final profile = RecommendationProfile.fromEvents(
      behaviors: behaviors,
      served: const [],
      now: now,
    );

    expect(profile.effectiveSignalCount, 1);
    expect(profile.isMature, isFalse);
  });

  test('first frame shapes taste but does not mark a work as known', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [_event(RecommendationEventType.firstFrame, 'previewed', now)],
      served: const [],
      now: now,
    );

    expect(profile.workWeights['previewed'], 1);
    expect(profile.knownWorkKeys, isNot(contains('previewed')));
  });

  test('category and tag signals outweigh platform and year', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [
        _event(
          RecommendationEventType.favorite,
          'work',
          now,
          features: const {
            'category:fantasy',
            'tag:adventure',
            'platform:tv',
            'year:2026',
          },
        ),
      ],
      served: const [],
      now: now,
    );

    expect(profile.featureWeights['category:fantasy'], 4);
    expect(profile.featureWeights['tag:adventure'], 4);
    expect(profile.featureWeights['platform:tv'], 1);
    expect(profile.featureWeights['year:2026'], 1);
  });

  test(
    'generic TV/region tags do not dilute discriminative genre affinity',
    () {
      final now = DateTime.utc(2026, 8, 9);
      final behaviors = <RecommendationEvent>[
        for (var i = 0; i < 6; i++)
          _event(
            RecommendationEventType.favorite,
            'sci-$i',
            now,
            features: {
              'tag:tv',
              'language:日语',
              'region:日本',
              if (i < 2) 'category:悬疑',
              'category:科幻',
            },
          ),
      ];
      final profile = RecommendationProfile.fromEvents(
        behaviors: behaviors,
        served: const [],
        now: now,
      );

      final mystery = CatalogCandidate(
        subject: _animeSubject(1, 'Mystery Show'),
        workKey: 'mystery',
        features: const {'tag:tv', 'language:日语', 'region:日本', 'category:悬疑'},
      );
      final genericOnly = CatalogCandidate(
        subject: _animeSubject(2, 'Generic Show'),
        workKey: 'generic',
        features: const {'tag:tv', 'language:日语', 'region:日本', 'category:恋爱'},
      );

      expect(
        profile.personalizationScore(mystery) -
            profile.personalizationScore(genericOnly),
        greaterThan(0.25),
      );
    },
  );

  test('profile scales stay local while catalog frequencies change', () {
    final now = DateTime.utc(2026, 8, 9);
    final candidate = CatalogCandidate(
      subject: _animeSubject(1, 'Sea'),
      features: const {'tag:tv', 'tag:sea'},
    );
    final favorite = _event(
      RecommendationEventType.favorite,
      'one',
      now,
      features: const {'tag:tv', 'tag:sea'},
    );
    final following = _event(
      RecommendationEventType.following,
      'two',
      now,
      contentType: SubjectContentType.series,
      features: const {'tag:tv'},
    );
    RecommendationProfile profile(List<RecommendationEvent> events) =>
        RecommendationProfile.fromEvents(
          behaviors: events,
          served: const [],
          now: now,
        );
    final mixed = profile([favorite, following]);
    final single = profile([favorite]);
    double score(RecommendationProfile profile, double weight) => profile
        .personalizationScore(candidate, featureIdf: {'tag:sea': weight});

    // The generic tag has weight 9 vs 4 for sea. Anime has weight 4 vs 5
    // for series. Only the per-catalog frequency varies between calls.
    expect(score(mixed, 0.5), closeTo(0.644, 1e-12));
    expect(score(single, 0.5), closeTo(0.688, 1e-12));
    expect(score(mixed, 0.1), closeTo(0.332, 1e-12));
    expect(score(mixed, 0.5), closeTo(0.644, 1e-12));
  });

  test('notInterested applies negative taste feedback to dismissed genres', () {
    final now = DateTime.utc(2026, 8, 9);
    final profile = RecommendationProfile.fromEvents(
      behaviors: [
        _event(
          RecommendationEventType.favorite,
          'liked-anime',
          now,
          features: const {'category:科幻', 'category:悬疑'},
        ),
        _event(
          RecommendationEventType.notInterested,
          'dismissed-talk',
          now,
          contentType: SubjectContentType.series,
          features: const {'category:脱口秀', 'category:真人秀'},
        ),
      ],
      served: const [],
      now: now,
    );

    final talkShow = CatalogCandidate(
      subject: _animeSubject(10, 'Another Talk Show'),
      contentType: SubjectContentType.series,
      workKey: 'talk-2',
      features: const {'category:脱口秀', 'category:真人秀'},
    );
    final neutralSeries = CatalogCandidate(
      subject: _animeSubject(11, 'Neutral Series'),
      contentType: SubjectContentType.series,
      workKey: 'neutral-series',
      features: const {'category:历史'},
    );

    expect(profile.negativeFeatureWeights['category:脱口秀'], greaterThan(0));
    expect(
      profile.personalizationScore(talkShow),
      lessThanOrEqualTo(profile.personalizationScore(neutralSeries)),
    );
  });

  test(
    'servedPenalty strongly cools yesterday items and gradually recovers',
    () {
      final now = DateTime.utc(2026, 8, 10, 12);
      final profile = RecommendationProfile.fromEvents(
        behaviors: const [],
        served: [
          RecommendationServedEvent(
            workKey: 'yesterday',
            servedAt: now.subtract(const Duration(days: 1)),
            contentType: SubjectContentType.anime,
            surface: 'home',
          ),
          RecommendationServedEvent(
            workKey: 'week-ago',
            servedAt: now.subtract(const Duration(days: 7)),
            contentType: SubjectContentType.anime,
            surface: 'home',
          ),
        ],
        now: now,
      );

      final yesterdayPenalty = profile.servedPenalty('yesterday', now);
      final weekAgoPenalty = profile.servedPenalty('week-ago', now);
      expect(yesterdayPenalty, lessThan(0.45));
      expect(weekAgoPenalty, greaterThan(yesterdayPenalty + 0.20));
    },
  );
}

AnimeSubject _animeSubject(int id, String title) => AnimeSubject(
  id: id,
  title: title,
  originalTitle: title,
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '',
  categories: const [],
  tags: const [],
  totalEpisodes: 12,
  source: 'bangumi',
);
