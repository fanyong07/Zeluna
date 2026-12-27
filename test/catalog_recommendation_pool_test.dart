import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'one anonymous relay page per type, even when every row is filtered',
    () async {
      final requests = <http.Request>[];
      final mock = MockClient((r) async {
        requests.add(r);
        final anime = r.method == 'POST';
        return http.Response.bytes(
          utf8.encode(
            jsonEncode(
              anime
                  ? {
                      'total': 10000,
                      'data': List.generate(
                        20,
                        (i) => {
                          'id': i + 1,
                          'name': 'Blocked $i',
                          'nsfw': true,
                        },
                      ),
                    }
                  : {
                      'subjects': [
                        {'stable_id': 'tmdb:movie:1', 'title': 'Allowed'},
                        {
                          'stable_id': 'tmdb:movie:2',
                          'title': 'Blocked',
                          'adult': true,
                        },
                        {
                          'stable_id': 'tmdb:movie:3',
                          'title': 'Blocked',
                          'nsfw': true,
                        },
                        {'stable_id': 'tmdb:tv:4', 'title': 'Wrong type'},
                      ],
                    },
            ),
          ),
          200,
        );
      });
      addTearDown(mock.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: mock,
      );
      final anime = await repo.queryRecommendationPage(
        _anime,
        cursor: 'search:2025:120',
      );
      expect(anime.subjects, isEmpty);
      expect(
        requests,
        hasLength(1),
        reason: 'a sparse page must not scan ahead',
      );
      final post = requests.single;
      expect(post.method, 'POST');
      expect(post.url.path, '/api/v3/catalog/bangumi/v0/search/subjects');
      expect(post.url.queryParameters, {'offset': '120', 'limit': '20'});
      final body = jsonDecode(post.body);
      expect(body['filter']['nsfw'], isFalse);
      expect(body['sort'], 'score');
      final movies = await repo.queryRecommendationPage(_movie, cursor: '14');
      expect(movies.subjects.map((s) => s.id), [1]);
      expect(requests, hasLength(2));
      expect(requests.last.url.path, '/api/v3/catalog/discover/movie');
      expect(requests.last.url.queryParameters['page'], '14');
      for (final request in requests) {
        expect(request.url.host, 'catalog.example');
        expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(
            contains(anyOf('cookie', 'authorization', 'proxy-authorization')),
          ),
        );
      }
      requests.clear();
      await repo.queryAnimeCatalog(_anime, cursor: 'search:2025:120');
      expect(
        requests,
        hasLength(4),
        reason: 'regular catalogue scans through sparse pages',
      );
    },
  );

  test(
    'public and main charts reject restricted rows without losing ranking',
    () async {
      final calls = <String>[];
      final mock = MockClient((r) async {
        final action = r.url.pathSegments.last;
        calls.add(action);
        final chart = [
          for (final n in [1, 2, 3, 4, 5, 6])
            {
              'stable_id': 'tmdb:movie:$n',
              'title': 'Movie $n',
              'rating': 7.75,
              'rating_count': 423,
              if (n == 1) 'adult': true,
              if (n == 2) 'nsfw': true,
              'ranking': {
                'globalScore': .7,
                'lists': [
                  {'provider': 'tmdb', 'kind': 'popular', 'rank': n},
                ],
              },
            },
        ];
        return http.Response.bytes(
          utf8.encode(
            jsonEncode(
              r.url.path.contains('/home/') ? chart : {'subjects': chart},
            ),
          ),
          200,
        );
      });
      addTearDown(mock.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: mock,
      );
      final head = await repo.homeCandidates(SubjectContentType.movie);
      final regular = await repo.queryCatalog(_movie);
      final sample = await repo.queryRecommendationPage(_movie);
      expect(calls, hasLength(3));
      expect(head.map((x) => x.subject.id), [3, 4, 5, 6]);
      expect(head.first.evidence.lists.single.rank, 3);
      for (final rows in [regular.subjects, sample.subjects]) {
        expect(rows.map((x) => x.id), [3, 4, 5, 6]);
        expect(rows.first.ratingScore, 7.75);
        expect(rows.first.ratingTotal, 423);
      }
    },
  );

  test(
    'a mislabeled book or music hit cannot enter a filtered anime page',
    () async {
      final sorts = <String>[];
      final mock = MockClient((r) async {
        final body = jsonDecode(r.body);
        sorts.add(body['sort']);
        expect(body['filter']['type'], [2]);
        expect(r.url.queryParameters['limit'], '20');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'data': [
                for (final n in [1, 2, 3, 4, 5, 6, 7])
                  {
                    'id': n,
                    'name': 'Work $n',
                    'type': n <= 3 ? n : 2,
                    'platform': 'TV',
                    'eps': 12,
                    'date': '2025-01-01',
                    if (n == 4) 'nsfw': true,
                    if (n == 5) 'adult': true,
                    'rating': {'rank': 24, 'score': 8.5, 'total': 1312},
                  },
              ],
            }),
          ),
          200,
        );
      });
      addTearDown(mock.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: mock,
      );
      for (final query in const [
        _anime,
        CatalogQuery(
          contentType: SubjectContentType.anime,
          sort: CatalogSortMode.popular,
        ),
        CatalogQuery(
          contentType: SubjectContentType.anime,
          sort: CatalogSortMode.popular,
          year: 2025,
        ),
      ]) {
        final result = await repo.queryRecommendationPage(
          query,
          cursor: 'search:2025:0',
        );
        expect(result.subjects.map((s) => s.id), [2, 6, 7]);
        final item = result.subjects.first;
        expect(
          (item.ratingRank, item.ratingScore, item.ratingTotal),
          (24, 8.5, 1312),
        );
      }
      expect(sorts, ['score', 'heat', 'heat']);
    },
  );

  test(
    'invalid cursors, refusals and empty pages cannot trigger retries or contaminate later starts',
    () async {
      final calls = <String>[];
      final mock = MockClient((r) async {
        final type = r.url.pathSegments.last;
        calls.add(type);
        return type == 'movie'
            ? http.Response('{"subjects":[],"next_cursor":"99"}', 200)
            : http.Response('', 422);
      });
      addTearDown(mock.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: mock,
      );
      final db = _Store();
      final c = _catalog(
        db,
        (q, _, cursor) => repo.queryRecommendationPage(q, cursor: cursor),
      );
      await _load(c);
      final unchanged = await c.recommendationSnapshot(const [
        (_anime, 'invalid'),
        (CatalogQuery(contentType: SubjectContentType.series), '3'),
        (_movie, '9'),
      ]);
      expect(unchanged, same(c.snapshot));
      expect(calls, unorderedEquals(['movie', 'tv']));
      for (var i = 0; i < 10; i++) {
        await _load(c);
        expect(await c.recommendationSnapshot(const []), same(c.snapshot));
      }
      await _load(
        c,
        settings: _settings.copyWith(playbackBackendEndpoint: 'incomplete'),
      );
      expect(await c.recommendationSnapshot(_pages), same(c.snapshot));
      expect(calls, hasLength(2));
      expect(db.writes, 0);
    },
  );

  test(
    'a disabled media provider never receives a series or movie supplement',
    () async {
      final requested = <SubjectContentType>[];
      final c = _catalog(_Store(), (q, _, _) async {
        requested.add(q.contentType);
        return CatalogPageResult(subjects: _four(30));
      });
      await _load(c, settings: _settings.copyWith(mediaMetadataEnabled: false));
      final result = await c.recommendationSnapshot(_pages);
      expect(requested, [SubjectContentType.anime]);
      expect(_ids(result), [1, 30, 31, 32, 33]);
    },
  );

  test(
    'samples stay out of publications, explicit queries and regular charts',
    () async {
      final db = _Store();
      final calls = <String>[], queries = <String>[];
      var notices = 0;
      final gate = Completer<CatalogPageResult>();
      final started = Completer<void>();
      final c = _catalog(
        db,
        (q, _, cursor) async {
          calls.add(cursor!);
          if (q.contentType == SubjectContentType.movie) {
            return CatalogPageResult(subjects: [_movieCard(1001)]);
          }
          started.complete();
          return gate.future;
        },
        onPublish: (_) => notices++,
        onQuery: (q, _, cursor) async {
          queries.add(cursor!);
          return CatalogPageResult(
            subjects: [_card(80)],
            nextCursor: 'regular-next',
          );
        },
      );
      await _load(c);
      final base = c.snapshot;

      final reads = db.reads;
      final pending = c.recommendationSnapshot(const [
        (_anime, 'first'),
        (_anime, 'one'),
        (_movie, 'movie'),
      ]);
      await started.future.timeout(const Duration(seconds: 2));
      expect(c.snapshot, same(base));
      expect(await c.recommendationSnapshot(const []), same(base));
      final user = await c.queryCatalog(_anime, cursor: 'regular');
      expect(user.subjects.single.id, 80);
      expect(user.nextCursor, 'regular-next');
      expect(queries, ['regular']);
      gate.complete(
        CatalogPageResult(
          subjects: [
            _card(1),
            _card(2),
            _card(2),
            _card(3),
            _card(0),
            _movieCard(99),
          ],
        ),
      );
      final snapshot = await pending;
      expect(calls, unorderedEquals(['one', 'movie']));
      expect(notices, 0);
      expect(c.snapshot, same(base));
      expect(snapshot.homeFeed, same(base.homeFeed));
      expect(_ids(snapshot), [1, 2, 3, 1001]);
      expect(c.cachedCandidates(SubjectContentType.anime).single.subject.id, 1);
      expect(
        snapshot.homeCandidates[SubjectContentType.anime]!.clear,
        throwsUnsupportedError,
      );
      expect(snapshot.homeCandidates.clear, throwsUnsupportedError);
      expect(await c.recommendationSnapshot(const []), same(base));
      expect(db.writes, 0);
      expect(db.reads, reads);
      expect(db.data, isEmpty);
    },
  );

  test(
    'a disabled endpoint or missing loader never starts a request',
    () async {
      var calls = 0;
      final c = _catalog(_Store(), (_, _, _) async {
        calls++;
        return const CatalogPageResult(subjects: []);
      });
      await _load(
        c,
        settings: _settings.copyWith(playbackBackendEnabled: false),
      );
      expect(await c.recommendationSnapshot(_pages), same(c.snapshot));
      expect(calls, 0);
      final missing = _catalog(_Store(), null);
      await _load(missing);
      expect(
        await missing.recommendationSnapshot(_pages),
        same(missing.snapshot),
      );
    },
  );

  test('a new turn cannot inherit a slow older page or mutate it', () async {
    final db = _Store();
    final gate = Completer<CatalogPageResult>();
    final c = _catalog(db, (_, _, cursor) async {
      if (cursor == 'old') return gate.future;
      return CatalogPageResult(subjects: _four(30));
    });
    await _load(c);
    final pending = c.recommendationSnapshot(const [(_anime, 'old')]);
    await c.invalidateMetadataCache('anime');
    final latest = await c.recommendationSnapshot(const [(_anime, 'new')]);
    gate.complete(CatalogPageResult(subjects: _four(20)));
    expect(_ids(await pending), [1, 20, 21, 22, 23]);
    expect(_ids(latest), [1, 30, 31, 32, 33]);
    expect(_ids(c.snapshot), [1]);
    expect(db.writes, 0);
  });

  test(
    'a slow page cannot survive a new account, service or credential',
    () async {
      for (final op in [
        'reload',
        'account',
        'endpoint',
        'credential',
        'dispose',
      ]) {
        final db = _Store();
        final gate = Completer<CatalogPageResult>();
        final c = _catalog(db, (_, _, _) => gate.future);
        await _load(c);
        final retired = expectLater(
          c.recommendationSnapshot(const [(_anime, 'old')]),
          throwsA(isA<AccountException>()),
          reason: op,
        );
        switch (op) {
          case 'reload':
            await _load(c);
          case 'account':
            await _load(c, id: 'account-b');
          case 'endpoint':
            await c.applyServices(_other, contextVersion: 1);
          case 'credential':
            await c.invalidateTmdbCredential();
          case 'dispose':
            c.dispose();
        }
        gate.complete(CatalogPageResult(subjects: _four(20)));
        await retired;
        await c.settleWrites();
        expect(db.writes, 0, reason: op);
        if (op != 'dispose') {
          expect(_ids(c.snapshot), [1], reason: op);
        }
      }
    },
  );

  test(
    'a slow metadata write cannot block samples or defeat account barriers',
    () async {
      final db = _Store()..gate = Completer<void>();
      var first = true;
      final c = _catalog(
        db,
        (_, _, _) async => CatalogPageResult(subjects: _four(20)),
        loadHome: (type, _) async {
          if (!first || type != SubjectContentType.anime) return const [];
          first = false;
          return _four(60);
        },
      );
      await _load(c);
      final pending = expectLater(
        c.candidatesForType(SubjectContentType.anime, waitForRefresh: true),
        throwsA(isA<AccountException>()),
      );
      await db.started.future.timeout(const Duration(seconds: 2));
      final snapshot = await c
          .recommendationSnapshot(const [(_anime, null)])
          .timeout(const Duration(seconds: 2));
      final expired = c.applyServices(_other, contextVersion: 1);
      var settled = false;
      final writes = c.settleWrites().then((_) {
        settled = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      expect(_ids(c.snapshot), [1]);
      expect(_ids(snapshot), [1, 20, 21, 22, 23]);
      expect(db.writes, 1);
      db.gate!.complete();
      await Future.wait([pending, expired, writes]);
      await _load(c);
      expect(_ids(c.snapshot), [1]);
      expect(db.data, isEmpty);
    },
  );

  testWidgets(
    'errors, timeouts, sparse and offline responses preserve usable groups',
    (tester) async {
      final db = _Store();
      final c = _catalog(db, (q, _, cursor) async {
        if (cursor == 'slow') return Completer<CatalogPageResult>().future;
        if (cursor == 'broken') throw StateError('unsupported endpoint');
        if (cursor == 'sparse') {
          return CatalogPageResult(subjects: _four(40).take(3).toList());
        }
        if (cursor == 'empty') return const CatalogPageResult(subjects: []);
        return CatalogPageResult(subjects: _four(20));
      });
      await _load(c);
      final pending = c.recommendationSnapshot(const [
        (_anime, null),
        (_movie, 'slow'),
      ]);
      await tester.pump(const Duration(seconds: 8));
      final first = await pending;
      for (final cursor in ['broken', 'empty', 'sparse']) {
        final retry = c.recommendationSnapshot([(_anime, cursor)]);
        await tester.pump(Duration.zero);
        expect(await retry, same(c.snapshot));
      }
      expect(_ids(first), [1, 20, 21, 22, 23]);
      expect(db.writes, 0);
    },
  );

  test(
    'real Hive stores no samples across turns, restarts, clock or account changes',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'zeluna-recommendation-test-',
      );
      Hive.init(dir.path);
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      final box = await Hive.openBox<dynamic>('samples');
      final first = DateTime.utc(2026, 12, 21, 12);
      var now = first;
      var page = 0;
      Future<CatalogPageResult> load(
        CatalogQuery query,
        ExternalServiceSettings _,
        String? cursor,
      ) async {
        final cards = List.generate(28, (n) => _card(100 * page + n));
        return CatalogPageResult(subjects: cards);
      }

      final c = _catalog(HiveStore(box), load, now: () => now);
      await _load(c);
      for (page = 1; page <= 14; page++) {
        final result = await c.recommendationSnapshot(const [(_anime, null)]);
        expect(_ids(result), [1, for (var i = 0; i < 20; i++) 100 * page + i]);
        expect(_ids(c.snapshot), [1]);
        now = now.add(const Duration(minutes: 1));
      }
      expect(box.length, 0);
      c.dispose();
      await box.close();
      final disk = await Hive.openBox<dynamic>('samples');
      expect(disk.length, 0);
      final reopened = _catalog(HiveStore(disk), load, now: () => now);
      for (final id in ['account-b', null, 'account-a']) {
        await _load(reopened, id: id);
        expect(_ids(await reopened.recommendationSnapshot(const [])), [1]);
      }
      await _load(reopened, settings: _other);
      expect(_ids(await reopened.recommendationSnapshot(const [])), [1]);
      for (final minutes in [370, 375, -2, 15]) {
        now = first.add(Duration(minutes: minutes));
        await _load(reopened);
        expect(_ids(await reopened.recommendationSnapshot(const [])), [1]);
      }
      await reopened.applyServices(_other, contextVersion: 1);
      await _load(reopened);
      expect(_ids(await reopened.recommendationSnapshot(const [])), [1]);
      expect(disk.length, 0);
    },
  );

  test(
    'refreshing a category cannot reintroduce the last sample after reload',
    () async {
      final db = _Store();
      final c = _catalog(
        db,
        (_, _, _) async => CatalogPageResult(subjects: _four(20)),
      );
      await _load(c);
      final first = await c.recommendationSnapshot(const [(_anime, null)]);
      expect(_ids(first), [1, 20, 21, 22, 23]);
      for (final type in SubjectContentType.values) {
        await c.invalidateMetadataCache(type.name);
        expect(_ids(first), [1, 20, 21, 22, 23]);
        expect(_ids(await c.recommendationSnapshot(const [])), [1]);
      }
      await _load(c);
      expect(_ids(await c.recommendationSnapshot(const [])), [1]);
      expect(db.data, isEmpty);
    },
  );

  test(
    'unreadable, corrupt or restricted rows are never supplied by the old pool',
    () async {
      final store = _Store();
      final c = _catalog(
        store,
        (_, _, cursor) async =>
            CatalogPageResult(subjects: _four(int.parse(cursor!))),
        loadHome: (_, _) async => _four(10),
      );
      await _load(c);
      await c.candidatesForType(SubjectContentType.anime, waitForRefresh: true);
      const key = CatalogController.animeMetadataCacheKey;
      final valid = store.data[key] as Map;
      final rows = valid['subjects'] as List;
      store.failRead = key;
      await _load(c);
      expect(_ids(await c.recommendationSnapshot(const [(_anime, '30')])), [
        1,
        30,
        31,
        32,
        33,
      ]);
      store.failRead = null;
      for (final flag in ['adult', 'nsfw']) {
        store.data[key] = {
          ...valid,
          'subjects': [
            null,
            {},
            'malformed',
            {...rows.first as Map, flag: true},
            ...rows.skip(1),
          ],
        };
        await _load(c);
        expect(_ids(await c.recommendationSnapshot(const [(_anime, '40')])), [
          11,
          12,
          13,
          40,
          41,
          42,
          43,
        ]);
      }
      store.data[key] = valid;
      const obsolete = 'metadata.cache.sample.0';
      for (final invalid in [
        {...valid, 'fetchedAt': 'bad'},
        {...valid, 'version': -1},
        {
          ...valid,
          'subjects': [null, {}, 'malformed'],
        },
        {
          ...valid,
          'subjects': [
            {...rows.first as Map, 'adult': true},
            ...rows.skip(1),
          ],
        },
        {
          ...valid,
          'subjects': [
            {...rows.first as Map, 'nsfw': true},
            ...rows.skip(1),
          ],
        },
        {
          ...valid,
          'subjects': [...rows, ...List.filled(60, rows.first)],
        },
      ]) {
        store.data[obsolete] = invalid;
        await _load(c);
        final before = store.reads;
        expect(_ids(await c.recommendationSnapshot(const [(_anime, '40')])), [
          10,
          11,
          12,
          13,
          40,
          41,
          42,
          43,
        ]);
        expect(store.reads, before);
        expect(store.accessed, isNot(contains(obsolete)));
        expect(store.data[obsolete], same(invalid));
      }
    },
  );

  test(
    'full storage cannot hide a live sample, and a later turn is independent',
    () async {
      final db = _Store();
      final c = _catalog(
        db,
        (_, _, cursor) async =>
            CatalogPageResult(subjects: _four(int.parse(cursor!))),
      );
      await _load(c);
      db.failWrite = true;
      final first = await c.recommendationSnapshot(const [(_anime, '20')]);
      expect(_ids(first), [1, 20, 21, 22, 23]);
      expect(db.data, isEmpty);
      db.failWrite = false;
      final next = await c.recommendationSnapshot(const [(_anime, '40')]);
      expect(_ids(next), [1, 40, 41, 42, 43]);
      expect(db.writes, 0);
      await _load(c);
      expect(_ids(await c.recommendationSnapshot(const [])), [1]);
    },
  );

  test(
    'unavailable relay never retries a public preview through a direct provider',
    () async {
      final requested = <Uri>[];
      final mock = MockClient((request) async {
        requested.add(request.url);
        return http.Response('', 404);
      });
      addTearDown(mock.close);
      final backend = ZelunaBackendCatalogRepository(
        baseUrl: 'https://catalog.example',
        client: mock,
      );
      final c = _catalog(
        _Store(),
        (query, _, cursor) =>
            backend.queryRecommendationPage(query, cursor: cursor),
      );
      await _load(c);
      final result = await c.recommendationSnapshot(const [
        (_anime, 'search:2025:220'),
        (CatalogQuery(contentType: SubjectContentType.series), '4'),
        (_movie, '7'),
      ]);
      expect(requested, hasLength(3));
      expect(requested.map((u) => u.host), everyElement('catalog.example'));
      expect(
        requested.map((u) => u.pathSegments.last),
        unorderedEquals(['subjects', 'tv', 'movie']),
      );
      expect(_ids(result), [1]);
    },
  );
  testWidgets(
    'the client may shorten the sample deadline but cannot extend it',
    (tester) async {
      for (final ms in [400, 20000]) {
        final inner = _Transport();
        final repo = ZelunaBackendCatalogRepository(
          baseUrl: 'https://catalog.example',
          client: inner,
          requestTimeout: Duration(milliseconds: ms),
        );
        final check = expectLater(
          repo.queryRecommendationPage(_movie),
          throwsA(isA<TimeoutException>()),
        );
        await tester.pump(Duration(milliseconds: ms < 8000 ? ms : 8000));
        expect(inner.aborted, 1);
        await check;
        expect(inner.closed, isFalse);
      }
    },
  );

  for (final (enabled, sample) in [
    (true, true),
    (true, false),
    (false, false),
  ]) {
    test(
      'a slow home group keeps newer rows (enabled=$enabled, sample=$sample)',
      () async {
        final release = Completer<void>();
        final waiting = Completer<void>();
        var batch = 1;
        final c = _catalog(
          _Store(),
          (_, _, _) async => CatalogPageResult(subjects: _four(70)),
          loadHome: (type, _) async {
            if (type == SubjectContentType.anime) {
              return _four(10 * batch).take(batch == 3 ? 3 : 4).toList();
            }
            if (batch == 2 && type == SubjectContentType.movie) {
              waiting.complete();
              await release.future;
            }
            return const [];
          },
        );
        await _load(
          c,
          settings: _settings.copyWith(playbackBackendEnabled: enabled),
        );
        await c.refreshHome();
        final old = c.snapshot;
        batch = 2;
        final pending = c.refreshHome();
        await waiting.future;
        await c.invalidateMetadataCache('anime');
        batch = 3;
        final rows = await c.candidatesForType(
          SubjectContentType.anime,
          waitForRefresh: true,
        );
        final active = c.snapshot;
        final expanded = _ids(
          await c.recommendationSnapshot([if (sample) (_anime, null)]),
        );
        release.complete();
        await pending;
        expect(
          active,
          same(old),
          reason: 'the home publication still waits for all groups',
        );
        expect(rows.map((x) => x.subject.id), [30, 31, 32]);
        expect(expanded, [
          30,
          31,
          32,
          if (sample) ...[70, 71, 72, 73],
        ]);
        expect(_ids(await c.recommendationSnapshot(const [])), [30, 31, 32]);
      },
    );
  }

  for (final early in ['home', 'sample']) {
    test(
      'three categories share an active home refresh ($early first)',
      () async {
        final releaseHome = Completer<void>(),
            releaseSample = Completer<void>();
        var homeCalls = 0, sampleCalls = 0, publications = 0;
        final c = _catalog(
          _Store(),
          (query, _, _) async {
            sampleCalls++;
            await releaseSample.future;
            return CatalogPageResult(
              subjects: query.contentType == SubjectContentType.anime
                  ? _four(70)
                  : const [],
            );
          },
          loadHome: (type, _) async {
            homeCalls++;
            await releaseHome.future;
            return type == SubjectContentType.anime ? _four(10) : const [];
          },
          onPublish: (_) => publications++,
        );
        await _load(c);
        final home = c.refreshHome();
        var resolved = false;
        final work = c
            .recommendationSnapshot(_pages)
            .whenComplete(() => resolved = true);
        await Future<void>.delayed(Duration.zero);
        expect(
          (homeCalls, sampleCalls),
          (3, 3),
          reason: 'both groups start in parallel',
        );
        (early == 'home' ? releaseHome : releaseSample).complete();
        await Future<void>.delayed(Duration.zero);
        final returnedEarly = resolved;
        (early == 'home' ? releaseSample : releaseHome).complete();
        final snapshot = await work;
        await home;
        expect(returnedEarly, isFalse);
        expect(_ids(snapshot), [10, 11, 12, 13, 70, 71, 72, 73]);
        expect(_ids(c.snapshot), [10, 11, 12, 13]);
        expect((homeCalls, sampleCalls, publications), (3, 3, 1));
      },
    );
  }

  test(
    'a trailing refresh never delays a snapshot that already started',
    () async {
      final releaseHome = Completer<void>(), releaseSample = Completer<void>();
      var homeCalls = 0;
      final c = _catalog(
        _Store(),
        (query, _, _) async {
          await releaseSample.future;
          return CatalogPageResult(
            subjects: query.contentType == SubjectContentType.anime
                ? _four(70)
                : const [],
          );
        },
        loadHome: (type, _) async {
          homeCalls++;
          await releaseHome.future;
          return type == SubjectContentType.anime ? _four(10) : const [];
        },
      );
      await _load(c);
      var resolved = false;
      final work = c
          .recommendationSnapshot(_pages)
          .whenComplete(() => resolved = true);
      expect(homeCalls, 0);
      final home = c.refreshHome();
      releaseSample.complete();
      await Future<void>.delayed(Duration.zero);
      final completedBeforeHome = resolved;
      releaseHome.complete();
      final snapshot = await work;
      await home;
      expect(completedBeforeHome, isTrue);
      expect(_ids(snapshot), [1, 70, 71, 72, 73]);
      expect(_ids(c.snapshot), [10, 11, 12, 13]);
      expect(homeCalls, 3);
    },
  );

  testWidgets('refused requests do not wait for an error body', (tester) async {
    final transport = _Transport();
    final c = _catalog(
      _Store(),
      (query, _, cursor) => _backend(
        NetworkServiceKind.officialPlaybackBackend,
        transport,
      ).queryRecommendationPage(query, cursor: cursor),
    );
    await _load(c);
    var done = false;
    final work = c
        .recommendationSnapshot(_pages)
        .whenComplete(() => done = true);
    await tester.pump(Duration.zero);
    transport.respond(hold: true, status: 422);
    await tester.pump(Duration.zero);
    final immediate = done;
    await tester.pump(const Duration(seconds: 8));
    transport.respond();
    await tester.pump(Duration.zero);
    expect(await work, same(c.snapshot));
    expect(immediate, isTrue);
    expect(transport.calls, hasLength(3));
    expect(transport.aborted, 0);
    expect(transport.closed, isFalse);
  });

  test(
    'samples never read credentials, forward private headers or retry a throttle',
    () async {
      var calls = 0, reads = 0;
      final transport = MockClient((_) async {
        calls++;
        return http.Response('', 500);
      });
      addTearDown(transport.close);
      final repo = BangumiMetadataRepository(
        client: transport,
        accessCredentialProvider: () async {
          reads++;
          return null;
        },
        publicCatalogBaseUrl:
            'https://catalog.example/base/api/v3/catalog/bangumi',
      );
      final headers = <String>[];
      String? sort;
      Future<http.Response> deny(
        Uri uri,
        Map<String, String> sent,
        String? body,
      ) async {
        calls++;
        headers.addAll(sent.keys.map((s) => s.toLowerCase()));
        sort = jsonDecode(body!)['sort'];
        return http.Response('', 429, headers: const {'retry-after': '60'});
      }

      for (final action in [
        () => repo.queryCatalog(_anime, sample: deny),
        () => repo.queryCatalog(_anime, sample: deny),
        () => repo.queryCatalog(_anime),
      ]) {
        await expectLater(action(), throwsA(isA<BangumiRateLimitException>()));
      }
      expect(headers, unorderedEquals(['accept', 'user-agent']));
      expect(sort, 'score');
      expect(reads, 0);
      expect(calls, 1);
    },
  );

  for (final kind in [
    NetworkServiceKind.officialPlaybackBackend,
    NetworkServiceKind.selfHostedPlaybackBackend,
  ]) {
    testWidgets(
      'a 5s anonymous preview keeps all three responses, one request per type ($kind)',
      (tester) async {
        final transport = _Transport();
        final service = _backend(kind, transport);
        final db = _Store();
        final c = _catalog(
          db,
          (q, _, cursor) => service.queryRecommendationPage(q, cursor: cursor),
        );
        await _load(
          c,
          settings: _settings.copyWith(
            playbackBackendSelfHosted:
                kind == NetworkServiceKind.selfHostedPlaybackBackend,
          ),
        );
        var settled = false;
        final work = c.recommendationSnapshot(_pages).whenComplete(() {
          settled = true;
        });
        await tester.pump(Duration.zero);
        await tester.pump(const Duration(seconds: 5));
        final premature = settled;
        transport.respond();
        await tester.pump(Duration.zero);
        final snapshot = await work;
        expect(transport.calls, hasLength(3));
        expect(
          transport.calls.map((r) => r.method),
          unorderedEquals(['POST', 'GET', 'GET']),
        );
        for (final r in transport.calls) {
          expect(r.followRedirects, isFalse);
          expect(r.url.host, 'catalog.example');
          expect(
            r.headers.keys.map((k) => k.toLowerCase()),
            isNot(contains(anyOf('authorization', 'cookie'))),
          );
        }
        expect(premature, isFalse);
        expect(db.writes, 0);
        expect(_ids(snapshot), hasLength(13));
        expect(_ids(c.snapshot), [1]);
        expect(transport.aborted, 0);
      },
    );
    for (final stalledBody in [true, false]) {
      testWidgets(
        '8s preview deadline aborts only its own HTTP, stalledBody=$stalledBody ($kind)',
        (tester) async {
          final transport = _Transport();
          final service = _backend(kind, transport);
          final db = _Store();
          final c = _catalog(
            db,
            (q, _, cursor) =>
                service.queryRecommendationPage(q, cursor: cursor),
          );
          await _load(c);
          var done = false;
          final pending = c.recommendationSnapshot(_pages).whenComplete(() {
            done = true;
          });
          await tester.pump(Duration.zero);
          if (stalledBody) transport.respond(hold: true);
          await tester.pump(const Duration(milliseconds: 7999));
          final early = done;
          await tester.pump(const Duration(milliseconds: 1));
          final deadline = done, abortCount = transport.aborted;
          transport.respond();
          await tester.pump(Duration.zero);
          expect(await pending, same(c.snapshot));
          expect(early, isFalse);
          expect(deadline, isTrue);
          expect(abortCount, 3);
          expect(transport.calls, hasLength(3));
          expect(db.writes, 0);
          final retry = service.queryCatalog(_movie);
          await tester.pump(Duration.zero);
          transport.respond();
          await tester.pump(Duration.zero);
          expect((await retry).subjects, hasLength(4));
          expect(transport.closed, isFalse);
        },
      );
    }
    testWidgets(
      'a normal manual discovery retains the existing service policy ($kind)',
      (tester) async {
        final transport = _Transport();
        final service = _backend(kind, transport);
        final work = service.queryCatalog(_movie);
        await tester.pump(Duration.zero);
        await tester.pump(const Duration(seconds: 3));
        transport.respond();
        await tester.pump(Duration.zero);
        expect((await work).subjects, hasLength(4));
        expect(
          transport.calls,
          hasLength(kind == NetworkServiceKind.officialPlaybackBackend ? 2 : 1),
        );
      },
    );
  }
}

