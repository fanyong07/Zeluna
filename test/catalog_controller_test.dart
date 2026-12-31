import 'dart:async';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/catalog/content_visibility.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('verified anime details across restarts', () {
    late _MemoryCatalogStorage storage;
    late DateTime clock;
    late AnimeDetailBundle response;
    var requests = 0;
    final card = _numberedSubject(316247).copyWith(totalEpisodes: 2);
    AnimeDetailBundle part({bool gap = false}) => AnimeDetailBundle(
      subject: card.copyWith(summary: '已保存的简介'),
      episodes: [
        for (var i = 0; i < 2; i++)
          AnimeEpisode(
            id: 994750 + i,
            subjectId: card.id,
            number: 39 + i * (gap ? 2 : 1),
            seasonEpisodeNumber: i + 1,
            title: '',
            airdate: null,
            duration: '',
            description: '',
            stableKey: 'bangumi:316247:episode:${994750 + i}',
          ),
      ],
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
    setUp(() {
      storage = _MemoryCatalogStorage();
      clock = DateTime.utc(2026, 12, 28);
      requests = 0;
      response = part();
    });
    Future<CatalogController> open({
      String account = 'one',
      bool selfHosted = false,
    }) async {
      final controller = _controller(
        storage,
        now: () => clock,
        loadDetail: (_, _) async {
          requests++;
          return response;
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: account,
        contextVersion: 1,
        services: ExternalServiceSettings(
          playbackBackendEnabled: true,
          playbackBackendSelfHosted: selfHosted,
        ),
        fallbackHomeFeed: _feed,
      );
      return controller;
    }

    Future<void> save() async {
      final first = await open();
      await first.detail(card);
      await first.settleWrites();
      first.dispose();
      response = CatalogDetailPending(card);
    }

    test(
      'restores the real IDs and split numbering before network I/O',
      () async {
        await save();
        final restarted = await open();
        final detail = await restarted.detail(card);
        expect(requests, 1);
        expect(detail.subject.summary, '已保存的简介');
        expect(detail.episodes.map((e) => e.number), [39, 40]);
        expect(detail.episodes.map((e) => e.displayNumber), [1, 2]);
        expect(detail.episodes.map((e) => e.id), [994750, 994751]);
        expect(
          restarted.snapshot.selectedSubjects[catalogDetailKey(card)],
          same(detail),
        );
        restarted.clearDetailCache();
        expect(await restarted.detail(card), isA<CatalogDetailPending>());
        await restarted.settleWrites();
        expect(await (await open()).detail(card), isA<CatalogDetailPending>());
      },
    );
    test('never crosses account, provider, changed count or expiry', () async {
      await save();
      expect(
        await (await open(account: 'two')).detail(card),
        isA<CatalogDetailPending>(),
      );
      expect(
        await (await open(selfHosted: true)).detail(card),
        isA<CatalogDetailPending>(),
      );
      expect(
        await (await open()).detail(card.copyWith(totalEpisodes: 3)),
        isA<CatalogDetailPending>(),
      );
      clock = clock.add(const Duration(days: 1));
      expect(await (await open()).detail(card), isA<CatalogDetailPending>());
    });
    test('never persists offline guesses, pending details, or gaps', () async {
      for (final bad in [
        CatalogOfflineDetail(card),
        CatalogDetailPending(card),
        part(gap: true),
      ]) {
        response = bad;
        await save();
        expect(await (await open()).detail(card), isA<CatalogDetailPending>());
      }
    });
  });

  group('catalog isolation', () {
    late _MemoryCatalogStorage storage;
    var clock = DateTime.utc(2026, 8, 2, 12);
    Future<CatalogController> load({
      CatalogSearchLoader? search,
      CatalogHomeLoader? loadHome,
      CatalogQueryLoader? query,
    }) async {
      final controller = _controller(
        storage,
        search: search,
        now: () => clock,
        loadHome: loadHome,
        loadDetail: (subject, _) async => _detailForSubject(subject),
        loadQuery: query,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      return controller;
    }

    setUp(() => storage = _MemoryCatalogStorage());

    test(
      'legacy cached hero, cover, charts and daily picks cannot reveal a restricted title',
      () async {
        final store = await load(loadHome: (_, _) async => [_otherSubject]);
        await store.refreshHome();
        await store.settleWrites();
        final hidden = <String, dynamic>{
          ..._subject.toJson(),
          'coverUrl': 'cover.invalid',
          'tags': [
            {'name': '肉番'},
          ],
        };
        const key = 'account.one.${CatalogController.homeFeedCacheKey}';
        final saved = storage.values[key] as Map;
        final feed = <String, dynamic>{
          ..._otherFeed.toJson(),
          'hero': _subject.toJson(),
          'index': [hidden, _otherSubject.toJson()],
          'movieHighlights': [hidden],
          'seriesHighlights': [hidden],
          'tags': [
            {'name': '里番'},
            {'name': '图', 'imageUrl': 'cover.invalid'},
            {'name': '正常分类'},
          ],
        };
        storage.values[key] = {...saved, 'feed': feed};
        storage.values.remove(CatalogController.animeMetadataCacheKey);
        final reopened = await load();
        final home = reopened.snapshot.homeFeed;
        expect(home.hero.id, _otherSubject.id);
        expect(home.tags.map((t) => t.name), ['正常分类']);
        expect(home.index.map((s) => s.id), [_otherSubject.id]);
        expect(home.movieHighlights, isEmpty);
        expect(home.seriesHighlights, isEmpty);
        final day = RecommendationDailyRotationState.fromStorage({
          'dayKey': recommendationLocalDayKey(clock),
          'pages': {
            'home': [
              {...hidden, 'sampledOn': recommendationTurn(clock, 0)},
              _otherSubject.toJson(),
            ],
          },
        }, now: clock);
        expect(day.pages['home']!.single.id, _otherSubject.id);
        expect(day.samples, isEmpty);
      },
    );

    test(
      'search hides restricted rows without discarding ordinary matches',
      () async {
        final catalog = await load(
          search: (_, _, _) async => [
            _numberedSubject(1).copyWith(
              title: '里约大冒险',
              categories: const [AnimeCategory(name: '冒险')],
            ),
            _numberedSubject(2).copyWith(
              title: '混合结果甲',
              categories: const [AnimeCategory(name: '3D里番')],
            ),
            _numberedSubject(3).copyWith(
              title: '混合结果乙',
              tags: const [
                AnimeTag(name: '卖肉'),
                AnimeTag(name: '肉'),
              ],
            ),
            _numberedSubject(4).copyWith(
              title: '渔港的肉子酱',
              tags: const [AnimeTag(name: '日常')],
            ),
          ],
        );
        final results = await catalog.search('里番');
        expect(results.map((row) => row.id), [1, 4]);
      },
    );

    test(
      'a sparse result from another provider cannot reveal the same work',
      () async {
        final tagged = _numberedSubject(70).copyWith(
          originalTitle: 'Shared Original',
          tags: const [AnimeTag(name: 'Ecchi')],
        );
        final sparse = _numberedSubject(71).copyWith(
          originalTitle: 'Shared Original',
          source: 'tmdb:series:71',
          stableKey: 'tmdb:tv:71',
        );
        final catalog = await load(
          search: (_, _, _) async => [sparse, _subject, tagged],
        );
        expect(await catalog.search('Shared'), [_subject]);
      },
    );

    test(
      'closing visibility invalidates old searches, suggestions and details',
      () async {
        final late = Completer<List<AnimeSubject>>();
        final hidden = _otherSubject.copyWith(
          tags: const [AnimeTag(name: '肉番')],
        );
        final catalog = await load(
          search: (query, _, _) async =>
              query == 'pending' ? late.future : [hidden],
        );
        expect(await catalog.search('cached'), isEmpty);
        catalog.setShowRestrictedContent(true);
        expect(await catalog.search('cached'), [hidden]);
        expect((await catalog.detail(hidden)).subject, hidden);
        final pending = catalog.search('pending');
        catalog.setShowRestrictedContent(false);
        late.complete([hidden]);
        await expectLater(pending, throwsA(isA<AccountException>()));
        expect(catalog.snapshot.selectedSubjects, isEmpty);
        expect(await catalog.search('cached'), isEmpty);
        await expectLater(catalog.detail(hidden), throwsException);
      },
    );

    test(
      'related titles and links are screened on both base and enriched details',
      () async {
        final hidden = _numberedSubject(
          90,
        ).copyWith(tags: const [AnimeTag(name: '情色')]);
        final catalog = _controller(
          storage,
          loadDetail: (_, _) async => _detailBundle,
          enrichDetail: (base, _) async => AnimeDetailBundle(
            subject: base.subject,
            episodes: base.episodes,
            characters: const [],
            staff: const [],
            recommendations: [
              AnimeRecommendation(subject: hidden, relation: '相关'),
              const AnimeRecommendation(subject: _otherSubject, relation: '相关'),
            ],
            watchLinks: const [
              ExternalWatchLink(provider: '成人视频', title: '线路1', url: ''),
              ExternalWatchLink(provider: '平台', title: '线路2', url: ''),
            ],
          ),
        );
        addTearDown(catalog.dispose);
        await catalog.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        await catalog.detail(_subject);
        await catalog.pendingDetailMetadata(_subject);
        final rich = await catalog.detail(_subject);
        expect(rich.recommendations.single.subject, _otherSubject);
        expect(rich.watchLinks.single.title, '线路2');
      },
    );

    test(
      'browse, calendar and a warm home cache all respect the boundary',
      () async {
        final hidden = _numberedSubject(
          8,
        ).copyWith(tags: const [AnimeTag(name: '肉番')]);
        final rows = [hidden, _subject];
        final catalog = _controller(
          storage,
          loadHome: (_, _) async => rows,
          loadQuery: (_, _, _) async =>
              CatalogPageResult(subjects: rows, nextCursor: '2'),
          loadSchedule: () async => {1: rows},
        );
        addTearDown(catalog.dispose);
        await catalog.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        final page = await catalog.queryCatalog(
          const CatalogQuery(contentType: SubjectContentType.anime),
        );
        expect(page.subjects, [_subject]);
        expect(page.nextCursor, '2');
        expect((await catalog.weeklySchedule())[1], [_subject]);
        await catalog.refreshHome();
        await catalog.settleWrites();
        expect(catalog.snapshot.homeFeed.index.map((s) => s.id), [1]);
        final reopened = await load();
        expect(reopened.snapshot.homeFeed.index.map((s) => s.id), [1]);
      },
    );

    test(
      'a newly tagged search result retires a stale card and its ready detail',
      () async {
        final catalog = await load(
          search: (_, _, _) async => [
            _subject.copyWith(restrictedContent: true),
            _otherSubject,
          ],
        );
        await catalog.detail(_subject);
        expect(catalog.snapshot.selectedSubjects, isNotEmpty);
        expect(await catalog.search('test'), [_otherSubject]);
        expect(catalog.snapshot.selectedSubjects, isEmpty);
        expect(catalog.snapshot.homeFeed.hero.title, isNot(_subject.title));
      },
    );

    test(
      'an opt-in detail can supply evidence for a sparse card after closing',
      () async {
        final catalog = _controller(
          storage,
          loadDetail: (subject, _) async => _detailForSubject(subject),
          enrichDetail: (_, _) async =>
              _detailForSubject(_subject.copyWith(restrictedContent: true)),
          search: (_, _, _) async => [_subject, _otherSubject],
        );
        addTearDown(catalog.dispose);
        await catalog.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
          showRestrictedContent: true,
        );
        await catalog.detail(_subject);
        await catalog.pendingDetailMetadata(_subject);
        expect(
          catalog.snapshot.selectedSubjects.values.single.subject.isRestricted,
          isTrue,
        );
        catalog.setShowRestrictedContent(false);
        expect(await catalog.search('test'), [_otherSubject]);
        expect(catalog.snapshot.homeFeed.hero.title, isNot(_subject.title));
        await catalog.loadForAccount(
          accountId: 'two',
          contextVersion: 2,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        expect(await catalog.search('test'), [_subject, _otherSubject]);
      },
    );

    test('unreadable cache cannot prevent closing the switch', () async {
      final catalog = await load();
      catalog.setShowRestrictedContent(true);
      await catalog.detail(_subject.copyWith(restrictedContent: true));
      storage.failReads = true;
      final closed = catalog.setShowRestrictedContent(false);
      expect(closed.selectedSubjects, isEmpty);
      expect(catalog.visibility.showRestricted, isFalse);
    });

    test(
      'late restriction removes the cached detail and stale search result',
      () async {
        final later = Completer<AnimeDetailBundle>();
        final catalog = _controller(
          storage,
          search: (_, _, _) async => [_subject, _otherSubject],
          loadDetail: (row, _) async => _detailForSubject(row),
          enrichDetail: (_, _) => later.future,
        );
        addTearDown(catalog.dispose);
        await catalog.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        expect(await catalog.search('test'), hasLength(2));
        await catalog.detail(_subject);
        final pending = catalog.pendingDetailMetadata(_subject);
        later.complete(
          _detailForSubject(_subject.copyWith(restrictedContent: true)),
        );
        await pending;
        expect(catalog.snapshot.selectedSubjects, isEmpty);
        expect(catalog.snapshot.homeFeed.hero.title, isNot(_subject.title));
        expect(await catalog.search('test'), [_otherSubject]);
        await expectLater(
          catalog.detail(_subject),
          throwsA(isA<RestrictedContentException>()),
        );
        catalog.setShowRestrictedContent(true);
        expect(await catalog.search('test'), hasLength(2));
        catalog.setShowRestrictedContent(false);
        expect(await catalog.search('test'), [_otherSubject]);
      },
    );

    test(
      'details block before lookup, after lookup and before prefetch',
      () async {
        final hidden = _subject.copyWith(tags: const [AnimeTag(name: '里番')]);
        var lookups = 0;
        var warmups = 0;
        final catalog = _controller(
          storage,
          loadDetail: (_, _) async {
            lookups++;
            return _detailForSubject(hidden);
          },
          prefetchPlayback: (_, _) => warmups++,
        );
        addTearDown(catalog.dispose);
        await catalog.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        await expectLater(catalog.detail(hidden), throwsException);
        expect(lookups, 0);
        await expectLater(catalog.detail(_otherSubject), throwsException);
        expect(lookups, 1);
        expect(warmups, 0);
        expect(catalog.snapshot.selectedSubjects, isEmpty);
      },
    );

    test(
      'both editions of an explicit film stay hidden while a live adaptation remains',
      () async {
        AnimeSubject film(
          String source,
          bool animation, {
          bool restricted = false,
        }) => AnimeSubject.fromJson({
          ..._subject.toJson(),
          'title': '同名电影',
          'originalTitle': 'Original Feature',
          'platform': '电影',
          'date': '2024-01-02',
          'source': source,
          'stableKey': source,
          'animation': animation,
          'restrictedContent': restricted,
        });
        final short = film('tmdb:movie:700', true);
        final known = film('bangumi:97102', true, restricted: true);
        final live = film('tmdb:movie:701', false);
        final catalog = await load(
          query: (_, _, _) async =>
              CatalogPageResult(subjects: [short, live, known]),
        );
        const query = CatalogQuery(contentType: SubjectContentType.movie);
        expect((await catalog.queryCatalog(query)).subjects, [live]);
        catalog.setShowRestrictedContent(true);
        final items = (await catalog.queryCatalog(query)).subjects;
        expect(items, hasLength(3));
        expect(items.first.isRestricted, isTrue);
        expect(items[1].isRestricted, isFalse);
      },
    );

    test(
      'tag gates precede the request and independent filters never coalesce',
      () async {
        final calls = <Completer<CatalogPageResult>>[];
        final catalog = await load(
          query: (_, _, _) {
            final next = Completer<CatalogPageResult>();
            calls.add(next);
            return next.future;
          },
        );
        Future<CatalogPageResult> tagged(
          String tag, {
          String region = '全部',
          int? quarter,
        }) => catalog.queryCatalog(
          CatalogQuery(
            contentType: SubjectContentType.anime,
            tags: [tag],
            year: 2024,
            quarter: quarter,
            region: region,
          ),
        );
        final blocked = [
          tagged('里番'),
          tagged('肉番'),
          tagged('Ｒ１８'),
          tagged('卖肉'),
        ];
        expect(calls, isEmpty);
        for (final result in await Future.wait(blocked)) {
          expect(result.subjects, isEmpty);
          expect(result.hasMore, isFalse);
        }
        final plain = [
          tagged('校园'),
          tagged('校园'),
          tagged('青春'),
          tagged('青春', region: '日本'),
          tagged('青春', quarter: 1),
        ];
        expect(calls, hasLength(4));
        for (final c in calls) {
          c.complete(const CatalogPageResult(subjects: []));
        }
        await Future.wait(plain);
        catalog.setShowRestrictedContent(true);
        final privatePage = tagged('里番');
        expect(calls, hasLength(5));
        catalog.setShowRestrictedContent(false);
        calls.last.complete(const CatalogPageResult(subjects: [_subject]));
        await expectLater(privatePage, throwsA(isA<AccountException>()));
        expect((await tagged('里番')).subjects, isEmpty);
        expect(calls, hasLength(5));
      },
    );

    test(
      'equal pages share only pending work, including synchronous failures',
      () async {
        final calls = <Completer<CatalogPageResult>>[];
        var reject = false;
        final catalog = await load(
          query: (query, settings, cursor) {
            if (reject) throw StateError('offline');
            final pending = Completer<CatalogPageResult>();
            calls.add(pending);
            return pending.future;
          },
        );
        Future<CatalogPageResult> page({
          SubjectContentType type = SubjectContentType.anime,
          String genre = '全部',
          String language = '全部',
          CatalogSortMode sort = CatalogSortMode.recommended,
          int? year,
          String? cursor,
        }) => catalog.queryCatalog(
          CatalogQuery(
            contentType: type,
            genre: genre,
            language: language,
            sort: sort,
            year: year,
          ),
          cursor: cursor,
        );
        final results = [
          for (var i = 0; i < 100; i++) page(),
          page(type: SubjectContentType.series),
          page(genre: '动作'),
          page(language: '日语'),
          page(sort: CatalogSortMode.latest),
          page(year: 2025),
          page(cursor: 'other'),
        ];
        expect(calls, hasLength(7));
        for (var i = 0; i < calls.length; i++) {
          calls[i].complete(
            CatalogPageResult(subjects: [_subject], nextCursor: '$i'),
          );
        }
        final pages = await Future.wait(results);
        expect(pages.take(100).map((p) => p.nextCursor).toSet(), {'0'});
        expect(pages.skip(100).map((p) => p.nextCursor), [
          '1',
          '2',
          '3',
          '4',
          '5',
          '6',
        ]);
        expect(
          () => pages.first.subjects[0] = _otherSubject,
          throwsUnsupportedError,
        );
        reject = true;
        await expectLater(page(), throwsStateError);
        reject = false;
        final next = page();
        expect(calls, hasLength(8));
        calls.last.complete(const CatalogPageResult(subjects: []));
        expect((await next).subjects, isEmpty);
      },
    );

    test(
      'late page completion cannot unbind a new account’s matching page',
      () async {
        final calls = <Completer<CatalogPageResult>>[];
        final catalog = await load(
          query: (_, _, _) {
            final pending = Completer<CatalogPageResult>();
            calls.add(pending);
            return pending.future;
          },
        );
        const query = CatalogQuery(contentType: SubjectContentType.anime);
        final previous = catalog.queryCatalog(query);
        await catalog.loadForAccount(
          accountId: 'two',
          contextVersion: 2,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        final current = catalog.queryCatalog(query);
        calls.first.complete(const CatalogPageResult(subjects: [_subject]));
        await expectLater(previous, throwsA(isA<AccountException>()));
        final shared = catalog.queryCatalog(query);
        expect(calls, hasLength(2));
        calls.last.complete(const CatalogPageResult(subjects: [_otherSubject]));
        expect((await shared).subjects.single, same(_otherSubject));
        expect((await current).subjects.single, same(_otherSubject));
      },
    );

    test(
      'repeated visits reuse decoded candidates until expiry or explicit invalidation',
      () async {
        var calls = 0;
        final controller = await load(
          loadHome: (type, _) async {
            calls++;
            return [calls == 1 ? _subject : _otherSubject];
          },
        );
        final first = await controller.candidatesForType(
          SubjectContentType.anime,
          waitForRefresh: true,
        );
        expect(first.single.subject.id, _subject.id);
        expect(() => first.clear(), throwsUnsupportedError);
        final reads = storage.reads;
        for (int i = 0; i < 20; i++) {
          final again = await controller.candidatesForType(
            SubjectContentType.anime,
            waitForRefresh: true,
          );
          expect(again.single.subject.id, _subject.id);
        }
        expect(storage.reads, reads);
        expect(calls, 1);
        clock = clock.add(const Duration(minutes: 31));
        expect(
          (await controller.discoverSubjects(waitForRefresh: true)).single.id,
          _otherSubject.id,
        );
        expect(calls, 2);
        await controller.invalidateMetadataCache('anime');
        await controller.discoverSubjects(waitForRefresh: true);
        expect(calls, 3);
        clock = clock.subtract(const Duration(hours: 1));
        await controller.discoverSubjects(waitForRefresh: true);
        expect(calls, 4);
      },
    );

    test('invalidating a category revokes its outstanding request', () async {
      final blocked = Completer<List<AnimeSubject>>();
      var calls = 0;
      final controller = await load(
        loadHome: (type, _) async {
          if (++calls == 1) return blocked.future;
          return [_otherSubject];
        },
      );
      final old = controller.discoverSubjects(waitForRefresh: true);
      await controller.invalidateMetadataCache('anime');
      final newer = controller.discoverSubjects(waitForRefresh: true);
      blocked.complete([_subject]);
      await old;
      expect((await newer).single.id, _otherSubject.id);
      expect(
        controller.cachedCandidates(SubjectContentType.anime).single.subject.id,
        _otherSubject.id,
      );
      expect(calls, 2);
      final reader = await load();
      expect(
        reader.cachedCandidates(SubjectContentType.anime).single.subject.id,
        _otherSubject.id,
      );
    });

    test(
      'cache write errors do not discard successful provider responses',
      () async {
        final controller = await load(
          loadHome: (type, _) async => [_otherSubject],
        );
        storage.failWrites = true;
        final result = await controller.discoverSubjects(waitForRefresh: true);
        expect(result.single.id, _otherSubject.id);
        expect(
          controller
              .cachedCandidates(SubjectContentType.anime)
              .single
              .subject
              .id,
          _otherSubject.id,
        );
        await controller.refreshHome();
        expect(controller.snapshot.homeFeed.recent.single.id, _otherSubject.id);
        expect(storage.values, isEmpty);
      },
    );

    test(
      'candidate caches belonging to a different server are not served',
      () async {
        final writer = await load(loadHome: (type, _) async => [_otherSubject]);
        await writer.refreshHome();
        final reader = await load();
        await reader.loadForAccount(
          accountId: 'two',
          contextVersion: 2,
          services: const ExternalServiceSettings().copyWith(
            playbackBackendEndpoint: 'https://another.example',
            playbackBackendSelfHosted: true,
          ),
          fallbackHomeFeed: _feed,
        );
        expect(
          reader.cachedCandidates(SubjectContentType.anime).single.subject.id,
          _subject.id,
        );
      },
    );

    test(
      'suggestions are invalidated by scope, expiry, empty results or account',
      () async {
        var calls = 0;
        final controller = await load(
          search: (_, _, type) async {
            calls++;
            return type == SubjectContentType.anime ? [_subject] : const [];
          },
        );
        Future<List<AnimeSubject>> find() =>
            controller.search('X', scope: SubjectContentType.anime);
        await find();
        await find();
        expect(calls, 1);
        clock = clock.add(const Duration(seconds: 4));
        await find();
        await controller.search('X');
        await controller.search('X');
        expect(calls, 4);
        await controller.loadForAccount(
          accountId: 'two',
          contextVersion: 2,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        await find();
        expect(calls, 5);
      },
    );

    test(
      'different stable IDs cannot share an in-flight or cached detail',
      () async {
        final controller = await load();
        final a = _subject.copyWith(stableKey: 'provider:A');
        final b = _subject.copyWith(stableKey: 'provider:B');
        final rows = await Future.wait([
          controller.detail(a),
          controller.detail(b),
        ]);
        expect(rows.map((d) => d.subject.stableKey), [
          'provider:A',
          'provider:B',
        ]);
        expect((await controller.detail(b)).subject.stableKey, 'provider:B');
      },
    );

    test(
      'an older suggestion finishing late cannot evict the submitted term',
      () async {
        final old = Completer<List<AnimeSubject>>();
        final queries = <String>[];
        final controller = await load(
          search: (query, _, _) {
            queries.add(query);
            return query == 'first'
                ? old.future
                : Future.value([_otherSubject]);
          },
        );
        final pending = controller.search('first');
        await controller.search('second');
        old.complete([_subject]);
        await pending;
        expect((await controller.search('second')).single.id, _otherSubject.id);
        expect(queries, ['first', 'second']);
      },
    );

    test(
      'identical pending suggestions and submissions share one lookup',
      () async {
        var calls = 0;
        final pending = Completer<List<AnimeSubject>>();
        final controller = await load(
          search: (_, _, _) {
            calls++;
            return pending.future;
          },
        );
        final list = Future.wait([
          controller.search(' example '),
          controller.search('example'),
        ]);
        pending.complete([_subject]);
        expect((await list).map((s) => s.single.id), [1, 1]);
        expect((await controller.search('example')).single.id, 1);
        expect(calls, 1);
      },
    );

    test(
      'failed lookup stays retryable and is not reported as an empty success',
      () async {
        var calls = 0;
        final controller = await load(
          search: (_, _, _) async {
            if (++calls == 1) throw TimeoutException('failed');
            return [_subject];
          },
        );
        await expectLater(
          controller.search('example'),
          throwsA(isA<TimeoutException>()),
        );
        expect((await controller.search('example')).single.id, 1);
        expect(calls, 2);
      },
    );

    test('a response from a replaced endpoint is rejected', () async {
      final pending = Completer<List<AnimeSubject>>();
      final controller = await load(search: (_, _, _) => pending.future);
      final first = controller.search('example');
      await controller.applyServices(
        const ExternalServiceSettings().copyWith(
          playbackBackendEndpoint: 'https://other.example',
          playbackBackendSelfHosted: true,
        ),
        contextVersion: 1,
      );
      pending.complete([_subject]);
      await expectLater(first, throwsA(isA<AccountException>()));
    });

    test(
      'an expired previously successful home remains stale on total failure',
      () async {
        var offline = false;
        final controller = await load(
          loadHome: (type, _) async => offline
              ? const []
              : [
                  switch (type) {
                    SubjectContentType.anime => _otherSubject,
                    SubjectContentType.series => _englishSeries,
                    SubjectContentType.movie => _movieSubject,
                  },
                ],
        );
        await controller.refreshHome();
        expect(controller.homeFresh, isTrue);
        final feed = controller.snapshot.homeFeed;
        final writes = storage.writeKeys.length;
        offline = true;
        clock = clock.add(const Duration(hours: 7));
        await controller.refreshHome();
        expect(controller.homeFresh, isFalse);
        expect(controller.snapshot.homeFeed, same(feed));
        expect(storage.writeKeys, hasLength(writes));
        expect((await load()).homeFresh, isFalse);
      },
    );

    test(
      'changing endpoints in-place drops old server candidates and home content',
      () async {
        final controller = await load(
          loadHome: (type, settings) async =>
              settings.playbackBackendSelfHosted ? const [] : [_otherSubject],
        );
        await controller.refreshHome();
        expect(
          controller
              .cachedCandidates(SubjectContentType.anime)
              .single
              .subject
              .id,
          _otherSubject.id,
        );
        await controller.applyServices(
          const ExternalServiceSettings().copyWith(
            playbackBackendEndpoint: 'https://another.example',
            playbackBackendSelfHosted: true,
          ),
          contextVersion: 1,
        );
        await controller.refreshHome();
        expect(
          controller
              .cachedCandidates(SubjectContentType.anime)
              .single
              .subject
              .id,
          _subject.id,
        );
        expect(controller.snapshot.homeFeed.recent.single.id, _subject.id);
      },
    );

    test(
      'a home refresh waiting on another category cannot reinstate an invalidated row',
      () async {
        final movie = Completer<List<AnimeSubject>>();
        int versions = 0;
        final controller = await load(
          loadHome: (type, _) async {
            if (type == SubjectContentType.movie) return movie.future;
            if (type == SubjectContentType.series) return [_englishSeries];
            return [++versions == 1 ? _subject : _otherSubject];
          },
        );
        final first = controller.refreshHome();
        await _flushAsync();
        await controller.invalidateMetadataCache('anime');
        expect(
          (await controller.discoverSubjects(waitForRefresh: true)).single.id,
          _otherSubject.id,
        );
        movie.complete([_movieSubject]);
        await first;
        expect(
          controller
              .cachedCandidates(SubjectContentType.anime)
              .single
              .subject
              .id,
          _otherSubject.id,
        );
        expect(controller.snapshot.homeFeed.recent.single.id, _otherSubject.id);
        expect(
          (await load()).snapshot.homeFeed.recent.single.id,
          _otherSubject.id,
        );
      },
    );

    test(
      'a total outage retains the last feed and its original expiry',
      () async {
        final controller = await load(
          loadHome: (_, _) => throw TimeoutException('offline'),
        );
        final initial = controller.snapshot;
        await controller.refreshHome();
        expect(controller.homeFresh, isFalse);
        expect(controller.snapshot, same(initial));
        expect(storage.writeKeys, isEmpty);
      },
    );

    test(
      'partial refresh updates available rows without renewing a stale group',
      () async {
        final controller = await load(
          loadHome: (type, _) async => switch (type) {
            SubjectContentType.movie => [_movieSubject],
            SubjectContentType.series => [_englishSeries],
            SubjectContentType.anime => throw TimeoutException('offline'),
          },
        );
        await controller.refreshHome();
        expect(controller.homeFresh, isFalse);
        final reboot = await load();
        expect(reboot.homeFresh, isFalse);
        expect(
          reboot.snapshot.homeFeed.movieHighlights.single.id,
          _movieSubject.id,
        );
        expect(reboot.snapshot.homeFeed.recent.single.id, _subject.id);
        expect(storage.values[CatalogController.animeMetadataCacheKey], isNull);
      },
    );

    testWidgets(
      'ready anime rows reach the screen before a five second group or blocked cache write',
      (tester) async {
        final controller = await load(
          loadHome: (type, _) async {
            if (type == SubjectContentType.movie) {
              await Future<void>.delayed(const Duration(seconds: 5));
              return [_movieSubject];
            }
            return type == SubjectContentType.anime
                ? [_otherSubject]
                : [_englishSeries];
          },
        );
        storage.blockNextWrite();
        var done = false;
        final refresh = controller.refreshHome().whenComplete(
          () => done = true,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        final visible = controller.snapshot.homeFeed.recent.single.id;
        expect(done, isFalse);
        storage.releaseWrite();
        await tester.pump(const Duration(seconds: 5));
        await refresh;
        expect(visible, _otherSubject.id);
        expect(
          controller.snapshot.homeFeed.movieHighlights.single.id,
          _movieSubject.id,
        );
      },
    );

    test(
      'cached home rows survive a missing chart and a failed reload',
      () async {
        final stored = await load(
          loadHome: (type, _) async => switch (type) {
            SubjectContentType.anime => [_otherSubject],
            SubjectContentType.series => [_englishSeries],
            SubjectContentType.movie => [_movieSubject],
          },
        );
        await stored.refreshHome();
        storage.values.remove(CatalogController.animeMetadataCacheKey);
        final reader = await load(loadHome: (_, _) async => []);
        expect(reader.snapshot.homeFeed.recent.single.id, _otherSubject.id);
        await reader.refreshHome();
        expect(reader.animeHomeUnavailable, isFalse);
        expect(reader.snapshot.homeFeed.recent.single.id, _otherSubject.id);
      },
    );

    test(
      'anime home publishes recent and index while another section is pending',
      () async {
        final delayed = Completer<List<AnimeSubject>>();
        final controller = await load(
          loadHome: (type, _) async => switch (type) {
            SubjectContentType.anime => [_otherSubject],
            SubjectContentType.movie => delayed.future,
            SubjectContentType.series => [_englishSeries],
          },
        );
        final refreshing = controller.refreshHome();
        await _flushAsync();
        final early = controller.snapshot.homeFeed;
        final freshEarly = controller.homeFresh;
        delayed.complete([_movieSubject]);
        await refreshing;
        expect(early.recent.single.id, _otherSubject.id);
        expect(early.index.single.id, _otherSubject.id);
        expect(freshEarly, isFalse);
        expect(
          controller.snapshot.homeFeed.movieHighlights.single.id,
          _movieSubject.id,
        );
        expect(controller.homeFresh, isTrue);
        expect(storage.writeKeys, hasLength(4));
      },
    );

    test(
      'a failed anime chart can retry by itself and never discards a good chart',
      () async {
        final calls = <SubjectContentType>[];
        var fail = true;
        final controller = await load(
          loadHome: (type, _) async {
            calls.add(type);
            return switch (type) {
              SubjectContentType.anime => fail ? [] : [_otherSubject],
              SubjectContentType.movie => [_movieSubject],
              SubjectContentType.series => [_englishSeries],
            };
          },
        );
        await controller.refreshHome();
        expect(controller.animeHomeUnavailable, isTrue);
        final before = controller.snapshot.homeFeed;
        calls.clear();
        fail = false;
        await controller.refreshAnimeHome();
        expect(calls, [SubjectContentType.anime]);
        expect(controller.animeHomeUnavailable, isFalse);
        final revised = controller.snapshot.homeFeed;
        expect(revised.index.single.id, _otherSubject.id);
        expect(revised.movieHighlights, same(before.movieHighlights));
        expect(revised.seriesHighlights, same(before.seriesHighlights));
        expect(revised.recommended, same(before.recommended));
        expect(
          (await load()).snapshot.homeFeed.recent.single.id,
          _otherSubject.id,
        );
        fail = true;
        await controller.refreshAnimeHome();
        expect(controller.animeHomeUnavailable, isFalse);
        expect(controller.snapshot.homeFeed, same(revised));
      },
    );

    test('home and category refreshes share provider work', () async {
      final calls = <SubjectContentType, int>{};
      final controller = await load(
        loadHome: (type, _) async {
          calls[type] = (calls[type] ?? 0) + 1;
          return [
            switch (type) {
              SubjectContentType.movie => _movieSubject,
              SubjectContentType.series => _englishSeries,
              SubjectContentType.anime => _subject,
            },
          ];
        },
      );
      await Future.wait([
        controller.refreshHome(),
        controller.refreshHome(),
        controller.discoverSubjects(waitForRefresh: true),
      ]);
      expect(calls.values, everyElement(1));
      expect(controller.homeFresh, isTrue);
      expect(storage.writeKeys, hasLength(4));
    });
  });

  test(
    'a transient retry carries forward server metadata and corrected part totals',
    () async {
      var attempts = 0;
      final subject = _subject.copyWith(totalEpisodes: 50);
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadDetail: (row, _) async => CatalogDetailPending(
          ++attempts == 1
              ? row.copyWith(totalEpisodes: 12, summary: '真实资料')
              : row,
        ),
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'test',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      await controller.detail(subject);
      final retry = await controller.detail(subject);
      expect(retry.subject.totalEpisodes, 12);
      expect(retry.subject.summary, '真实资料');
    },
  );

  test(
    'pending episode metadata cannot seed playback or be replaced by guessed offline rows',
    () async {
      int attempts = 0, prefetches = 0, enrichments = 0;
      final subject = _subject.copyWith(totalEpisodes: 12);
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadDetail: (_, _) async => switch (++attempts) {
          1 => CatalogDetailPending(subject),
          2 => CatalogOfflineDetail(subject),
          _ => _detailForSubject(subject),
        },
        prefetchPlayback: (_, _) {
          prefetches++;
        },
        enrichDetail: (base, _) async {
          enrichments++;
          return base;
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'test',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      expect(await controller.detail(subject), isA<CatalogDetailPending>());
      expect(await controller.detail(subject), isA<CatalogDetailPending>());
      expect(attempts, 2);
      expect(prefetches, 0);
      expect(enrichments, 0);
      expect(
        (await controller.detail(subject)).episodes.single.id,
        _episode.id,
      );
      expect(prefetches, 1);
      expect(enrichments, 1);
      expect(
        (await controller.detail(subject)).episodes.single.id,
        _episode.id,
      );
      expect(attempts, 3);
    },
  );

  test('offline episodes remain provisional until real rows arrive', () async {
    final subject = _subject.copyWith(totalEpisodes: 12);
    var attempts = 0, prefetches = 0;
    final controller = _controller(
      _MemoryCatalogStorage(),
      loadDetail: (_, _) async => ++attempts == 1
          ? CatalogOfflineDetail(subject)
          : _detailForSubject(subject),
      prefetchPlayback: (_, _) => prefetches++,
      // Optional cast metadata must never legitimize an offline index.
      enrichDetail: (base, _) async => AnimeDetailBundle(
        subject: subject,
        episodes: base.episodes,
        characters: const [],
        staff: const [],
        recommendations: const [],
      ),
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'test',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    expect(await controller.detail(subject), isA<CatalogOfflineDetail>());
    await Future<void>.delayed(Duration.zero);
    expect(prefetches, 0);
    expect((await controller.detail(subject)).episodes.single.id, _episode.id);
    expect(attempts, 2);
    expect(prefetches, 1);
  });

  test('many concurrent details keep a bounded immutable cache', () async {
    final sizes = <int>[];
    final controller = _controller(
      _MemoryCatalogStorage(),
      publish: (snapshot) => sizes.add(snapshot.selectedSubjects.length),
      loadDetail: (subject, _) async => _detailForSubject(subject),
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    final count = CatalogController.detailCacheLimit * 4;
    final details = await Future.wait([
      for (var id = 1; id <= count; id++)
        controller.detail(_numberedSubject(id)),
    ]);
    expect(details, hasLength(count));
    expect(sizes, hasLength(count));
    expect(
      sizes.every((size) => size <= CatalogController.detailCacheLimit),
      isTrue,
    );
    expect(
      controller.snapshot.selectedSubjects,
      hasLength(CatalogController.detailCacheLimit),
    );
    expect(
      () => controller.snapshot.selectedSubjects.clear(),
      throwsUnsupportedError,
    );
  });

  test(
    'cache hits keep hot details without publishing and evictions reload',
    () async {
      final requests = <int, int>{};
      var publications = 0;
      final controller = _controller(
        _MemoryCatalogStorage(),
        publish: (_) => publications++,
        loadDetail: (subject, _) async {
          requests.update(subject.id, (count) => count + 1, ifAbsent: () => 1);
          return _detailForSubject(subject);
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      for (var id = 1; id <= CatalogController.detailCacheLimit; id++) {
        await controller.detail(_numberedSubject(id));
      }
      final before = controller.snapshot;
      final publishedBefore = publications;
      final hot = await controller.detail(_numberedSubject(1));
      for (var hit = 0; hit < 100; hit++) {
        expect(
          identical(await controller.detail(_numberedSubject(1)), hot),
          isTrue,
        );
      }
      expect(identical(controller.snapshot, before), isTrue);
      expect(publications, publishedBefore);
      await controller.detail(
        _numberedSubject(CatalogController.detailCacheLimit + 1),
      );
      expect(
        controller.snapshot.selectedSubjects.values.map(
          (bundle) => bundle.subject.id,
        ),
        contains(1),
      );
      expect(
        controller.snapshot.selectedSubjects.values.map(
          (bundle) => bundle.subject.id,
        ),
        isNot(contains(2)),
      );
      // Published snapshots stay immutable, even after internal recency changes.
      expect(
        before.selectedSubjects.values.map((bundle) => bundle.subject.id),
        contains(2),
      );
      await controller.detail(_numberedSubject(2));
      expect(requests[1], 1);
      expect(requests[2], 2);
      expect(
        controller.snapshot.selectedSubjects,
        hasLength(CatalogController.detailCacheLimit),
      );
    },
  );

  for (final reload in [false, true]) {
    test(
      'late enrichment stays revoked after eviction (reload: $reload)',
      () async {
        final oldExtra = Completer<AnimeDetailBundle>();
        final newExtra = Completer<AnimeDetailBundle>();
        var enrichments = 0;
        var publications = 0;
        final controller = _controller(
          _MemoryCatalogStorage(),
          publish: (_) => publications++,
          // Deliberately reuse the same object: identity alone must not let the
          // old enrichment replace a fresh load after eviction.
          loadDetail: (subject, _) async =>
              subject.id == 1 ? _detailBundle : _detailForSubject(subject),
          enrichDetail: (bundle, _) {
            if (bundle.subject.id != 1) return Future.value(bundle);
            return ++enrichments == 1 ? oldExtra.future : newExtra.future;
          },
        );
        addTearDown(() {
          if (!oldExtra.isCompleted) oldExtra.complete(_detailBundle);
          if (!newExtra.isCompleted) newExtra.complete(_detailBundle);
          controller.dispose();
        });
        await controller.loadForAccount(
          accountId: 'one',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          fallbackHomeFeed: _feed,
        );
        for (var id = 1; id <= CatalogController.detailCacheLimit + 1; id++) {
          await controller.detail(_numberedSubject(id));
        }
        expect(
          controller.snapshot.selectedSubjects.values.map(
            (bundle) => bundle.subject.id,
          ),
          isNot(contains(1)),
        );
        expect(controller.pendingDetailMetadata(_numberedSubject(1)), isNull);
        if (reload) await controller.detail(_numberedSubject(1));
        final pending = controller.pendingDetailMetadata(_numberedSubject(1));
        if (reload) expect(pending, isNotNull);
        final before = publications;
        oldExtra.complete(
          _detailForSubject(_subject.copyWith(summary: 'stale extras')),
        );
        await _flushAsync();
        expect(publications, before);
        expect(
          controller.pendingDetailMetadata(_numberedSubject(1)),
          same(pending),
        );
        expect(
          controller.snapshot.selectedSubjects,
          hasLength(CatalogController.detailCacheLimit),
        );
        if (reload) {
          expect(
            controller.snapshot.selectedSubjects.values
                .where((bundle) => bundle.subject.id == 1)
                .single,
            same(_detailBundle),
          );
          final fresh = _detailForSubject(
            _subject.copyWith(summary: 'fresh extras'),
          );
          newExtra.complete(fresh);
          await _flushAsync();
          expect(
            controller.snapshot.selectedSubjects.values
                .where((bundle) => bundle.subject.id == 1)
                .single,
            same(fresh),
          );
          expect(publications, before + 1);
        } else {
          expect(
            controller.snapshot.selectedSubjects.values.map(
              (bundle) => bundle.subject.id,
            ),
            isNot(contains(1)),
          );
        }
      },
    );
  }

  test('optional enrichment does not promote an unread cold detail', () async {
    final extra = Completer<AnimeDetailBundle>();
    final controller = _controller(
      _MemoryCatalogStorage(),
      loadDetail: (subject, _) async => _detailForSubject(subject),
      enrichDetail: (bundle, _) =>
          bundle.subject.id == 1 ? extra.future : Future.value(bundle),
    );
    addTearDown(() {
      if (!extra.isCompleted) extra.complete(_detailBundle);
      controller.dispose();
    });
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    for (var id = 1; id <= CatalogController.detailCacheLimit; id++) {
      await controller.detail(_numberedSubject(id));
    }
    extra.complete(_detailForSubject(_subject.copyWith(summary: 'rich')));
    await _flushAsync();
    await controller.detail(
      _numberedSubject(CatalogController.detailCacheLimit + 1),
    );
    expect(
      controller.snapshot.selectedSubjects.values.map(
        (bundle) => bundle.subject.id,
      ),
      isNot(contains(1)),
    );
  });

  test(
    'account switch resets LRU and preserves the new scope single flight',
    () async {
      final old = Completer<AnimeDetailBundle>();
      final current = Completer<AnimeDetailBundle>();
      var requests = 0;
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadDetail: (subject, _) {
          if (subject.id != 1) return Future.value(_detailForSubject(subject));
          return ++requests == 1 ? old.future : current.future;
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'old',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      for (var id = 2; id <= CatalogController.detailCacheLimit + 1; id++) {
        await controller.detail(_numberedSubject(id));
      }
      final obsolete = controller.detail(_subject);
      final rejected = expectLater(obsolete, throwsA(isA<AccountException>()));
      await controller.loadForAccount(
        accountId: 'new',
        contextVersion: 2,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final first = controller.detail(_subject);
      old.complete(_detailBundle);
      await rejected;
      final second = controller.detail(_subject);
      expect(identical(first, second), isTrue);
      current.complete(_detailBundle);
      await Future.wait([first, second]);
      for (var id = 2; id <= CatalogController.detailCacheLimit; id++) {
        await controller.detail(_numberedSubject(id));
      }
      expect(requests, 2);
      expect(
        controller.snapshot.selectedSubjects,
        hasLength(CatalogController.detailCacheLimit),
      );
      expect(
        controller.snapshot.selectedSubjects.values
            .map((bundle) => bundle.subject.id)
            .toSet(),
        {for (var id = 1; id <= CatalogController.detailCacheLimit; id++) id},
      );
    },
  );

  test(
    'clearing details revokes in-flight entries instead of resurrecting cache',
    () async {
      final pending = Completer<AnimeDetailBundle>();
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadDetail: (_, _) => pending.future,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final request = controller.detail(_subject);
      controller.clearDetailCache();
      final assertion = expectLater(request, throwsA(isA<AccountException>()));
      pending.complete(_detailBundle);
      await assertion;
      expect(controller.snapshot.selectedSubjects, isEmpty);
    },
  );

  test('late optional metadata cannot leak across account scopes', () async {
    final extra = Completer<AnimeDetailBundle>();
    final published = <CatalogSnapshot>[];
    final controller = _controller(
      _MemoryCatalogStorage(),
      publish: published.add,
      enrichDetail: (_, _) => extra.future,
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'a',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    final before = controller.snapshot.homeCandidates;
    await controller.detail(_subject);
    expect(identical(controller.snapshot.homeCandidates, before), isTrue);
    await controller.loadForAccount(
      accountId: 'b',
      contextVersion: 2,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _otherFeed,
    );
    extra.complete(_detailBundle);
    await _flushAsync();
    expect(controller.snapshot.selectedSubjects, isEmpty);
    expect(published, hasLength(1));
  });

  test('ready detail and playback do not wait for optional metadata', () async {
    final enrichment = Completer<AnimeDetailBundle>();
    final prefetched = <AnimeSubject>[];
    final controller = _controller(
      _MemoryCatalogStorage(),
      enrichDetail: (_, _) => enrichment.future,
      prefetchPlayback: (subject, _) => prefetched.add(subject),
    );
    addTearDown(() {
      if (!enrichment.isCompleted) enrichment.complete(_detailBundle);
      controller.dispose();
    });
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    var ready = false;
    final detail = controller.detail(_subject).then((value) {
      ready = true;
      return value;
    });
    await Future<void>.delayed(Duration.zero);
    expect(
      ready,
      isTrue,
      reason: 'blocked Bangumi extras must not block episodes',
    );
    expect(prefetched, hasLength(1));
    expect((await detail).episodes, isNotEmpty);
    final pending = controller.pendingDetailMetadata(_subject);
    expect(pending, isNotNull);
    await controller.detail(_subject);
    expect(controller.pendingDetailMetadata(_subject), same(pending));
    enrichment.complete(_detailBundle);
    await pending;
    expect(controller.pendingDetailMetadata(_subject), isNull);
  });

  test(
    'failed optional metadata settles without removing playable episodes',
    () async {
      final extra = Completer<AnimeDetailBundle>();
      final controller = _controller(
        _MemoryCatalogStorage(),
        enrichDetail: (_, _) => extra.future,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final detail = await controller.detail(_subject);
      final pending = controller.pendingDetailMetadata(_subject);
      expect(pending, isNotNull);
      extra.completeError(TimeoutException('metadata'));
      await pending;
      expect(controller.pendingDetailMetadata(_subject), isNull);
      expect(await controller.detail(_subject), same(detail));
    },
  );

  test('simultaneous detail readers share the same network request', () async {
    final base = Completer<AnimeDetailBundle>();
    var requests = 0;
    final controller = _controller(
      _MemoryCatalogStorage(),
      loadDetail: (_, _) {
        requests++;
        return base.future;
      },
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    final first = controller.detail(_subject);
    final second = controller.detail(_subject);
    base.complete(_detailBundle);
    await Future.wait([first, second]);
    expect(requests, 1);
  });

  test(
    'schedule never invents weekdays from historical catalogue dates',
    () async {
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadHome: (_, _) async => [_subject],
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'test',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final schedule = await controller.weeklySchedule();
      expect(schedule.values.expand((items) => items), isEmpty);
    },
  );

  test(
    'schedule uses the calendar loader rather than home recommendations',
    () async {
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadHome: (_, _) async => throw StateError('must not load home'),
        loadSchedule: () async => {
          2: [_subject],
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      expect((await controller.weeklySchedule())[2]!.single.id, _subject.id);
    },
  );

  test('query response is discarded after an account switch', () async {
    final pending = Completer<CatalogPageResult>();
    final controller = _controller(
      _MemoryCatalogStorage(),
      loadQuery: (_, _, _) => pending.future,
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    final response = controller.queryCatalog(
      const CatalogQuery(contentType: SubjectContentType.anime, year: 2026),
    );
    await controller.loadForAccount(
      accountId: 'two',
      contextVersion: 2,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    final assertion = expectLater(response, throwsA(isA<AccountException>()));
    pending.complete(CatalogPageResult(subjects: [_subject]));
    await assertion;
  });

  test(
    'late detail from an old account cannot publish into the new scope',
    () async {
      final storage = _MemoryCatalogStorage();
      final detail = Completer<AnimeDetailBundle>();
      final published = <CatalogSnapshot>[];
      final controller = _controller(
        storage,
        publish: published.add,
        loadDetail: (_, _) => detail.future,
      );
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final oldDetail = controller.detail(_subject);
      await _flushAsync();
      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _otherFeed,
      );
      detail.complete(_detailBundle);

      await expectLater(oldDetail, throwsA(isA<AccountException>()));
      expect(controller.snapshot.homeFeed.hero.id, _otherSubject.id);
      expect(controller.snapshot.selectedSubjects, isEmpty);
      expect(published, isEmpty);
    },
  );

  test(
    'late home refresh neither writes nor publishes after account switch',
    () async {
      final storage = _MemoryCatalogStorage();
      final pending = {
        for (final type in SubjectContentType.values)
          type: Completer<List<AnimeSubject>>(),
      };
      final published = <CatalogSnapshot>[];
      final controller = _controller(
        storage,
        publish: published.add,
        loadHome: (type, _) => pending[type]!.future,
      );
      addTearDown(() {
        for (final completer in pending.values) {
          if (!completer.isCompleted) completer.complete(const []);
        }
        controller.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      final refresh = controller.refreshHome();
      await _flushAsync();
      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _otherFeed,
      );
      pending[SubjectContentType.anime]!.complete(const [_subject]);
      pending[SubjectContentType.series]!.complete(const []);
      pending[SubjectContentType.movie]!.complete(const []);
      await refresh;

      expect(
        storage.values,
        isNot(contains(CatalogController.homeFeedCacheKey)),
      );
      expect(controller.snapshot.homeFeed.hero.id, _otherSubject.id);
      expect(published, isEmpty);
    },
  );

  test('a reload waits for deletion of the invalidated home cache', () async {
    final db = _MemoryCatalogStorage();
    final c = _controller(db, loadHome: (_, _) async => [_otherSubject]);
    addTearDown(c.dispose);
    Future<CatalogLoadResult> load() => c.loadForAccount(
      accountId: 'a',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    await load();
    await c.refreshHome();
    expect(c.snapshot.homeFeed.hero.id, _otherSubject.id);
    final gate = db.deleteGate = Completer<void>();
    final expired = expectLater(
      c.invalidateTmdbCredential(),
      throwsA(isA<AccountException>()),
    );
    await _waitUntil(() => db.deletedKeys.isNotEmpty);
    var settled = false;
    final barrier = c.settleWrites().then((_) => settled = true);
    final reloaded = load();
    await _flushAsync();
    final early = settled;
    gate.complete();
    await expired;
    await barrier;
    expect((await reloaded).snapshot.homeFeed.hero.id, _feed.hero.id);
    expect(early, isFalse);
  });

  test(
    'a reload from the invalidation listener sees the deletion barrier',
    () async {
      final db = _MemoryCatalogStorage();
      Future<CatalogLoadResult>? reloaded;
      late final CatalogController c;
      var reload = false;
      Future<CatalogLoadResult> load() => c.loadForAccount(
        accountId: 'a',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      c = _controller(
        db,
        loadHome: (_, _) async => [_otherSubject],
        publish: (_) {
          if (reload) reloaded = load();
        },
      );
      addTearDown(c.dispose);
      await load();
      await c.refreshHome();
      reload = true;
      await expectLater(
        c.invalidateTmdbCredential(),
        throwsA(isA<AccountException>()),
      );
      expect((await reloaded!).snapshot.homeFeed.hero.id, _feed.hero.id);
    },
  );

  test(
    'invalidation captures the original account even behind an earlier write',
    () async {
      final db = _MemoryCatalogStorage();
      final c = _controller(db, loadHome: (_, _) async => [_otherSubject]);
      addTearDown(c.dispose);
      Future<CatalogLoadResult> load(String id) => c.loadForAccount(
        accountId: id,
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      await load('a');
      const a = 'account.a.${CatalogController.homeFeedCacheKey}';
      const b = 'account.b.${CatalogController.homeFeedCacheKey}';
      db.values[a] = {'old': 'a'};
      db.values[b] = {'old': 'b'};
      db.values[CatalogController.animeMetadataCacheKey] = {'old': 'anime'};
      db.blockNextWrite();
      final refresh = c.refreshHome();
      await _waitUntil(() => db.blockedKey != null);
      final expired = expectLater(
        c.invalidateTmdbCredential(),
        throwsA(isA<AccountException>()),
      );
      final invalidate = c.invalidateMetadataCache('anime');
      final switched = load('b');
      db.releaseWrite();
      await refresh;
      await expired;
      await invalidate;
      await switched;
      expect(db.values, isNot(contains(a)));
      expect(db.values[b], {'old': 'b'});
      expect(
        db.values,
        isNot(contains(CatalogController.animeMetadataCacheKey)),
      );
    },
  );

  test(
    'failed cache deletion is observable and does not poison retries',
    () async {
      final db = _MemoryCatalogStorage();
      final c = _controller(db);
      addTearDown(c.dispose);
      await c.loadForAccount(
        accountId: 'a',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      const key = CatalogController.movieMetadataCacheKey;
      db.values[key] = 'cached';
      db.failDeletes = true;
      await expectLater(c.invalidateTmdbCredential(), throwsStateError);
      expect(db.values[key], 'cached');
      db.failDeletes = false;
      await c.invalidateTmdbCredential();
      expect(db.values, isNot(contains(key)));
    },
  );

  test(
    'backend endpoint changes invalidate catalog caches and loaders',
    () async {
      final storage = _MemoryCatalogStorage();
      final seenEndpoints = <String>[];
      final controller = _controller(
        storage,
        search: (_, services, _) async {
          seenEndpoints.add(services.playbackBackendEndpoint);
          return const [];
        },
      );
      addTearDown(controller.dispose);
      for (final key in const [
        CatalogController.homeFeedCacheKey,
        CatalogController.animeMetadataCacheKey,
        CatalogController.seriesMetadataCacheKey,
        CatalogController.movieMetadataCacheKey,
      ]) {
        storage.values[key] = {'old': true};
      }

      const initial = ExternalServiceSettings();
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
        services: initial,
        fallbackHomeFeed: _feed,
      );
      final changed = initial.copyWith(
        playbackBackendEndpoint: 'https://catalog-next.example',
        playbackBackendSelfHosted: true,
      );
      await controller.applyServices(changed, contextVersion: 1);
      await controller.search('test');

      expect(
        storage.deletedKeys.toSet(),
        containsAll({
          CatalogController.homeFeedCacheKey,
          CatalogController.animeMetadataCacheKey,
          CatalogController.seriesMetadataCacheKey,
          CatalogController.movieMetadataCacheKey,
        }),
      );
      expect(seenEndpoints.single, 'https://catalog-next.example');
    },
  );

  test(
    'settings invalidation waits for an older cache write before deleting',
    () async {
      final storage = _MemoryCatalogStorage();
      final controller = _controller(
        storage,
        loadHome: (type, _) async =>
            type == SubjectContentType.anime ? const [_subject] : const [],
      );
      addTearDown(() {
        storage.releaseWrite();
        controller.dispose();
      });
      const initial = ExternalServiceSettings();
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
        services: initial,
        fallbackHomeFeed: _feed,
      );
      storage.blockNextWrite();
      final refresh = controller.refreshHome();
      await _waitUntil(() => storage.blockedKey != null);
      final changed = initial.copyWith(
        playbackBackendEndpoint: 'https://catalog-next.example',
        playbackBackendSelfHosted: true,
      );
      final invalidate = controller.applyServices(changed, contextVersion: 1);
      await _flushAsync();
      storage.releaseWrite();
      await Future.wait([refresh, invalidate]);

      expect(
        storage.values,
        isNot(contains(CatalogController.homeFeedCacheKey)),
      );
    },
  );

  test(
    'ranking evidence is shared while the composed home cache is account scoped',
    () async {
      final storage = _MemoryCatalogStorage();
      final controller = _controller(
        storage,
        loadCandidates: (type, _) async => type == SubjectContentType.anime
            ? [
                CatalogCandidate(
                  subject: _subject,
                  externalIds: const {'imdb': 'tt0123456'},
                  evidence: CatalogRankingEvidence(
                    batchId: 'bangumi:anime:test',
                    rankedAt: DateTime.utc(2026, 8, 2, 12),
                    globalScore: 0.8,
                    lists: const [
                      CatalogRankingListEntry(
                        provider: 'bangumi',
                        kind: 'heat',
                        rank: 1,
                      ),
                    ],
                  ),
                ),
              ]
            : const [],
      );
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      await controller.refreshHome();

      expect(
        storage.values,
        contains('account.account-a.${CatalogController.homeFeedCacheKey}'),
      );
      expect(
        storage.values,
        isNot(contains(CatalogController.homeFeedCacheKey)),
      );
      final metadata = storage.values[CatalogController.animeMetadataCacheKey];
      expect(metadata, isA<Map>());
      expect(
        ((metadata as Map)['rankings'] as List).single['globalScore'],
        0.8,
      );
      expect(metadata.toString(), isNot(contains('tt0123456')));

      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _otherFeed,
      );
      expect(
        controller
            .cachedCandidates(SubjectContentType.anime)
            .first
            .evidence
            .batchId,
        'bangumi:anime:test',
      );
      expect(
        controller.cachedCandidates(SubjectContentType.anime).first.workKey,
        canonicalWorkKey(_subject, externalIds: const {'imdb': 'tt0123456'}),
      );
    },
  );

  test(
    'one empty or failed type does not block the other home groups',
    () async {
      final storage = _MemoryCatalogStorage();
      final published = <CatalogSnapshot>[];
      final controller = _controller(
        storage,
        publish: published.add,
        loadCandidates: (type, _) async => switch (type) {
          SubjectContentType.anime => const [],
          SubjectContentType.series => throw StateError('series unavailable'),
          SubjectContentType.movie => [
            CatalogCandidate(
              subject: _movieSubject,
              evidence: const CatalogRankingEvidence(globalScore: 0.9),
            ),
          ],
        },
      );
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: null,
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      await controller.refreshHome();

      expect(published, hasLength(1));
      expect(
        controller.snapshot.homeFeed.movieHighlights,
        contains(_movieSubject),
      );
      expect(
        controller
            .cachedCandidates(SubjectContentType.movie)
            .single
            .evidence
            .globalScore,
        0.9,
      );
    },
  );

  test('a complete 120-item series or movie cache remains fresh', () async {
    final storage = _MemoryCatalogStorage();
    final movies = [
      for (var index = 0; index < 120; index++)
        CatalogCandidate(
          subject: AnimeSubject(
            id: 10000 + index,
            title: 'Movie $index',
            originalTitle: 'Movie $index',
            summary: '',
            coverUrl: null,
            bannerUrl: null,
            date: '2026-01-01',
            platform: 'Movie',
            language: 'en',
            region: 'US',
            status: 'released',
            categories: const [],
            tags: const [],
            totalEpisodes: 1,
            source: 'tmdb:movie:${10000 + index}',
          ),
          contentType: SubjectContentType.movie,
        ),
    ];
    final writer = _controller(
      storage,
      loadCandidates: (type, _) async =>
          type == SubjectContentType.movie ? movies : const [],
    );
    await writer.loadForAccount(
      accountId: 'account-a',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    await writer.refreshHome();
    writer.dispose();

    var refreshCalls = 0;
    final reader = _controller(
      storage,
      loadCandidates: (type, _) async {
        if (type == SubjectContentType.movie) refreshCalls++;
        return const [];
      },
    );
    addTearDown(reader.dispose);
    await reader.loadForAccount(
      accountId: 'account-b',
      contextVersion: 2,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _otherFeed,
    );

    expect(await reader.movieSubjects(), hasLength(120));
    await _flushAsync();
    expect(refreshCalls, 0);
  });

  test('Bangumi calendar evidence drives the new-anime ordering', () async {
    final storage = _MemoryCatalogStorage();
    final calendar = CatalogCandidate(
      subject: _subject,
      evidence: const CatalogRankingEvidence(
        globalScore: 0.1,
        lists: [
          CatalogRankingListEntry(
            provider: 'bangumi',
            kind: 'calendar',
            rank: 1,
          ),
        ],
      ),
    );
    final popular = CatalogCandidate(
      subject: _otherSubject,
      evidence: const CatalogRankingEvidence(globalScore: 1),
    );
    final controller = _controller(
      storage,
      loadCandidates: (type, _) async =>
          type == SubjectContentType.anime ? [popular, calendar] : const [],
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: null,
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    await controller.refreshHome();

    expect(controller.snapshot.homeFeed.recent.first.id, _subject.id);
  });

  test('successful category refresh replaces stale candidates', () async {
    final storage = _MemoryCatalogStorage();
    final writer = _controller(
      storage,
      loadCandidates: (type, _) async => type == SubjectContentType.anime
          ? [CatalogCandidate(subject: _subject)]
          : const [],
    );
    await writer.loadForAccount(
      accountId: 'account-a',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    await writer.refreshHome();
    writer.dispose();

    final reader = _controller(
      storage,
      loadCandidates: (type, _) async => type == SubjectContentType.anime
          ? [CatalogCandidate(subject: _otherSubject)]
          : const [],
    );
    addTearDown(reader.dispose);
    await reader.loadForAccount(
      accountId: 'account-b',
      contextVersion: 2,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _otherFeed,
    );
    await reader.invalidateMetadataCache('anime');

    final refreshed = await reader.discoverSubjects(waitForRefresh: true);
    expect(refreshed.map((item) => item.id), [_otherSubject.id]);
    expect(
      reader
          .cachedCandidates(SubjectContentType.anime)
          .map((item) => item.subject.id),
      [_otherSubject.id],
    );
  });

  test(
    'region drama queries preserve provider genre and keep Korean metadata matches',
    () async {
      final seenGenres = <String>[];
      final controller = _controller(
        _MemoryCatalogStorage(),
        loadQuery: (query, _, _) async {
          seenGenres.add(query.genre);
          return const CatalogPageResult(
            subjects: [_koreanSeriesWithoutRegion, _englishSeries],
          );
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );

      final result = await controller.queryCatalog(
        const CatalogQuery(contentType: SubjectContentType.series, genre: '韩剧'),
      );

      expect(seenGenres, ['韩剧']);
      expect(result.subjects.map((subject) => subject.id), [901]);
      expect(result.nextCursor, isNull);
    },
  );

  test('all regional drama genres are forwarded to the provider', () async {
    final seenGenres = <String>[];
    final controller = _controller(
      _MemoryCatalogStorage(),
      loadQuery: (query, _, _) async {
        seenGenres.add(query.genre);
        return const CatalogPageResult(subjects: []);
      },
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );
    for (final genre in const ['韩剧', '美剧', '英剧', '日剧']) {
      await controller.queryCatalog(
        CatalogQuery(contentType: SubjectContentType.series, genre: genre),
      );
    }
    expect(seenGenres, ['韩剧', '美剧', '英剧', '日剧']);
  });

  test('English regional genres never cross-match populated regions', () {
    final us = AnimeSubject.fromJson({
      ..._englishSeries.toJson(),
      'region': 'US',
      'language': 'en',
    });
    final gb = AnimeSubject.fromJson({
      ..._englishSeries.toJson(),
      'region': 'GB',
      'language': 'en',
    });
    expect(
      catalogSubjectMatchesQuery(
        us,
        const CatalogQuery(contentType: SubjectContentType.series, genre: '英剧'),
      ),
      isFalse,
    );
    expect(
      catalogSubjectMatchesQuery(
        gb,
        const CatalogQuery(contentType: SubjectContentType.series, genre: '美剧'),
      ),
      isFalse,
    );
  });

  test(
    'mixed aliases choose the earliest compatible year and never reuse displaced aliases',
    () {
      AnimeSubject row(
        String key,
        String title,
        String original,
        String? year,
      ) => AnimeSubject.fromJson({
        'source': key,
        'stableKey': key,
        'id': 1,
        'title': title,
        'originalTitle': original,
        'platform': 'Movie',
        'date': year,
      });
      final rows = [
        row('tmdb:movie:1', '不同年份', 'Alpha', '2024'),
        row('tmdb:movie:2', '早先作品', 'ＡＢ', '2026'),
        row('tmdb:movie:3', '另一个', 'Alpha', '2026'),
        row('archive:1', 'A-lpha', 'ＡＢ', '2026'),
        row('tmdb:movie:4', 'A.lpha', '', null),
        row('commons:5', 'A lpha', '', '2024'),
        row('peertube:6', 'Ａ－Ｂ', '', null),
      ];
      final merged = uniqueCatalogSubjects(
        rows.map((s) => s),
        preferChinese: true,
      );
      expect(merged.map((s) => s.source), [
        'commons:5',
        'archive:1',
        'tmdb:movie:3',
        'tmdb:movie:4',
        'peertube:6',
      ]);
      expect(merged[1].title, '早先作品');
      expect(merged.first.title, '不同年份');
    },
  );

  for (final animation in [true, false]) {
    test(
      'duplicate cards retain explicit animation=$animation for the same identity',
      () {
        final sparse = _subject.copyWith(source: 'tmdb:movie:7');
        final full = sparse.copyWith(animation: animation);
        for (final rows in [
          [sparse, full],
          [full, sparse],
        ]) {
          for (final chinese in [true, false]) {
            final merged = uniqueCatalogSubjects(
              rows,
              preferChinese: chinese,
            ).single;
            expect(merged.animation, animation);
            expect(merged.identityKey, sparse.identityKey);
          }
        }
      },
    );
  }

  test(
    'catalog dedup keeps direct identity and preferred Chinese metadata',
    () {
      const direct = AnimeSubject(
        id: 1,
        title: 'Example Show',
        originalTitle: 'Example Show',
        summary: 'No metadata.',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'Movie',
        language: '日语',
        region: '日本',
        status: '连载中',
        categories: [],
        tags: [],
        totalEpisodes: 1,
        source: 'archive:item',
      );
      const bangumi = AnimeSubject(
        id: 99,
        title: '示例动画',
        originalTitle: 'Example Show',
        summary: '这是一段完整的中文简介。',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'Movie',
        language: '日语',
        region: '日本',
        status: '连载中',
        categories: [],
        tags: [],
        totalEpisodes: 1,
        source: 'bangumi',
      );
      final merged = uniqueCatalogSubjects([
        direct,
        bangumi,
      ], preferChinese: true).single;

      expect(merged.source, 'archive:item');
      expect(merged.title, '示例动画');
      expect(merged.summary, '这是一段完整的中文简介。');
    },
  );

  test(
    'catalog dedup does not merge same-title entries without cross-source proof',
    () {
      const first = AnimeSubject(
        id: 501,
        title: '同名作品',
        originalTitle: 'Same Title',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'TV',
        language: '',
        region: '',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 12,
        source: 'tmdb:tv',
        stableKey: 'tmdb:tv:501',
      );
      const second = AnimeSubject(
        id: 502,
        title: '同名作品',
        originalTitle: 'Same Title',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'TV',
        language: '',
        region: '',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 12,
        source: 'tmdb:tv',
        stableKey: 'tmdb:tv:502',
      );

      expect(
        uniqueCatalogSubjects([first, second], preferChinese: true),
        hasLength(2),
      );
    },
  );
}

AnimeSubject _numberedSubject(int id) => AnimeSubject.fromJson({
  ..._subject.toJson(),
  'id': id,
  'title': 'Show $id',
  'stableKey': 'bangumi:$id',
});

AnimeDetailBundle _detailForSubject(AnimeSubject subject) => AnimeDetailBundle(
  subject: subject,
  episodes: const [_episode],
  characters: const [],
  staff: const [],
  recommendations: const [],
);

CatalogController _controller(
  _MemoryCatalogStorage storage, {
  CatalogSnapshotPublisher? publish,
  DateTime Function()? now,
  CatalogSearchLoader? search,
  CatalogHomeLoader? loadHome,
  CatalogCandidateLoader? loadCandidates,
  CatalogQueryLoader? loadQuery,
  CatalogScheduleLoader? loadSchedule,
  CatalogDetailLoader? loadDetail,
  CatalogDetailEnricher? enrichDetail,
  CatalogPlaybackPrefetcher? prefetchPlayback,
}) => CatalogController(
  storage: storage,
  publishSnapshot: publish ?? (_) {},
  search: search ?? (_, _, _) async => const [],
  loadHome: loadHome ?? (_, _) async => const [],
  loadCandidates: loadCandidates,
  loadQuery: loadQuery,
  loadSchedule: loadSchedule,
  loadDetail: loadDetail ?? (_, _) async => _detailBundle,
  enrichDetail: enrichDetail ?? (bundle, _) async => bundle,
  prefetchPlayback: prefetchPlayback ?? (_, _) {},
  fallbackSeries: const [],
  fallbackMovies: const [],
  now: now ?? () => DateTime.utc(2026, 8, 2, 12),
);

final class _MemoryCatalogStorage implements CacheStore {
  final Map<String, Object?> values = {};
  final List<String> writeKeys = [];
  final List<String> deletedKeys = [];
  Completer<void>? _nextGate;
  Completer<void>? _activeGate;
  String? blockedKey;

  int reads = 0;
  bool failReads = false;
  bool failWrites = false;
  bool failDeletes = false;
  Completer<void>? deleteGate;
  @override
  Object? get(String key) {
    reads++;
    if (failReads) throw StateError('cache unavailable');
    return values[key];
  }

  @override
  Future<void> put(String key, Object? value) async {
    writeKeys.add(key);
    if (failWrites) throw StateError('full');
    final gate = _nextGate;
    if (gate != null) {
      _nextGate = null;
      _activeGate = gate;
      blockedKey = key;
      await gate.future;
      _activeGate = null;
      blockedKey = null;
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    deletedKeys.add(key);
    if (failDeletes) throw StateError('delete failed');
    if (deleteGate case final gate?) await gate.future;
    values.remove(key);
  }

  void blockNextWrite() => _nextGate = Completer<void>();

  void releaseWrite() {
    final gate = _activeGate ?? _nextGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    _nextGate = null;
  }
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition was not reached');
}

Future<void> _flushAsync() async {
  for (var attempt = 0; attempt < 10; attempt++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const _subject = AnimeSubject(
  id: 1,
  title: 'Example Show',
  originalTitle: 'Example Show',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 1,
);

const _otherSubject = AnimeSubject(
  id: 2,
  title: 'Other Show',
  originalTitle: 'Other Show',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-02',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 1,
);

const _movieSubject = AnimeSubject(
  id: 3,
  title: 'Example Movie',
  originalTitle: 'Example Movie',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: 'https://image.example/movie.jpg',
  date: '2026-08-01',
  platform: 'Movie',
  language: 'en',
  region: 'US',
  status: 'released',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'tmdb:movie:3',
);

const _koreanSeriesWithoutRegion = AnimeSubject(
  id: 901,
  title: '地区缺失的韩剧',
  originalTitle: 'Korean Series Without Region',
  summary: '测试语言字段足以识别韩剧。',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: 'ko',
  region: '',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 12,
  source: 'tmdb:series:901',
);

const _englishSeries = AnimeSubject(
  id: 902,
  title: 'English Series',
  originalTitle: 'English Series',
  summary: '测试非韩剧不会混入结果。',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: 'en',
  region: 'United States',
  status: 'Ended',
  categories: [],
  tags: [],
  totalEpisodes: 12,
  source: 'tmdb:series:902',
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '第一集',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '',
);

const _feed = AnimeHomeFeed(
  hero: _subject,
  recent: [_subject],
  recommended: [_subject],
  index: [_subject],
  categories: [],
  tags: [],
);

const _otherFeed = AnimeHomeFeed(
  hero: _otherSubject,
  recent: [_otherSubject],
  recommended: [_otherSubject],
  index: [_otherSubject],
  categories: [],
  tags: [],
);

const _detailBundle = AnimeDetailBundle(
  subject: _subject,
  episodes: [_episode],
  characters: [],
  staff: [],
  recommendations: [],
  watchLinks: [],
);
