import 'dart:async';
import 'dart:convert';

import 'package:anime/src/catalog/catalog_detail.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('direct public Bangumi backup', () {
    final card = _bangumiSubject(
      316247,
    ).copyWith(totalEpisodes: 2, summary: '海报已有的简介');
    const first = {'id': 994750, 'type': 0, 'sort': 39};
    const second = {'id': 994751, 'type': 0, 'sort': 40};
    final chapters = {
      'id': card.id,
      'type': 2,
      'eps': [
        second,
        first,
        {'id': 88, 'type': 1, 'sort': 1},
      ],
    };
    Future<AnimeDetailBundle?> request(
      Future<http.Response> Function(http.Request) relay,
      Future<http.Response> Function(http.Request) direct,
    ) {
      final client = MockClient(relay);
      final bgm = BangumiMetadataRepository(
        client: MockClient(direct),
        publicMetadataToken: 'fixture',
      );
      addTearDown(client.close);
      addTearDown(bgm.close);
      return ZelunaBackendCatalogRepository(
        baseUrl: defaultPlaybackBackendEndpoint,
        client: client,
      ).detail(card, bangumi: bgm);
    }

    test('an aired special cannot become a missing regular episode', () async {
      final regular = {...first, 'sort': 1};
      final special = {...second, 'sort': 2, 'type': 1, 'status': 'Air'};
      Future<AnimeDetailBundle?> read(Map<String, Object?> change) => request(
        (_) async => http.Response('', 503),
        (_) async => _jsonResponse({
          ...chapters,
          'eps': [
            regular,
            {...special, ...change},
          ],
        }),
      );
      final result = (await read({}))!;
      expect(result.episodes.single.id, 994750);
      expect(result.episodes.single.number, 1);
      expect(result.subject.totalEpisodes, 2);
      expect(verifiedBangumiEpisodes(card, result.episodes), isFalse);
      for (final bad in [
        {'id': 994750},
        {'status': 'NA'},
        {'sort': 3},
        {'type': 2},
        {'subject_id': 99},
      ]) {
        expect(await read(bad), isA<CatalogDetailPending>());
      }
    });

    testWidgets('a stalled relay can lose to complete anonymous chapters', (
      tester,
    ) async {
      final stalled = Completer<http.Response>();
      http.Request? backup;
      final detail = request((_) => stalled.future, (req) async {
        backup = req;
        return _jsonResponse(chapters);
      });
      await tester.pump(const Duration(milliseconds: 300));
      expect(backup, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(backup?.url.toString(), 'https://api.bgm.tv/subject/316247/ep');
      expect(backup?.headers.containsKey('authorization'), isFalse);
      final eps = (await detail)!.episodes;
      expect(eps.map((e) => e.number), [39, 40]);
      expect(eps.map((e) => e.displayNumber), [1, 2]);
      expect(eps.first.stableKey, 'bangumi:316247:episode:994750');
      stalled.complete(http.Response('', 503));
      await tester.pump();
    });

    test(
      'invalid ownership, fractions, duplicates and missing slots stay pending',
      () async {
        for (final bad in [
          {...chapters, 'id': 7},
          {...chapters, 'type': 3},
          {
            ...chapters,
            'eps': [first],
          },
          for (final change in [
            {'id': 994750},
            {'id': 0},
            {'sort': 40.5},
            {'sort': 41},
            {'subject_id': 8},
            {'ep': 1},
          ])
            {
              ...chapters,
              'eps': [
                first,
                {...second, ...change},
              ],
            },
        ]) {
          var calls = 0;
          final result = await request((_) async => http.Response('', 503), (
            _,
          ) async {
            calls++;
            return _jsonResponse(bad);
          });
          expect(calls, 1);
          expect(result, isA<CatalogDetailPending>());
          expect(result!.episodes, isEmpty);
        }
      },
    );

    test(
      'a fast response, denial or invalid identity never starts a second request',
      () async {
        var calls = 0;
        Future<http.Response> direct(http.Request _) async {
          calls++;
          return _jsonResponse(chapters);
        }

        for (final status in [403, 429]) {
          expect(
            await request((_) async => http.Response('', status), direct),
            isA<CatalogDetailPending>(),
          );
        }
        await expectLater(
          request(
            (_) async => _jsonResponse({'stable_id': 'bangumi:7'}),
            direct,
          ),
          throwsA(isA<CatalogDetailFormatException>()),
        );
        final valid = await request(
          (_) async => _jsonResponse({
            'stable_id': card.identityKey,
            'title': 'TV',
            'total_episodes': 2,
            'detail_complete': true,
            'episodes': [
              {
                'number': 39,
                'source_episode_id': 994750,
                'season_episode_number': 1,
              },
              {
                'number': 40,
                'source_episode_id': 994751,
                'season_episode_number': 2,
              },
            ],
          }),
          direct,
        );
        expect(valid!.episodes.first.number, 39);
        expect(valid.subject.summary, card.summary);
        expect(calls, 0);
      },
    );
  });

  group('catalogue episode ownership', () {
    Future<AnimeDetailBundle?> read(
      List<Map<String, Object?>> rows, {
      String id = 'bangumi:702',
      bool sparse = false,
      bool series = false,
      Map<String, Object?> extra = const {},
    }) async {
      final base = {'stable_id': id, 'title': '同名作品'};
      final client = MockClient((request) async {
        if (!request.url.path.endsWith(id)) {
          return _jsonResponse([
            {...base, if (!series) 'platform': '剧场版'},
          ]);
        }
        return _jsonResponse({
          ...base,
          ...extra,
          if (!sparse && !series) 'platform': '剧场版',
          'episodes': rows,
          'detail_complete': true,
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final kind = series
          ? SubjectContentType.series
          : SubjectContentType.movie;
      return repository.detail((await repository.home(kind)).single);
    }

    const main = {'number': 1, 'source_episode_id': 777};
    const bonus = {'number': 2, 'source_episode_id': 888};
    final invalid = throwsA(isA<CatalogDetailFormatException>());
    test(
      'a complete response is not proof that episode 3 starts a season',
      () async {
        for (final (season, total, display) in [
          (1, 4, [3, 4]),
          (1, 2, [3, 4]),
          (2, 0, [3, 4]),
          (2, 4, [3, 4]),
          (2, 2, [1, 2]),
        ]) {
          final detail = (await read(
            [
              for (final n in [3, 4]) {'number': n, 'season_number': season},
            ],
            id: 'tmdb:tv:42',
            series: true,
            extra: {'total_episodes': total},
          ))!;
          expect(
            detail.episodes.map((e) => e.displayNumber),
            display,
            reason: 'season $season, declared total $total',
          );
          expect(detail.episodes.map((e) => e.number), [3, 4]);
        }
      },
    );
    test('a contradictory owner never inherits the requested title', () async {
      for (final (id, field, series) in [
        ('bangumi:702', 'subject_id', false),
        ('tmdb:tv:702', 'show_id', true),
      ]) {
        for (final key in [field, 'provider_id']) {
          await expectLater(
            read([main], id: id, series: series, extra: {key: 703}),
            invalid,
            reason: '$id $key',
          );
        }
        await expectLater(
          read(
            [
              {...main, field: '703'},
            ],
            id: id,
            series: series,
          ),
          invalid,
        );
        final own = await read(
          [
            {...main, field: '702'},
          ],
          id: id,
          series: series,
          extra: {'provider_id': 702},
        );
        expect(own!.episodes.single.number, 1);
      }
    });

    test(
      'explicit cross-title keys fail even with optional whitespace',
      () async {
        for (final key in [
          'bangumi:70:episode:777',
          'bangumi:7020:episode:777',
          ' bangumi:703:episode:777 ',
          ' tmdb:tv:702:s1e1 ',
        ]) {
          await expectLater(
            read([
              {...main, 'source_episode_id': key},
            ]),
            invalid,
            reason: key,
          );
        }
        for (final key in ['bangumi:702', 'bangumi:702:episode:777', '777']) {
          expect(
            (await read([
              {...main, 'source_episode_id': key},
            ]))!.episodes.single.number,
            1,
          );
        }
      },
    );

    test(
      'a second season-relative field cannot contradict a TMDB episode',
      () async {
        const row = {
          'number': 11,
          'season_number': 2,
          'episode_number': 1,
          'source_episode_id': 'tmdb:tv:42:s2e1',
        };
        await expectLater(
          read(
            [
              {...row, 'season_episode_number': 2},
            ],
            id: 'tmdb:tv:42',
            series: true,
          ),
          invalid,
        );
        final match = await read(
          [
            {...row, 'season_episode_number': 1},
          ],
          id: 'tmdb:tv:42',
          series: true,
        );
        expect(match!.episodes.single.number, 11);
      },
    );

    test('a film never borrows the id of another catalogue slot', () async {
      await expectLater(read([bonus]), invalid);
      await expectLater(read([bonus], sparse: true), invalid);
      await expectLater(
        read([
          main,
          {...main, 'source_episode_id': 999},
        ]),
        invalid,
      );
      for (final key in [
        'number',
        'source_number',
        'sort',
        'ep',
        'episode_number',
        'season_episode_number',
      ]) {
        await expectLater(
          read([
            {...main, key: 2},
          ]),
          invalid,
          reason: key,
        );
      }
    });

    test('the explicit slot wins over order and a sparse detail', () async {
      for (final sparse in [true, false]) {
        for (final rows in [
          [main, bonus],
          [bonus, main],
          [main, main],
        ]) {
          final bundle = (await read(rows, sparse: sparse))!;
          expect(
            subjectContentTypeOf(bundle.subject),
            SubjectContentType.movie,
          );
          expect(bundle.episodes.single.id, 777);
          expect(bundle.episodes.single.number, 1);
          expect(bundle.episodes.single.stableKey, 'bangumi:702:episode:777');
        }
      }
    });

    test(
      'an explicit provider id cannot describe another show or episode',
      () async {
        const episode = {'number': 11, 'season_number': 2, 'episode_number': 1};
        for (final foreign in [
          'tmdb:tv:43:s2e1',
          'tmdb:tv:420:episode:123',
          'bangumi:42:episode:123',
          'tmdb:tv:42:s1e1',
          'tmdb:tv:42:s2e2',
          'tmdb:movie:42',
        ]) {
          await expectLater(
            read(
              [
                {...episode, 'source_episode_id': foreign},
              ],
              id: 'tmdb:tv:42',
              series: true,
            ),
            invalid,
            reason: foreign,
          );
        }
        await expectLater(
          read([
            {...main, 'source_episode_id': 'tmdb:movie:82'},
          ], id: 'tmdb:movie:42'),
          invalid,
        );
        for (final legacy in [
          null,
          123,
          'tmdb:tv:42:s2e1',
          'tmdb:tv:42',
          'tmdb:tv:42:episode:123',
        ]) {
          final bundle = (await read(
            [
              {...episode, 'source_episode_id': legacy},
            ],
            id: 'tmdb:tv:42',
            series: true,
          ))!;
          expect(bundle.episodes.single.number, 11);
          expect(bundle.episodes.single.seasonNumber, 2);
          expect(bundle.episodes.single.seasonEpisodeNumber, 1);
        }
      },
    );
  });

  test(
    'sparse regional and community tags cannot reverse a known genre',
    () async {
      for (final (id, known, sparse) in [
        ('bangumi:51', false, {'region': 'CN'}),
        ('bangumi:52', false, {'language': 'ja'}),
        (
          'tmdb:movie:53',
          false,
          {
            'tags': ['日漫'],
          },
        ),
        (
          'tmdb:movie:54',
          true,
          {
            'tags': ['真人版'],
          },
        ),
      ]) {
        Map<String, Object> genre(bool animated) => id.startsWith('bangumi:')
            ? {'bangumi_type': animated ? 2 : 6}
            : {
                'genre_ids': [animated ? 16 : 18],
              };
        final base = {'stable_id': id, 'title': '同名电影', 'platform': '剧场版'};
        var correction = false;
        final client = MockClient(
          (request) async => _jsonResponse(
            request.url.path.endsWith(id)
                ? {
                    ...base,
                    ...sparse,
                    if (correction) ...genre(!known),
                    'detail_complete': true,
                  }
                : [
                    {...base, ...genre(known)},
                  ],
          ),
        );
        addTearDown(client.close);
        final repo = ZelunaBackendCatalogRepository(
          baseUrl: 'https://backend.example',
          client: client,
        );
        final card = (await repo.home(SubjectContentType.movie)).single;
        for (final update in [false, true]) {
          correction = update;
          final result = (await repo.detail(card))!;
          expect(result.subject.identityKey, card.identityKey);
          expect(result.subject.animation, correction ? !known : known);
          expect(
            usesAnimationSources(result.subject),
            correction ? !known : known,
          );
          expect(result.episodes.single.number, 1);
        }
      }
    },
  );

  test(
    'a sparse detail cannot erase the film classification on its card',
    () async {
      for (final known in [true, false]) {
        for (final correction in [false, true]) {
          final client = MockClient((request) async {
            final row = {'stable_id': 'tmdb:movie:70', 'title': '电影七十'};
            return _jsonResponse(
              request.url.path.endsWith('tmdb:movie:70')
                  ? {
                      ...row,
                      'genre_ids': [if (correction) known ? 18 : 16],
                      'detail_complete': true,
                    }
                  : [
                      {
                        ...row,
                        'genre_ids': [known ? 16 : 18],
                      },
                    ],
            );
          });
          addTearDown(client.close);
          final repo = ZelunaBackendCatalogRepository(
            baseUrl: 'https://backend.example',
            client: client,
          );
          final card = (await repo.home(SubjectContentType.movie)).single;
          final detail = await repo.detail(card);
          expect(detail!.subject.animation, correction ? !known : known);
          expect(detail.subject.identityKey, card.identityKey);
          expect(
            subjectContentTypeOf(detail.subject),
            SubjectContentType.movie,
          );
          expect(detail.episodes.single.number, 1);
        }
      }
    },
  );

  test(
    'catalogue animation evidence survives home, storage and detail refresh',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse([
          {
            'stable_id': 'tmdb:movie:1',
            'title': '作品 A',
            'genre_ids': [16, 28],
          },
          {
            'stable_id': 'tmdb:movie:2',
            'title': '作品 B',
            'genres': [
              {'id': 16, 'name': 'アニメーション'},
            ],
          },
          {
            'stable_id': 'tmdb:movie:3',
            'title': '动画电影',
            'genres': ['剧情'],
            'genre_ids': [18],
            'tags': ['日漫'],
          },
          {
            'stable_id': 'bangumi:4',
            'title': '真人改编',
            'platform': '劇場版',
            'bangumi_type': 6,
          },
          {
            'stable_id': 'bangumi:5',
            'title': '猫',
            'platform': '剧场版',
            'bangumi_type': 2,
          },
          {
            'stable_id': 'tmdb:movie:6',
            'title': '国漫',
            'genres': ['动画片'],
          },
        ]),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final page = await repo.home(SubjectContentType.movie);
      expect(page, hasLength(6));
      for (final (i, subject) in page.indexed) {
        for (final row in [
          subject,
          AnimeSubject.fromJson(subject.copyWith(status: 'ok').toJson()),
        ]) {
          expect(subjectContentTypeOf(row), SubjectContentType.movie);
          expect(
            usesAnimationSources(row),
            ![2, 3].contains(i),
            reason: row.title,
          );
          expect(
            row.categories.any((value) => value.name.contains('{')),
            isFalse,
          );
        }
      }
    },
  );

  test('anime release formats survive a film catalogue round trip', () async {
    final client = MockClient(
      (_) async => _jsonResponse([
        {'stable_id': 'tmdb:movie:21', 'title': '夜行', 'platform': 'OVA'},
        {
          'stable_id': 'tmdb:movie:22',
          'title': '海边',
          'genres': ['OAD'],
        },
        {
          'stable_id': 'tmdb:movie:23',
          'title': '舞台',
          'platform': 'OVA',
          'genres': ['真人版'],
        },
        {
          'stable_id': 'tmdb:movie:24',
          'title': 'SP',
          'tags': ['ONA'],
        },
        {
          'stable_id': 'tmdb:movie:25',
          'title': '短篇',
          'platform': 'OVA',
          'genre_ids': [18],
        },
        {
          'stable_id': 'bangumi:26',
          'title': '剧场',
          'platform': '剧场版',
          'bangumi_type': 6,
          'genres': ['OVA'],
        },
      ]),
    );
    addTearDown(client.close);
    final repo = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    final rows = await repo.home(SubjectContentType.movie);
    for (final row in rows) {
      expect(subjectContentTypeOf(row), SubjectContentType.movie);
    }
    expect(
      rows.map((s) => usesAnimationSources(AnimeSubject.fromJson(s.toJson()))),
      [true, true, false, false, false, false],
    );
  });

  test(
    'genre evidence outranks tags and source defaults on older cards',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse([
          {
            'stable_id': 'tmdb:movie:7',
            'title': '动画原片',
            'genres': ['动画'],
            'tags': ['真人版'],
          },
          {
            'stable_id': 'bangumi:8',
            'platform': '剧场版',
            'title': '真人翻拍',
            'genres': ['真人电影'],
            'tags': ['动漫'],
          },
          {
            'stable_id': 'tmdb:movie:9',
            'title': '数字标签',
            'tags': ['16'],
          },
          {
            'stable_id': 'tmdb:movie:10',
            'title': '动画',
            'genres': ['动画'],
            'tags': ['真人'],
          },
        ]),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final rows = await repo.home(SubjectContentType.movie);
      expect(rows.map(usesAnimationSources), [true, false, false, true]);
    },
  );

  test(
    'non-finite rating strings do not poison a cacheable catalogue page',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse([
          for (final (i, value) in [
            'NaN',
            'Infinity',
            '-Infinity',
            '1e999',
            '7.5',
            9,
          ].indexed)
            {'stable_id': 'bangumi:${i + 1}', 'title': '作品$i', 'rating': value},
        ]),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final page = await repo.home(SubjectContentType.anime);
      expect(page.map((s) => s.ratingScore), [
        null,
        null,
        null,
        null,
        7.5,
        9.0,
      ]);
      expect(jsonDecode(jsonEncode(page)), hasLength(6));
    },
  );

  test(
    'shared tag cleanup is scoped to each title, preserving spelling and category fallback',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse([
          for (final id in [1, 2])
            {
              'stable_id': 'bangumi:$id',
              'title': '作品$id',
              'aliases': [if (id == 1) ' 精选 ', if (id == 2) 'tag'],
              'genres': ['精选', 'Drama', '年代', '优选', '迷你剧', 'DRAMA', '2023年'],
              'tags': [
                '  tAg ',
                'TaG',
                'Drama',
                '动画!',
                '  2025年12月  ',
                '~临时',
                'A',
                'TV',
              ],
              'region': 'JP',
            },
        ]),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final page = await repo.home(SubjectContentType.anime);
      expect(page.first.tags.map((t) => t.name), [
        'tAg',
        'Drama',
        '动画!',
        'TV',
        '年代',
        '优选',
        '迷你剧',
        '日漫',
      ]);
      expect(page.last.tags.map((t) => t.name), [
        'Drama',
        '动画!',
        'TV',
        '精选',
        '年代',
        '优选',
        '迷你剧',
        '日漫',
      ]);
      expect(page.last.categories.map((c) => c.name), [
        '精选',
        'Drama',
        '年代',
        '优选',
      ]);
    },
  );

  test(
    'search outages and malformed responses stay distinct from empty results',
    () async {
      final responses = [
        http.Response('Unavailable', 503),
        _jsonResponse({'subjects': []}),
        http.Response('invalid', 200),
        _jsonResponse([]),
      ];
      final client = MockClient((_) async => responses.removeAt(0));
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      await expectLater(repo.search('movie'), throwsA(isA<StateError>()));
      await expectLater(repo.search('movie'), throwsA(isA<FormatException>()));
      await expectLater(repo.search('movie'), throwsA(isA<FormatException>()));
      expect(await repo.search('movie'), isEmpty);
    },
  );

  test(
    'search distinguishes entirely invalid items from a valid empty filtered scope',
    () async {
      final responses = [
        _jsonResponse([
          null,
          {'title': '缺少标识'},
        ]),
        _jsonResponse([
          null,
          {'stable_id': 'tmdb:movie:1', 'title': '电影'},
        ]),
      ];
      final client = MockClient((_) async => responses.removeAt(0));
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      await expectLater(
        repository.search('X'),
        throwsA(isA<FormatException>()),
      );
      expect(
        await repository.search('X', scope: SubjectContentType.anime),
        isEmpty,
      );
    },
  );

  test(
    'scoped searches cover all compatible providers and filter legacy replies',
    () async {
      final queries = <Map<String, String>>[];
      final client = MockClient((request) async {
        queries.add(request.url.queryParameters);
        return _jsonResponse([
          {'stable_id': 'tmdb:tv:42', 'title': '剧集'},
          {
            'stable_id': 'tmdb:tv:43',
            'title': '电视动画',
            'genres': ['Animation'],
          },
          {'stable_id': 'bangumi:44', 'title': '动画电影', 'platform': '剧场版'},
          {'stable_id': 'tmdb:movie:45', 'title': '电影'},
          {'stable_id': 'bangumi:46', 'title': '番剧'},
        ]);
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final all = await repository.search(' 主题 ');
      expect(all, hasLength(5));
      expect(all[2].platform, '剧场版');
      expect(all[3].platform, '电影');
      for (final (scope, expected) in [
        (SubjectContentType.anime, [43, 46]),
        (SubjectContentType.series, [42]),
        (SubjectContentType.movie, [44, 45]),
      ]) {
        final items = await repository.search('主题', scope: scope);
        expect(items.map((item) => item.id), expected);
      }
      expect(queries.map((row) => (row['category'], row['content_type'])), [
        (null, 'anime,tv,movie'),
        ('anime', 'anime,tv'),
        ('tv', 'tv'),
        ('movie', 'anime,movie'),
      ]);
      expect(queries.map((row) => row['query']), everyElement('主题'));
      expect(queries.map((row) => row['limit']), everyElement('60'));
    },
  );

  test(
    'mismatched subject details cannot replace the requested title',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse({
          'stable_id': 'bangumi:316247',
          'title': '另一部作品',
          'detail_complete': true,
          'episodes': [_episodeJson(number: 1, title: '第一集')],
        }),
      );
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      await expectLater(
        repository.detail(_bangumiSubject()),
        throwsA(isA<CatalogDetailFormatException>()),
      );
    },
  );

  test(
    'invalid episode rows cannot inherit a position or create placeholders',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '分集缺失',
          'total_episodes': 2,
          'detail_complete': true,
          'episodes': [
            {'title': '未提供编号'},
            {'number': 'bad'},
          ],
        }),
      );
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      await expectLater(
        repository.detail(_bangumiSubject()),
        throwsA(isA<CatalogDetailFormatException>()),
      );
    },
  );

  test(
    'bad detail envelopes do not fall through to offline placeholders',
    () async {
      final responses = [
        http.Response('malformed', 200),
        _jsonResponse([]),
        _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '异常',
          'episodes': {'number': 1},
          'detail_complete': true,
        }),
        _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '异常',
          'episodes': [
            {'number': 1.5},
          ],
        }),
      ];
      final client = MockClient((_) async {
        if (responses.isEmpty) throw http.ClientException('offline');
        return responses.removeAt(0);
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      while (responses.isNotEmpty) {
        await expectLater(
          repository.detail(_bangumiSubject()),
          throwsA(isA<CatalogDetailFormatException>()),
        );
      }
      expect(await repository.detail(_bangumiSubject()), isNull);
    },
  );

  test(
    'mixed detail rows preserve only explicitly numbered episodes',
    () async {
      final client = MockClient(
        (_) async => _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '部分分集',
          'episodes': [
            {'title': '未提供编号'},
            {'number': 1.5},
            {'number': '39', 'source_episode_id': '129'},
          ],
        }),
      );
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail = await repository.detail(_bangumiSubject());
      expect(detail!.episodes.single.number, 39);
      expect(detail.episodes.single.id, 129);
    },
  );

  for (final complete in [false, true]) {
    test(
      'split season honours local totals only with complete coverage ($complete)',
      () async {
        final client = MockClient(
          (_) async => _jsonResponse({
            'stable_id': 'bangumi:590786',
            'title': '分割放送',
            'detail_complete': complete,
            'total_episodes': complete ? 12 : 50,
            'episodes': [
              for (int i = 1; i <= (complete ? 12 : 2); i++)
                {'number': 38 + i, 'season_episode_number': i},
            ],
          }),
        );
        addTearDown(client.close);
        final repository = ZelunaBackendCatalogRepository(
          baseUrl: 'https://backend.example',
          client: client,
        );
        final detail = await repository.detail(_bangumiSubject());
        expect(detail!.subject.totalEpisodes, complete ? 12 : 50);
        expect(detail.episodes.first.number, 39);
        expect(detail.episodes.first.displayNumber, 1);
      },
    );
  }

  test('后端目录把稳定 ID 映射为客户端作品身份', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/home/tv');
      expect(request.url.queryParameters['limit'], '240');
      return _jsonResponse([
        {
          'stable_id': 'tmdb:tv:42',
          'title': '测试剧集',
          'original_title': 'Test Series',
          'summary': '简介',
          'cover_url': 'https://img.example/poster.jpg',
          'banner_url': 'https://img.example/backdrop.jpg',
          'date': '2026-01-01',
          'language': 'zh',
          'region': 'CN',
          'status': 'Returning Series',
          'genres': ['剧情'],
          'total_episodes': 12,
          'rating': 8.5,
          'rating_count': 100,
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final subjects = await repository.home(SubjectContentType.series);

    expect(subjects, hasLength(1));
    expect(subjects.single.id, 42);
    expect(subjects.single.source, 'tmdb:series:42');
    expect(stableSubjectId(subjects.single), 'tmdb:tv:42');
    expect(subjects.single.categories.single.name, '剧情');
  });

  test('首页候选保留服务端榜单证据且兼容时间戳', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/home/movie');
      expect(request.url.queryParameters['limit'], '240');
      return _jsonResponse([
        {
          'stable_id': 'tmdb:movie:99',
          'title': '榜单电影',
          'genres': ['科幻'],
          'external_ids': {'imdb': 'tt1234567'},
          'ranking': {
            'batchId': 'tmdb:movie:1770000000123',
            'rankedAt': 1770000000.123,
            'globalScore': 0.875,
            'lists': [
              {'provider': 'tmdb', 'kind': 'trending_week', 'rank': 2},
              {'provider': 'tmdb', 'kind': 'popular', 'rank': 5},
              {'provider': '', 'kind': 'invalid', 'rank': 1},
              {'provider': 'tmdb', 'kind': 'invalid', 'rank': 0},
            ],
          },
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final candidates = await repository.homeCandidates(
      SubjectContentType.movie,
    );

    expect(candidates, hasLength(1));
    final candidate = candidates.single;
    expect(candidate.subject.title, '榜单电影');
    expect(candidate.contentType, SubjectContentType.movie);
    expect(candidate.evidence.batchId, 'tmdb:movie:1770000000123');
    expect(
      candidate.evidence.rankedAt,
      DateTime.fromMillisecondsSinceEpoch(1770000000123, isUtc: true),
    );
    expect(candidate.evidence.globalScore, 0.875);
    expect(candidate.evidence.lists, hasLength(2));
    expect(candidate.evidence.lists.first.provider, 'tmdb');
    expect(candidate.evidence.lists.first.kind, 'trending_week');
    expect(candidate.evidence.lists.first.rank, 2);
    expect(candidate.externalIds, {'imdb': 'tt1234567'});
  });

  test('旧 home 接口保持只返回作品的兼容行为', () async {
    final client = MockClient((request) async {
      return _jsonResponse([
        {
          'stable_id': 'bangumi:123',
          'title': '兼容动画',
          'genres': const [],
          'ranking': {
            'batchId': 'bangumi:anime:test',
            'rankedAt': '2026-08-09T00:00:00Z',
            'globalScore': 0.9,
            'lists': const [],
          },
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final subjects = await repository.home(SubjectContentType.anime);

    expect(subjects, hasLength(1));
    expect(subjects.single.title, '兼容动画');
  });
  test('客户端不会缓存后台返回的轻量目录记录', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '测试动画',
        'summary': '',
        'genres': const [],
        'total_episodes': 0,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    expect(await repository.detail(_bangumiSubject()), isNull);
  });

  test('后台只返回部分真实分集时保留已加载分集和总集数', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '分批加载的动画',
        'genres': const ['剧情'],
        'total_episodes': 1350,
        'episodes': [
          _episodeJson(number: 39, title: '第三十九集'),
          _episodeJson(number: 40, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.totalEpisodes, 1350);
    expect(detail.episodes.map((episode) => episode.number), [39, 40]);
    expect(detail.episodes.map((episode) => episode.title), ['第三十九集', '第四十集']);
  });

  test('后台部分详情没有声明总集数时不把窗口末集误报成总集数', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '未完成详情',
        'genres': const [],
        'total_episodes': 0,
        'episodes': [
          _episodeJson(number: 39, title: '第三十九集'),
          _episodeJson(number: 40, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.totalEpisodes, 0);
    expect(detail.episodes.map((episode) => episode.displayNumber), [39, 40]);
  });

  test('有季号但缺少季内集号时不会把绝对集号改成第一二集', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'tmdb:tv:42',
        'title': '跨季测试剧集',
        'genres': const [],
        'total_episodes': 40,
        'episodes': [
          _episodeJson(number: 39, season: 2, title: '第三十九集'),
          _episodeJson(number: 40, season: 2, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 42,
      title: '跨季测试剧集',
      originalTitle: 'Seasoned Test Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:42',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes.map((episode) => episode.number), [39, 40]);
    expect(detail.episodes.map((episode) => episode.seasonEpisodeNumber), [
      null,
      null,
    ]);
  });

  test(
    'Bangumi source episode id keeps detail and metadata episode identity aligned',
    () async {
      final client = MockClient((request) async {
        return _jsonResponse({
          'stable_id': 'bangumi:316247',
          'title': 'Re:Zero part two',
          'genres': const [],
          'total_episodes': 50,
          'episodes': [
            {
              'number': 39,
              'source_episode_id': '994750',
              'season_episode_number': 1,
              'title': 'Part episode 1',
            },
          ],
          'detail_complete': false,
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail = await repository.detail(_bangumiSubject(316247));
      expect(detail, isNotNull);
      expect(
        detail!.episodes.single.stableKey,
        'bangumi:316247:episode:994750',
      );
      expect(detail.episodes.single.id, 994750);
    },
  );

  test(
    'complete local Bangumi split part exposes local total while preserving source numbers',
    () async {
      final client = MockClient((request) async {
        return _jsonResponse({
          'stable_id': 'bangumi:316247',
          'title': 'Re:Zero part two',
          'genres': const [],
          'total_episodes': 50,
          'episodes': [
            for (var index = 1; index <= 12; index++)
              {
                'number': index + 38,
                'source_episode_id': '${994749 + index}',
                'season_episode_number': index,
                'title': 'Part episode $index',
              },
          ],
          'detail_complete': false,
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail = await repository.detail(_bangumiSubject(316247));
      expect(detail, isNotNull);
      expect(detail!.subject.totalEpisodes, 12);
      expect(detail.episodes.map((episode) => episode.number), [
        for (var index = 39; index <= 50; index++) index,
      ]);
      expect(detail.episodes.map((episode) => episode.displayNumber), [
        for (var index = 1; index <= 12; index++) index,
      ]);
    },
  );

  test(
    'offline fallback preserves local placeholder count and identities',
    () async {
      final subject = _bangumiSubject().copyWith(totalEpisodes: 12);
      final client = MockClient(
        (_) async => throw http.ClientException('offline'),
      );
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail =
          await repo.detail(subject) ?? CatalogOfflineDetail(subject);
      expect(detail, isA<CatalogOfflineDetail>());
      expect(detail.episodes, hasLength(12));
      expect(detail.episodes.first.id, subject.id * 1000 + 1);
      expect(detail.episodes.last.number, 12);
      expect(detail.episodes.every((e) => e.subjectId == subject.id), isTrue);
    },
  );

  test(
    'online incomplete or transient detail replies preserve known totals without guessing numbers',
    () async {
      final responses = [
        _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '分割篇',
          'total_episodes': 12,
          'episodes': [],
        }),
        _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '分割篇',
          'total_episodes': 0,
          'episodes': [],
        }),
        http.Response('temporarily unavailable', 503),
      ];
      final client = MockClient((_) async => responses.removeAt(0));
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final subject = _bangumiSubject().copyWith(totalEpisodes: 50);
      for (final total in [12, 50, 50]) {
        final detail = await repo.detail(subject);
        expect(detail, isA<CatalogDetailPending>());
        expect(detail!.subject.totalEpisodes, total);
        expect(detail.episodes, isEmpty);
      }
    },
  );

  testWidgets(
    'a 14-second upstream detail remains in flight beyond the search timeout',
    (tester) async {
      final client = MockClient((_) async {
        await Future<void>.delayed(const Duration(seconds: 14));
        return _jsonResponse({
          'stable_id': 'bangumi:590786',
          'title': '分割篇',
          'total_episodes': 12,
          'detail_complete': true,
          'episodes': [
            for (var i = 1; i <= 12; i++)
              {'number': 38 + i, 'season_episode_number': i},
          ],
        });
      });
      addTearDown(client.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      var finished = false;
      final loading = repo.detail(_bangumiSubject()).whenComplete(() {
        finished = true;
      });
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      final premature = finished;
      await tester.pump(const Duration(seconds: 6));
      final detail = await loading;
      expect(premature, isFalse);
      expect(repo.requestTimeout, const Duration(seconds: 8));
      expect(detail!.subject.totalEpisodes, 12);
      expect(detail.episodes.first.number, 39);
    },
  );

  test('完整后台详情会补齐简介分类和总集数，缺失分集不猜编号', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '测试动画',
        'summary': '完整中文简介',
        'region': '日本',
        'genres': const ['冒险', '奇幻'],
        'total_episodes': 12,
        'episodes': const [],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.summary, '完整中文简介');
    expect(detail.subject.categories.map((item) => item.name), ['冒险', '奇幻']);
    expect(detail.subject.totalEpisodes, 12);
    expect(detail, isA<CatalogDetailPending>());
    expect(detail.episodes, isEmpty);
  });

  test('TMDB 剧集按季和季内集号保留稳定 identity', () async {
    var responseIndex = 0;
    final responses = [
      [
        _episodeJson(number: 1, season: 2, seasonEpisode: 1, title: '第二季第一集'),
        _episodeJson(number: 1, season: 1, seasonEpisode: 1, title: '第一季第一集'),
        _episodeJson(number: 2, season: 2, seasonEpisode: 2, title: '第二季第二集'),
        _episodeJson(number: 2, season: 1, seasonEpisode: 2, title: '第一季第二集'),
      ],
      [
        _episodeJson(number: 2, season: 1, seasonEpisode: 2, title: '第一季第二集'),
        _episodeJson(number: 2, season: 2, seasonEpisode: 2, title: '第二季第二集'),
        _episodeJson(number: 1, season: 1, seasonEpisode: 1, title: '第一季第一集'),
        _episodeJson(number: 1, season: 2, seasonEpisode: 1, title: '第二季第一集'),
      ],
    ];
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/tmdb:tv:42');
      final episodes = responses[responseIndex++];
      return _jsonResponse({
        'stable_id': 'tmdb:tv:42',
        'title': '测试剧集',
        'genres': const [],
        'total_episodes': 4,
        'episodes': episodes,
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 42,
      title: '测试剧集',
      originalTitle: 'Test Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:42',
    );

    final first = await repository.detail(subject);
    final second = await repository.detail(subject);

    expect(first, isNotNull);
    expect(second, isNotNull);
    expect(first!.episodes, hasLength(4));
    expect(second!.episodes, hasLength(4));

    Map<String, AnimeEpisode> bySeasonEpisode(AnimeDetailBundle detail) => {
      for (final episode in detail.episodes)
        '${episode.seasonNumber}x${episode.seasonEpisodeNumber}': episode,
    };

    final firstByIdentity = bySeasonEpisode(first);
    final secondByIdentity = bySeasonEpisode(second);
    expect(firstByIdentity.keys, containsAll(['1x1', '1x2', '2x1', '2x2']));
    expect(firstByIdentity, hasLength(4));
    for (final key in firstByIdentity.keys) {
      expect(secondByIdentity[key]!.id, firstByIdentity[key]!.id);
      expect(
        secondByIdentity[key]!.identityKey(subjectKey: subject.identityKey),
        firstByIdentity[key]!.identityKey(subjectKey: subject.identityKey),
      );
    }
    expect(
      firstByIdentity.values.map((episode) => episode.id).toSet(),
      hasLength(4),
    );
  });

  test('缺少季内集号时仍按季隔离相同绝对集号', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'tmdb:tv:43',
        'title': '缺少季内号的剧集',
        'genres': const [],
        'total_episodes': 2,
        'episodes': [
          _episodeJson(number: 1, season: 1, title: '第一季第一集'),
          _episodeJson(number: 1, season: 2, title: '第二季第一集'),
        ],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 43,
      title: '缺少季内号的剧集',
      originalTitle: 'Missing Relative Episode Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:43',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes, hasLength(2));
    expect(detail.episodes.map((episode) => episode.seasonNumber), [1, 2]);
    expect(detail.episodes.map((episode) => episode.id).toSet(), hasLength(2));
  });

  test('TMDB 电影详情始终只保留一个正片项', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/tmdb:movie:99');
      return _jsonResponse({
        'stable_id': 'tmdb:movie:99',
        'title': '测试电影',
        'genres': const [],
        'total_episodes': 3,
        'episodes': [
          _episodeJson(number: 7, title: '正片'),
          _episodeJson(number: 2, title: '错误重复项'),
        ],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 99,
      title: '测试电影',
      originalTitle: 'Test Movie',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: '电影',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:movie:99',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes, hasLength(1));
    expect(detail.subject.totalEpisodes, 1);
    expect(detail.episodes.single.number, 1);
    expect(detail.episodes.single.title, '正片');
  });
}

AnimeSubject _bangumiSubject([int id = 590786]) => AnimeSubject(
  id: id,
  title: '测试动画',
  originalTitle: 'Test Anime',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: 'TV',
  language: 'ja',
  region: '日本',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 0,
);

http.Response _jsonResponse(Object value) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(value)),
    200,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

Map<String, Object?> _episodeJson({
  required int number,
  int? season,
  int? seasonEpisode,
  required String title,
}) => {
  'number': number,
  'season_number': ?season,
  'episode_number': ?seasonEpisode,
  'title': title,
};