const _anime = CatalogQuery(
  contentType: SubjectContentType.anime,
  sort: CatalogSortMode.topRated,
);
const _movie = CatalogQuery(contentType: SubjectContentType.movie);

const _settings = ExternalServiceSettings(
  playbackBackendEnabled: true,
  playbackBackendSelfHosted: true,
  playbackBackendEndpoint: 'https://catalog.example',
);
final _other = _settings.copyWith(
  playbackBackendEndpoint: 'https://other.example',
);

AnimeSubject _card(int id) => AnimeSubject.fromJson({
  'id': id,
  'source': 'bangumi',
  'title': 'Work $id',
  'originalTitle': 'Original $id',
  'stableKey': 'bangumi:$id',
  'platform': 'TV',
  'totalEpisodes': 12,
});

AnimeSubject _movieCard(int id) => AnimeSubject.fromJson({
  'id': id,
  'source': 'tmdb:movie:$id',
  'title': 'Movie $id',
  'originalTitle': 'Film $id',
  'stableKey': 'tmdb:movie:$id',
  'platform': 'Movie',
  'totalEpisodes': 1,
});

CatalogController _catalog(
  CacheStore store,
  CatalogQueryLoader? sample, {
  CatalogQueryLoader? onQuery,
  CatalogHomeLoader? loadHome,
  CatalogSnapshotPublisher? onPublish,
  DateTime Function()? now,
}) => CatalogController(
  storage: store,
  publishSnapshot: onPublish ?? (_) {},
  search: (_, _, _) async => const [],
  loadHome: loadHome ?? (_, _) async => const [],
  loadQuery: onQuery,
  loadRecommendationPage: sample,
  loadDetail: (_, _) async => throw UnimplementedError(),
  enrichDetail: (item, _) async => item,
  prefetchPlayback: (_, _) {},
  fallbackSeries: const [],
  fallbackMovies: const [],
  now: now,
);

