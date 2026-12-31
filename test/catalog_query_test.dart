import 'dart:async';
import 'dart:convert';

import 'package:anime/src/catalog/catalog_query.dart';
import 'package:anime/src/catalog/animated_film_catalog.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/catalog_page_loader.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response _response(Object value) => http.Response(
  jsonEncode(value),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Map<String, Object?> _raw(
  int id, {
  String date = '2026-10-01',
  String platform = 'TV',
  String region = '日本',
}) => {
  'id': id,
  'name': 'テスト$id',
  'name_cn': '测试番剧$id',
  'date': date,
  'platform': platform,
  'tags': [
    {'name': region},
    {'name': '科幻'},
  ],
};

void main() {
  test(
    'a legacy provider rejecting a newer genre offers an actionable reset',
    () async {
      final client = MockClient((_) async => http.Response('unsupported', 400));
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      await expectLater(
        repo.queryCatalog(
          const CatalogQuery(
            contentType: SubjectContentType.movie,
            genre: '悬疑',
          ),
        ),
        throwsA(
          isA<UnsupportedCatalogFacets>().having(
            (e) => e.genreRejected,
            'genre',
            true,
          ),
        ),
      );
    },
  );

  test(
    'catalogue dispatch confines the relay to anime and preserves rate limits',
    () async {
      var direct = 0;
      var relay = 0;
      var movies = 0;
      var code = 200;
      final bangumi = BangumiMetadataRepository(
        client: MockClient((request) async {
          direct++;
          return _response({
            'total': 1,
            'data': [_raw(812, platform: '剧场版')],
          });
        }),
      );
      addTearDown(bangumi.close);
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/discover/movie')) {
          movies++;
          return _response({
            'subjects': [
              {
                'stable_id': 'tmdb:movie:17',
                'genres': ['动画'],
                'title': '剧场动画',
              },
              {
                'stable_id': 'tmdb:movie:18',
                'genres': ['喜剧'],
                'title': '普通电影',
              },
            ],
          });
        }
        relay++;
        expect(request.url.path, '/api/v3/catalog/bangumi/v0/search/subjects');
        expect(request.headers.containsKey('authorization'), isFalse);
        if (code != 200) return http.Response('{}', code);
        return _response({
          'total': 1,
          'data': [_raw(801)],
        });
      });
      addTearDown(client.close);
      final backend = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      Future<CatalogPageResult> load(CatalogQuery q) =>
          loadCatalogPage(q, bangumi: bangumi, backend: backend);
      final ordinary = await load(
        const CatalogQuery(
          contentType: SubjectContentType.movie,
          movieScope: CatalogMovieScope.regular,
        ),
      );
      expect(ordinary.subjects.single.id, 18);
      expect((movies, relay, direct), (1, 0, 0));
      const anime = CatalogQuery(
        contentType: SubjectContentType.anime,
        tags: ['青春'],
      );
      expect((await load(anime)).subjects.single.id, 801);
      expect((movies, relay, direct), (1, 1, 0));
      code = 429;
      await expectLater(load(anime), throwsA(isA<BangumiRateLimitException>()));
      expect((movies, relay, direct), (1, 2, 0));
      code = 503;
      final films = await load(
        const CatalogQuery(
          contentType: SubjectContentType.movie,
          movieScope: CatalogMovieScope.animation,
        ),
      );
      expect(films.subjects.map((s) => s.id), [17, 812]);
      expect((movies, relay, direct), (2, 3, 1));
    },
  );

  test(
    'exact film classification is retained on a saved sparse movie card',
    () async {
      final client = MockClient(
        (request) async => _response({
          'facet_version': 1,
          'subjects': [
            {'stable_id': 'tmdb:movie:101', 'title': '作品'},
          ],
        }),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      for (final tag in ['情色', '青春']) {
        final page = await repo.queryCatalog(
          CatalogQuery(contentType: SubjectContentType.movie, tags: [tag]),
        );
        expect(
          AnimeSubject.fromJson(page.subjects.single.toJson()).isRestricted,
          tag == '情色',
        );
      }
    },
  );

  test(
    'theatrical animation pages each provider independently and keeps OVA out',
    () async {
      final requests = <List>[];
      final bgm = BangumiMetadataRepository(
        client: MockClient((request) async {
          requests.add(jsonDecode(request.body)['filter']['tag'] as List);
          return _response({
            'total': 3,
            'data': [
              _raw(51, platform: '剧场版'),
              _raw(52, platform: 'OVA'),
              _raw(53),
            ],
          });
        }),
      );
      addTearDown(bgm.close);
      const query = CatalogQuery(
        contentType: SubjectContentType.movie,
        movieScope: CatalogMovieScope.animation,
        genre: '科幻',
        region: '日本',
      );
      final seen = <String?>[];
      Future<CatalogPageResult> page([String? cursor]) => queryAnimatedFilms(
        query,
        cursor: cursor,
        films: (q, c) async {
          seen.add(c);
          expect(q, same(query));
          return CatalogPageResult(
            subjects: const [],
            nextCursor: c == null ? '2' : null,
          );
        },
        bangumi: (q, c) => bgm.queryCatalog(q, cursor: c),
      );
      final first = await page();
      expect(first.subjects.single.id, 51);
      expect(usesAnimePlaybackPolicy(first.subjects.single), isTrue);
      expect(first.hasMore, isTrue);
      final second = await page(first.nextCursor);
      expect(second.hasMore, isFalse);
      expect(seen, [null, '2']);
      expect(requests.single, containsAll(['科幻', '日本', '剧场版']));
      await expectLater(page('not-a-cursor'), throwsFormatException);
    },
  );

  test(
    'a missing supplemental provider never blocks a film page or loses filters',
    () async {
      int bgm = 0;
      Future<CatalogPageResult> load(List<String> tags) => queryAnimatedFilms(
        CatalogQuery(
          contentType: SubjectContentType.movie,
          movieScope: CatalogMovieScope.animation,
          tags: tags,
        ),
        films: (query, cursor) async =>
            const CatalogPageResult(subjects: [], nextCursor: '3'),
        bangumi: (query, cursor) async {
          bgm++;
          throw StateError('unavailable');
        },
      );
      expect((await load([])).hasMore, isTrue);
      expect((await load(['连环杀手'])).hasMore, isTrue);
      expect(bgm, 1);
    },
  );

  test(
    'strong indexed labels survive short cards without flagging ambiguous works',
    () async {
      final repo = BangumiMetadataRepository(
        client: MockClient(
          (request) async => _response({
            'total': 1,
            'data': [_raw(550)],
          }),
        ),
      );
      addTearDown(repo.close);
      for (final tag in ['里番', '肉番', '青春', '卖肉']) {
        final page = await repo.queryCatalog(
          CatalogQuery(contentType: SubjectContentType.anime, tags: [tag]),
        );
        expect(page.subjects.single.isRestricted, ['里番', '肉番'].contains(tag));
      }
    },
  );

  test(
    'movie shelves share stable film IDs, with independent facets',
    () async {
      final seen = <Map<String, String>>[];
      final client = MockClient((request) async {
        seen.add(request.url.queryParameters);
        return _response({
          'facet_version': 1,
          'subjects': [
            {
              'stable_id': 'tmdb:movie:1',
              'title': '真人剧场版',
              'genres': ['悬疑'],
            },
            {
              'stable_id': 'tmdb:movie:2',
              'title': 'A',
              'genres': ['动画', '悬疑'],
            },
            {
              'stable_id': 'tmdb:tv:3',
              'title': 'B',
              'genres': ['动画'],
            },
          ],
          'next_cursor': '4',
        });
      });
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      final page = await repo.queryCatalog(
        const CatalogQuery(
          contentType: SubjectContentType.movie,
          movieScope: CatalogMovieScope.animation,
          genre: '悬疑',
          tags: ['时间循环', '友情'],
          region: '日本',
          year: 2026,
          quarter: 2,
        ),
        cursor: '3',
      );
      expect(seen.single, {
        'sort': 'recommended',
        'genre': '悬疑',
        'animation': 'only',
        'tags': '时间循环,友情',
        'region': 'JP',
        'year': '2026',
        'quarter': '2',
        'page': '3',
      });
      expect(page.nextCursor, '4');
      expect(page.subjects.single.id, 2);
      expect(
        subjectContentTypeOf(page.subjects.single),
        SubjectContentType.movie,
      );
      expect(usesAnimePlaybackPolicy(page.subjects.single), isTrue);
      final regular = await repo.queryCatalog(
        const CatalogQuery(
          contentType: SubjectContentType.movie,
          movieScope: CatalogMovieScope.regular,
        ),
      );
      expect(seen.last['animation'], 'exclude');
      expect(regular.subjects.single.id, 1);
      expect(usesAnimePlaybackPolicy(regular.subjects.single), isFalse);
    },
  );

  test(
    'an older server cannot silently return unfiltered keyword results',
    () async {
      final client = MockClient(
        (request) async => _response({
          'subjects': [
            {'stable_id': 'tmdb:movie:1', 'title': '无关作品'},
          ],
        }),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      await expectLater(
        repo.queryCatalog(
          const CatalogQuery(
            contentType: SubjectContentType.movie,
            tags: ['侦探'],
          ),
        ),
        throwsStateError,
      );
    },
  );

  test('Bangumi combines exact tags with format, region and quarter', () async {
    final calls = <Map>[];
    final repo = BangumiMetadataRepository(
      client: MockClient((request) async {
        expect(request.url.path, '/v0/search/subjects');
        expect(request.headers.containsKey('authorization'), isFalse);
        calls.add(jsonDecode(request.body)['filter'] as Map);
        return _response({
          'total': 3,
          'data': [
            _raw(1, date: '2023-04-02'),
            _raw(2, date: '2023-08-03'),
            _raw(3, date: '2023-04-02', platform: '剧场版'),
          ],
        });
      }),
    );
    addTearDown(repo.close);
    final page = await repo.queryCatalog(
      const CatalogQuery(
        contentType: SubjectContentType.anime,
        genre: '音乐',
        tags: ['校园', '乐队', 'TV', '校园'],
        region: '日本',
        year: 2023,
        quarter: 2,
      ),
    );
    expect(calls.single['type'], [2]);
    expect(calls.single['tag'], ['音乐', '校园', '乐队', 'TV', '日本']);
    expect(calls.single['air_date'], ['>=2023-04-01', '<2023-07-01']);
    expect(calls.single['nsfw'], isFalse);
    // Indexed tags need not be present on a short summary card.
    expect(page.subjects.map((s) => s.id), [1]);
  });

  const taggedComedy = CatalogQuery(
    contentType: SubjectContentType.anime,
    genre: '喜剧',
    language: '国语',
    year: 2026,
  );

  test(
    'catalogue tag fanout is bounded and returns provider order after out-of-order completions',
    () async {
      final blocked = [for (var i = 0; i < 3; i++) Completer<void>()];
      int requests = 0, active = 0, peak = 0;
      final repo = BangumiMetadataRepository(
        clock: () => DateTime(2026, 12, 1),
        client: MockClient((request) async {
          final index = requests++;
          active++;
          if (active > peak) peak = active;
          if (index >= 1 && index <= 3) await blocked[index - 1].future;
          active--;
          return _response({
            'total': index == 3 ? 22 : 1,
            'data': [_raw(index + 1, region: '中国')],
          });
        }),
      );
      addTearDown(repo.close);
      final result = repo.queryCatalog(taggedComedy);
      await pumpEventQueue();
      final sent = requests;
      for (final gate in blocked.reversed) {
        gate.complete();
        await pumpEventQueue();
      }
      final page = await result;
      expect(sent, 4);
      expect(peak, 3);
      expect(requests, 10);
      expect(page.subjects.map((s) => s.id), List.generate(10, (i) => i + 1));
      expect(page.nextCursor, 'tagged:2026:20');
    },
  );

  test(
    'first 429 stops before parallel requests and a peer 429 takes precedence over 503',
    () async {
      for (final firstLimited in [true, false]) {
        var calls = 0;
        final repo = BangumiMetadataRepository(
          client: MockClient((request) async {
            calls++;
            if (firstLimited || calls == 3) return http.Response('', 429);
            if (calls == 2) return http.Response('', 503);
            return _response({'data': []});
          }),
        );
        addTearDown(repo.close);
        for (var retry = 0; retry < 2; retry++) {
          await expectLater(
            repo.queryCatalog(taggedComedy),
            throwsA(isA<BangumiRateLimitException>()),
          );
        }
        expect(calls, firstLimited ? 1 : 4);
      }
    },
  );

  test(
    'year and genre query the catalogue instead of the recommendation pool',
    () async {
      final seenOffsets = <String>[];
      final repo = BangumiMetadataRepository(
        client: MockClient((request) async {
          expect(request.url.path, '/v0/search/subjects');
          expect(request.headers.containsKey('authorization'), isFalse);
          final body = jsonDecode(request.body) as Map;
          expect(body['filter']['air_date'], ['>=2026-01-01', '<2027-01-01']);
          expect(body['filter']['tag'], ['科幻']);
          expect(body['sort'], 'heat');
          seenOffsets.add(request.url.queryParameters['offset']!);
          final offset = int.parse(seenOffsets.last);
          return _response({
            'total': 45,
            'data': List.generate(
              offset == 40 ? 5 : 20,
              (i) => _raw(offset + i + 1),
            ),
          });
        }),
      );
      addTearDown(repo.close);
      const query = CatalogQuery(
        contentType: SubjectContentType.anime,
        year: 2026,
        genre: '科幻',
      );
      final first = await repo.queryCatalog(query);
      final second = await repo.queryCatalog(query, cursor: first.nextCursor);
      final third = await repo.queryCatalog(query, cursor: second.nextCursor);
      expect(first.subjects, hasLength(20));
      expect(second.subjects.first.id, 21);
      expect(third.subjects, hasLength(5));
      expect(third.hasMore, isFalse);
      expect(seenOffsets, ['0', '20', '40']);
    },
  );

  test(
    'latest uses date ordering and excludes unreleased dates and movies',
    () async {
      final repo = BangumiMetadataRepository(
        clock: () => DateTime(2026, 10, 6),
        client: MockClient((request) async {
          expect(request.method, 'GET');
          expect(request.url.path, '/v0/subjects');
          expect(request.url.queryParameters['sort'], 'date');
          expect(request.url.queryParameters['year'], '2026');
          return _response({
            'total': 4,
            'data': [
              _raw(1, date: '2026-12-01'),
              _raw(2, date: '2026-10-06'),
              _raw(3, date: '2026-10-05'),
              _raw(4, platform: '剧场版'),
            ],
          });
        }),
      );
      addTearDown(repo.close);
      final result = await repo.queryCatalog(
        const CatalogQuery(
          contentType: SubjectContentType.anime,
          sort: CatalogSortMode.latest,
          year: 2026,
        ),
      );
      expect(result.subjects.map((s) => s.id), [2, 3]);
      expect(result.nextCursor, isNull);
    },
  );

  test(
    'filtered-out pages preserve cursor so later languages remain reachable',
    () async {
      final repo = BangumiMetadataRepository(
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['offset']!);
          return _response({
            'total': 100,
            'data': List.generate(
              20,
              (i) => _raw(offset + i + 1, region: offset < 80 ? '日本' : '法国'),
            ),
          });
        }),
      );
      addTearDown(repo.close);
      const query = CatalogQuery(
        contentType: SubjectContentType.anime,
        year: 2026,
        language: '其他',
      );
      final first = await repo.queryCatalog(query);
      expect(first.subjects, isEmpty);
      expect(first.hasMore, isTrue);
      final second = await repo.queryCatalog(query, cursor: first.nextCursor);
      expect(second.subjects, hasLength(20));
      expect(second.subjects.every((s) => s.language == '法语'), isTrue);
      expect(second.hasMore, isFalse);
    },
  );

  test('language index hints still fall back to untagged pages', () async {
    final tagged = <String>[];
    final repo = BangumiMetadataRepository(
      client: MockClient((request) async {
        final filter = (jsonDecode(request.body) as Map)['filter'] as Map;
        final tag = (filter['tag'] as List?)?.last as String?;
        if (tag != null) tagged.add(tag);
        return _response({
          'total': 1,
          'data': [
            if (tag != null)
              _raw(1, region: '中国')
            else
              {
                ..._raw(2, region: '国漫'),
                'tags': [],
                'meta_tags': ['国漫'],
              },
          ],
        });
      }),
    );
    addTearDown(repo.close);
    const query = CatalogQuery(
      contentType: SubjectContentType.anime,
      year: 2026,
      language: '国语',
    );
    final first = await repo.queryCatalog(query);
    expect(tagged, containsAll(['中国', '国产', '国创']));
    expect(first.subjects.single.id, 1);
    expect(first.nextCursor, 'search:2026:0');
    final second = await repo.queryCatalog(query, cursor: first.nextCursor);
    expect(second.subjects.single.id, 2);
    expect(second.hasMore, isFalse);
  });

  test(
    'latest walks backwards into the prior year after the current year',
    () async {
      final years = <String>[];
      final repo = BangumiMetadataRepository(
        clock: () => DateTime(2026, 10, 6),
        client: MockClient((request) async {
          final year = request.url.queryParameters['year']!;
          years.add(year);
          return _response({
            'total': 20,
            'data': List.generate(
              20,
              (i) => _raw(int.parse(year) * 100 + i, date: '$year-01-01'),
            ),
          });
        }),
      );
      addTearDown(repo.close);
      const query = CatalogQuery(
        contentType: SubjectContentType.anime,
        sort: CatalogSortMode.latest,
      );
      final first = await repo.queryCatalog(query);
      final second = await repo.queryCatalog(query, cursor: first.nextCursor);
      expect(years, ['2026', '2025']);
      expect(first.subjects.first.year, '2026');
      expect(second.subjects.first.year, '2025');
    },
  );

  test(
    'query and strict calendar failures are not reported as no works',
    () async {
      final repo = BangumiMetadataRepository(
        client: MockClient((_) async => http.Response('unavailable', 503)),
      );
      addTearDown(repo.close);
      await expectLater(
        repo.queryCatalog(
          const CatalogQuery(contentType: SubjectContentType.anime, year: 2026),
        ),
        throwsStateError,
      );
      await expectLater(repo.weeklySchedule(strict: true), throwsStateError);
    },
  );

  test(
    'calendar preserves current long-running works and provider weekdays',
    () async {
      final repo = BangumiMetadataRepository(
        client: MockClient(
          (_) async => _response([
            {
              'weekday': {'id': 2},
              'items': [
                {
                  'id': 10,
                  'name_cn': '仍在放送',
                  'air_date': '2011-01-01',
                  'eps': 100,
                },
              ],
            },
            {
              'weekday': {'id': 8},
              'items': [
                {'id': 20, 'name_cn': '无效星期'},
              ],
            },
          ]),
        ),
      );
      addTearDown(repo.close);
      final result = await repo.weeklySchedule(strict: true);
      expect(result[2]!.single.id, 10);
      expect(result[2]!.single.status, '连载中');
      expect(result.values.expand((items) => items), hasLength(1));
    },
  );

  test(
    'backend catalogue sends all query parameters and preserves cursor',
    () async {
      final client = MockClient((request) async {
        expect(request.url.path, '/api/v3/catalog/discover/tv');
        expect(request.url.queryParameters, {
          'sort': 'latest',
          'genre': '日剧',
          'year': '2026',
          'language': '日语',
          'page': '4',
        });
        return _response({
          'subjects': [
            {
              'stable_id': 'tmdb:tv:1',
              'title': '真人剧集',
              'genres': ['剧情'],
            },
            {
              'stable_id': 'tmdb:tv:2',
              'title': '混入动画',
              'genres': ['动画', '剧情'],
            },
          ],
          'next_cursor': '5',
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: client,
      );
      final result = await repository.queryCatalog(
        const CatalogQuery(
          contentType: SubjectContentType.series,
          sort: CatalogSortMode.latest,
          genre: '日剧',
          language: '日语',
          year: 2026,
        ),
        cursor: '4',
      );
      expect(result.subjects.single.id, 1);
      expect(result.nextCursor, '5');
    },
  );

  test('backend missing discovery endpoint is not an empty result', () async {
    final client = MockClient((_) async => http.Response('not found', 404));
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://catalog.example',
      client: client,
    );
    await expectLater(
      repository.queryCatalog(
        const CatalogQuery(contentType: SubjectContentType.series),
      ),
      throwsStateError,
    );
  });

  test('language filters recognize ISO codes without guessing from title', () {
    for (final pair in [
      ('ja', '日语'),
      ('en', '英语'),
      ('ko', '韩语'),
      ('zh-CN', '国语'),
      ('cn', '国语'),
    ]) {
      final subject = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'language': pair.$1,
      });
      expect(matchesCatalogLanguage(subject, pair.$2), isTrue);
      expect(matchesCatalogLanguage(subject, '其他'), isFalse);
    }
    expect(
      matchesCatalogLanguage(
        AnimeSubject.fromJson({..._subject.toJson(), 'language': 'fr'}),
        '其他',
      ),
      isTrue,
    );
    expect(
      matchesCatalogLanguage(
        AnimeSubject.fromJson({..._subject.toJson(), 'language': '未知'}),
        '其他',
      ),
      isFalse,
    );
  });
}

const _subject = AnimeSubject(
  id: 1,
  title: 'Test',
  originalTitle: 'Test',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-10-01',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);