Future<CatalogLoadResult> _load(
  CatalogController c, {
  String? id = 'account-a',
  ExternalServiceSettings settings = _settings,
}) => c.loadForAccount(
  accountId: id,
  contextVersion: 1,
  services: settings,
  fallbackHomeFeed: AnimeHomeFeed(
    hero: _card(1),
    recent: const [],
    recommended: const [],
    index: const [],
    categories: const [],
    tags: const [],
  ),
);
List<int> _ids(CatalogSnapshot snapshot) => [
  for (final group in snapshot.homeCandidates.values)
    for (final item in group) item.subject.id,
];

class _Store implements CacheStore {
  final data = <String, Object?>{};
  final started = Completer<void>();
  Completer<void>? gate;
  var writes = 0;
  final accessed = <String>[];
  int get reads => accessed.length;
  @override
  Object? get(String key) {
    accessed.add(key);
    if (key == failRead) throw StateError('simulated local read failure');
    return data[key];
  }

  String? failRead;
  bool failWrite = false;
  @override
  Future<void> put(String key, Object? value) async {
    writes++;
    if (failWrite) throw StateError('simulated local write failure');
    if (!started.isCompleted) started.complete();
    await gate?.future;
    data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    data.remove(key);
  }
}

List<AnimeSubject> _four(int start) =>
    List.generate(4, (i) => _card(start + i));

const _pages = [
  (_anime, 'search:2025:120'),
  (CatalogQuery(contentType: SubjectContentType.series), '3'),
  (_movie, '5'),
];

ZelunaBackendCatalogRepository _backend(
  NetworkServiceKind kind,
  _Transport inner,
) => ZelunaBackendCatalogRepository(
  baseUrl: 'https://catalog.example',
  client: PolicyHttpClient(
    inner: inner,
    policy: NetworkRequestPolicy.forService(kind),
  ),
  service: kind,
);

final class _Transport extends http.BaseClient {
  final calls = <http.BaseRequest>[];
  final replies = <void Function(bool, int)>[];
  int aborted = 0;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    calls.add(request);
    final reply = Completer<http.StreamedResponse>();
    final stream = StreamController<List<int>>();
    final type = request.url.pathSegments.last;
    final data = type == 'subjects'
        ? {
            'total': 4,
            'data': [
              for (int i = 11; i <= 14; i++)
                {
                  'id': i,
                  'name': 'Animated work $i',
                  'name_cn': 'Animated work $i',
                  'platform': 'TV',
                  'type': 2,
                  'eps': 12,
                  'date': '2024-01-01',
                },
            ],
          }
        : {
            'subjects': [
              for (int i = 21; i <= 24; i++)
                {
                  'stable_id': 'tmdb:$type:$i',
                  'title': 'Work $type $i',
                  'total_episodes': type == 'tv' ? 12 : 1,
                },
            ],
          };
    if (request is http.AbortableRequest) {
      request.abortTrigger?.then((_) {
        aborted++;
        if (!reply.isCompleted) {
          reply.completeError(http.RequestAbortedException(request.url));
        }
        if (!stream.isClosed) unawaited(stream.close());
      });
    }
    replies.add((hold, status) {
      if (!reply.isCompleted) {
        reply.complete(http.StreamedResponse(stream.stream, status));
      }
      if (!hold && !stream.isClosed) {
        stream.add(utf8.encode(jsonEncode(data)));
        unawaited(stream.close());
      }
    });
    return reply.future;
  }

  void respond({bool hold = false, int status = 200}) {
    for (final reply in replies) {
      reply(hold, status);
    }
  }

  @override
  void close() {
    closed = true;
  }
}
