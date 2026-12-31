import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/gestures.dart';
import 'package:anime/src/accounts/local_account_repository.dart';

import 'package:anime/src/app/anime_app.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/sources/external_source_adapters.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

const _internalMetadataProviderNames = [
  'Bangumi',
  'AniList',
  'Jikan',
  'Kitsu',
  'Cinemeta',
  'TVMaze',
  'Wikidata',
  'Wikimedia',
  'Archive',
  'PeerTube',
  'MyAnimeList',
];

void _expectInternalMetadataProvidersHidden() {
  for (final provider in _internalMetadataProviderNames) {
    expect(
      find.textContaining(provider, findRichText: true),
      findsNothing,
      reason: '$provider should stay hidden from public-facing copy',
    );
  }
}

void main() {
  testWidgets(
    'switching between opted-in accounts never repeats a private catalogue query',
    (tester) async {
      _QueryTrackingController.requests.clear();
      final c = await _mountCatalogView(
        tester,
        const MetadataHubPage(kind: MetadataHubKind.anime),
        create: _QueryTrackingController.new,
      );
      c.contentMode(true);
      await tester.pumpAndSettle();
      await tester.tap(find.text('更多标签'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('catalog-tag-search')),
        '肉番',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('catalog-choice-肉番')));
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests.last.$1.tags, ['肉番']);
      c.switchFixtureAccount();
      await tester.pumpAndSettle();
      expect(find.textContaining('肉番'), findsNothing);
      expect(
        _QueryTrackingController.requests.where(
          (req) => req.$1.tags.contains('肉番'),
        ),
        hasLength(1),
      );
    },
  );

  testWidgets(
    'phone section picker supports the full group list, quarter, and reset',
    (tester) async {
      _QueryTrackingController.requests.clear();
      await _mountQueryHub(tester, width: 390);
      await tester.tap(find.text('更多标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('全部分组'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('动画制作'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('catalog-choice-京阿尼')));
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('更多筛选'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '4–6月'));
      await tester.pumpAndSettle();
      final q = _QueryTrackingController.requests.last.$1;
      expect(q.year, DateTime.now().year);
      expect(q.quarter, 2);
      expect(q.tags, ['京阿尼']);
      await tester.tap(find.byTooltip('重置筛选'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('重置筛选'), findsNothing);
      expect(find.textContaining('京阿尼'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the animated shelf favors a saved matching edition and keeps different years',
    (tester) async {
      final other = _savedAnimatedFilm.copyWith(
        source: 'tmdb:movie:477',
        stableKey: 'tmdb:movie:477',
        animation: true,
      );
      final remake = AnimeSubject.fromJson({
        ...other.toJson(),
        'id': 478,
        'date': '2020-01-02',
        'stableKey': 'tmdb:movie:478',
        'source': 'tmdb:movie:478',
      });
      _QueryTrackingController.loader = (q, cursor) async => cursor == null
          ? CatalogPageResult(
              subjects: [other, _movieSubject],
              nextCursor: 'more',
            )
          : CatalogPageResult(subjects: [_savedAnimatedFilm, remake]);
      addTearDown(() => _QueryTrackingController.loader = null);
      final controller = await _mountCatalogView(
        tester,
        const MetadataHubPage(kind: MetadataHubKind.animatedFilm),
        create: _SavedFilmController.new,
      );
      final cards = tester
          .widgetList<PosterCard>(find.byType(PosterCard))
          .map((w) => w.subject.identityKey);
      expect(
        cards,
        unorderedEquals([_savedAnimatedFilm.identityKey, remake.identityKey]),
      );
      expect(
        (controller as _SavedFilmController).saved.first.subject,
        same(_savedAnimatedFilm),
      );
      expect(controller.saved.first.positionSeconds, 310);
    },
  );

  testWidgets(
    'unsupported facets explain how to recover while keeping the working genre',
    (tester) async {
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (q, cursor) async {
        if (q.tags.isNotEmpty) throw UnsupportedCatalogFacets();
        return const CatalogPageResult(subjects: [_movieSubject]);
      };
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester, kind: MetadataHubKind.movie);
      await tester.tap(find.widgetWithText(FilterChip, '科幻'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '友情'));
      await tester.pumpAndSettle();
      expect(find.text('当前片库暂不支持这组筛选'), findsOneWidget);
      await tester.tap(find.text('清除暂不支持的条件'));
      await tester.pumpAndSettle();
      final query = _QueryTrackingController.requests.last.$1;
      expect(query.tags, isEmpty);
      expect(query.genre, '科幻');
      expect(find.text('Inception'), findsWidgets);
    },
  );
  testWidgets(
    'a public film card keeps animation evidence and hides only weak tags',
    (tester) async {
      final item = _movieSubject.copyWith(
        title: '普通喜剧',
        animation: true,
        stableKey: 'tmdb:movie:627',
        tags: const [
          AnimeTag(name: '卖肉'),
          AnimeTag(name: '成长'),
        ],
      );
      _QueryTrackingController.loader = (_, _) async =>
          CatalogPageResult(subjects: [item]);
      addTearDown(() => _QueryTrackingController.loader = null);
      final c = await _mountCatalogView(
        tester,
        const MetadataHubPage(kind: MetadataHubKind.animatedFilm),
        create: _QueryTrackingController.new,
      );
      AnimeSubject shown() =>
          tester.widget<PosterCard>(find.byType(PosterCard).first).subject;
      expect(shown().tags.map((t) => t.name), ['成长']);
      expect(shown().identityKey, item.identityKey);
      expect(usesAnimationSources(shown()), isTrue);
      c.contentMode(true);
      await tester.pumpAndSettle();
      expect(shown().tags.map((t) => t.name), ['卖肉', '成长']);
    },
  );

  testWidgets('movie search and its animated tab do not mix adaptations', (
    tester,
  ) async {
    await _mountCatalogView(
      tester,
      const SearchPage(keyword: '同名', scope: SubjectContentType.movie),
      create: _FilmSearch.new,
      width: 430,
    );
    Finder film(String title) => find.byWidgetPredicate(
      (w) => w is PosterCard && w.subject.title == title,
    );
    expect(film('同名 真人剧场版'), findsOneWidget);
    expect(film('同名 动画电影'), findsNothing);
    await tester.tap(find.widgetWithText(FilterChip, '动画电影'));
    await tester.pumpAndSettle();
    expect(film('同名 动画电影'), findsOneWidget);
    expect(film('同名 真人剧场版'), findsNothing);
    expect(
      tester.widget<AppChrome>(find.byType(AppChrome)).active,
      ChromeDestination.animatedFilm,
    );
    await tester.tap(find.widgetWithText(FilterChip, '全部'));
    await tester.pumpAndSettle();
    expect(film('同名 真人剧场版'), findsOneWidget);
    expect(film('同名 动画电影'), findsOneWidget);
  });

  test('legacy category and tag preferences lead to the single library', () {
    for (final value in ['category', 'tag', 'browse']) {
      expect(
        HomePreferences.fromJson({'defaultTab': value}).defaultTab,
        AnimeHomeTab.browse,
      );
    }
    expect(AnimeHomeTab.values.map((tab) => tab.label), ['最近更新', '推荐', '片库']);
  });

  testWidgets(
    'home library queries the selected section and preserves its own navigation',
    (tester) async {
      _QueryTrackingController.requests.clear();
      await _mountCatalogView(
        tester,
        const CatalogPage(),
        create: _QueryTrackingController.new,
      );
      await tester.tap(find.text('片库'));
      await tester.pumpAndSettle();
      expect(
        _QueryTrackingController.requests.single.$1.contentType,
        SubjectContentType.anime,
      );
      expect(find.byType(AppChrome), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('library-sections')),
          matching: find.text('动画电影'),
        ),
      );
      await tester.pumpAndSettle();
      final query = _QueryTrackingController.requests.last.$1;
      expect(query.contentType, SubjectContentType.movie);
      expect(query.movieScope, CatalogMovieScope.animation);
      expect(
        tester.widget<AppChrome>(find.byType(AppChrome)).active,
        ChromeDestination.home,
      );
      expect(find.text('Inception'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mobile film tabs route through the single movie destination', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(390, 850));
    _QueryTrackingController.requests.clear();
    await tester.pumpWidget(
      _catalogFixture(const AnimeApp(), create: _QueryTrackingController.new),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('番剧').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('动画电影'));
    await tester.pumpAndSettle();
    expect(
      _QueryTrackingController.requests.last.$1.movieScope,
      CatalogMovieScope.animation,
    );
    expect(find.byTooltip('我的'), findsOneWidget);
    expect(find.byTooltip('电影'), findsOneWidget);
    expect(find.byTooltip('动画电影'), findsNothing);
    await tester.tap(find.text('常规电影'));
    await tester.pumpAndSettle();
    expect(find.text('Inception'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
  for (final width in [320.0, 360.0, 430.0, 820.0]) {
    testWidgets('mobile calendar $width has one home action and no arrows', (
      tester,
    ) async {
      _setCatalogViewport(tester, Size(width, 840));
      await tester.pumpWidget(_catalogFixture(const AnimeApp()));
      await tester.pumpAndSettle();
      final entry = find.byTooltip('新番时间表');
      expect(entry.hitTestable(), findsOneWidget);
      final tabs = find.ancestor(
        of: find.text('最近更新'),
        matching: find.byType(ListView),
      );
      await tester.drag(tabs.first, const Offset(-400, 0));
      await tester.pumpAndSettle();
      expect(find.text('片库').hitTestable(), findsOneWidget);
      expect(find.text('新番时间表'), findsNothing);
      expect(find.byIcon(Icons.calendar_today_rounded), findsNothing);
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(find.byType(SchedulePage), findsOneWidget);
      expect(find.byTooltip('前面的日期'), findsNothing);
      expect(find.byTooltip('后面的日期'), findsNothing);
      final strip = find.byWidgetPredicate(
        (w) => w is ListView && w.scrollDirection == Axis.horizontal,
      );
      Finder day(int index) => find.byKey(ValueKey('schedule-day-$index'));
      if (width >= 360) {
        for (var index = 0; index < 7; index++) {
          expect(day(index).hitTestable(), findsOneWidget);
          expect(
            tester.getRect(day(index)).left,
            greaterThanOrEqualTo(tester.getRect(strip).left - 0.5),
          );
          expect(
            tester.getRect(day(index)).right,
            lessThanOrEqualTo(tester.getRect(strip).right + 0.5),
          );
        }
      } else {
        await tester.drag(strip, const Offset(-380, 0));
        await tester.pumpAndSettle();
      }
      await tester.tap(day(6));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('schedule-result-6')), findsOneWidget);
      await tester.drag(find.byType(TabBarView), Offset(width * .8, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('schedule-result-5')), findsOneWidget);
      expect(day(5).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('calendar reveals the selected day at enlarged text scale', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(430, 860));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!,
          ),
          home: const SchedulePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tabs = tester.widget<TabBarView>(find.byType(TabBarView)).controller!;
    tabs.index = 6;
    await tester.pumpAndSettle();
    final strip = find.byWidgetPredicate(
      (w) => w is ListView && w.scrollDirection == Axis.horizontal,
    );
    final day = find.byKey(const ValueKey('schedule-day-6'));
    expect(
      tester.getRect(day).right,
      lessThanOrEqualTo(tester.getRect(strip).right + 0.5),
    );
    expect(day.hitTestable(), findsOneWidget);
  });

  testWidgets('windowed calendar can scroll with a mouse drag', (tester) async {
    _setCatalogViewport(tester, const Size(480, 800));
    await tester.pumpWidget(
      _catalogFixture(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.linux),
          home: const SchedulePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final strip = find.byWidgetPredicate(
      (widget) =>
          widget is ListView && widget.scrollDirection == Axis.horizontal,
    );
    final scrollable = find.descendant(
      of: strip,
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable).position;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('schedule-day-0')).hitTestable(),
      -220,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    final before = position.pixels;
    expect(before, 0);
    await tester.drag(
      strip,
      const Offset(-420, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(before));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'calendar wheel and arrows expose hidden weekend on narrow windows',
    (tester) async {
      _setCatalogViewport(tester, const Size(480, 800));
      await tester.pumpWidget(
        _catalogFixture(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.linux),
            home: const SchedulePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final strip = find.byWidgetPredicate(
        (w) => w is ListView && w.scrollDirection == Axis.horizontal,
      );
      final scrollable = find.descendant(
        of: strip,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scrollable).position;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('schedule-day-0')).hitTestable(),
        -220,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(position.pixels, 0);
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(strip),
          scrollDelta: const Offset(0, 320),
        ),
      );
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      await tester.tap(find.byTooltip('后面的日期'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('后面的日期'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('schedule-day-6')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('schedule-day-6')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('schedule-result-6')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'catalogue filters automatically load more without losing criteria',
    (tester) async {
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (query, cursor) async =>
          CatalogPageResult(
            subjects: _queryPageSubjects(cursor == null ? 5000 : 6000),
            nextCursor: cursor == null ? 'page-2' : null,
          );
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester);
      expect(find.text('更多筛选'), findsNothing);
      await tester.tap(find.widgetWithText(FilterChip, '2026年'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests.last.$1.year, 2026);
      await tester.tap(find.widgetWithText(FilterChip, '日语'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests.last.$1.language, '日语');
      expect(find.text('加载更多'), findsNothing);
      _catalogScrollPosition(
        tester,
      ).jumpTo(_catalogScrollPosition(tester).maxScrollExtent);
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests.last.$2, 'page-2');
      expect(_QueryTrackingController.requests.last.$1.year, 2026);
      expect(_QueryTrackingController.requests.last.$1.language, '日语');
      expect(find.byKey(const ValueKey('catalog-load-more')), findsNothing);
      expect(_catalogGridCount(tester), 60);
      expect(tester.takeException(), isNull);
    },
  );

  for (final kind in MetadataHubKind.values) {
    for (final width in [430.0, 1200.0]) {
      testWidgets('catalogue ${kind.name} $width loads on downward scroll', (
        tester,
      ) async {
        _QueryTrackingController.requests.clear();
        _QueryTrackingController.loader = (_, cursor) async =>
            CatalogPageResult(
              subjects: _queryPageSubjects(
                cursor == null ? 5000 : 6000,
                kind: kind,
              ),
              nextCursor: cursor == null ? 'page-2' : null,
            );
        addTearDown(() => _QueryTrackingController.loader = null);
        await _mountQueryHub(tester, kind: kind, width: width);
        if (kind == MetadataHubKind.animatedFilm) {
          expect(
            _QueryTrackingController.requests.single.$1.movieScope,
            CatalogMovieScope.animation,
          );
          _QueryTrackingController.requests.clear();
        }
        final countLabel = find.textContaining(RegExp(r'^\d+\s*部$'));
        expect(countLabel, findsNothing);
        if (width < 760) {
          await tester.tap(find.byKey(const ValueKey('catalog-sort-dropdown')));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('最新').last);
        await tester.pumpAndSettle();
        expect(_QueryTrackingController.requests, hasLength(1));
        expect(find.text('加载更多'), findsNothing);
        expect(countLabel, findsNothing);

        final position = _catalogScrollPosition(tester);
        expect(position.maxScrollExtent, greaterThan(650));
        position.jumpTo(position.maxScrollExtent - 650);
        await tester.pumpAndSettle();
        expect(_QueryTrackingController.requests, hasLength(1));
        if (width < 760) {
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, -450),
          );
        } else {
          await tester.sendEventToBinding(
            PointerScrollEvent(
              position: tester.getCenter(find.byType(CustomScrollView)),
              scrollDelta: const Offset(0, 450),
            ),
          );
        }
        await tester.pumpAndSettle();
        expect(_QueryTrackingController.requests, hasLength(2));
        expect(_QueryTrackingController.requests.last.$2, 'page-2');
        expect(
          _QueryTrackingController.requests.last.$1.sort,
          CatalogSortMode.latest,
        );
        expect(_catalogGridCount(tester), 60);
        expect(
          position.pixels,
          greaterThan(0),
          reason: 'Appending must not reset scrolling',
        );

        position.jumpTo(position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(
          _QueryTrackingController.requests,
          hasLength(2),
          reason: 'Stop at the last page',
        );
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('catalogue auto loading fills short and empty pages', (
    tester,
  ) async {
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) async => switch (cursor) {
      null => const CatalogPageResult(subjects: [], nextCursor: 'page-2'),
      'page-2' => CatalogPageResult(
        subjects: [_querySubject(5000, '首个结果')],
        nextCursor: 'page-3',
      ),
      _ => CatalogPageResult(subjects: _queryPageSubjects(6000)),
    };
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests.map((request) => request.$2), [
      null,
      'page-2',
      'page-3',
    ]);
    expect(_catalogGridCount(tester), 31);
    expect(find.text('加载更多'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'catalogue auto loading stops a repeated cursor and deduplicates',
    (tester) async {
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (_, _) async => CatalogPageResult(
        subjects: [_querySubject(5000, '同一个结果')],
        nextCursor: 'page-2',
      );
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester);
      await tester.tap(find.widgetWithText(FilterChip, '科幻'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(2));
      expect(_catalogGridCount(tester), 1);
      expect(find.text('正在加载'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('catalogue pagination stops a cycle longer than one page', (
    tester,
  ) async {
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) async {
      final call = _QueryTrackingController.requests.length;
      return CatalogPageResult(
        subjects: [_querySubject(5000 + call, '作品 $call')],
        nextCursor: call > 3
            ? null
            : cursor == 'A'
            ? 'B'
            : 'A',
      );
    };
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests.map((r) => r.$2), [
      null,
      'A',
      'B',
    ]);
    expect(_catalogGridCount(tester), 3);
  });

  testWidgets('a hidden catalogue pauses automatic pagination until visible', (
    tester,
  ) async {
    final first = Completer<CatalogPageResult>();
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) => cursor == null
        ? first.future
        : Future.value(CatalogPageResult(subjects: _queryPageSubjects(6000)));
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pump();
    final nav = Navigator.of(tester.element(find.byType(MetadataHubPage)));
    nav.push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    first.complete(const CatalogPageResult(subjects: [], nextCursor: 'p2'));
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(1));
    nav.pop();
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(2));
    expect(_catalogGridCount(tester), 30);
  });

  testWidgets(
    'a stream of distinct empty pages needs an explicit continuation',
    (tester) async {
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (_, _) async {
        final count = _QueryTrackingController.requests.length;
        return count > 3
            ? CatalogPageResult(subjects: _queryPageSubjects(6000))
            : CatalogPageResult(subjects: const [], nextCursor: 'p$count');
      };
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester);
      await tester.tap(find.widgetWithText(FilterChip, '科幻'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(3));
      final more = find.byKey(const ValueKey('catalog-continue'));
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(4));
      expect(_catalogGridCount(tester), 30);
    },
  );

  testWidgets('catalogue downranking preserves an in-flight page', (
    tester,
  ) async {
    final pending = Completer<CatalogPageResult>();
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) async {
      if (cursor != null) return pending.future;
      return CatalogPageResult(
        subjects: [_querySubject(5000, '第一部'), _querySubject(5001, '第二部')],
        nextCursor: 'page-2',
      );
    };
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
    expect(_QueryTrackingController.requests.last.$2, 'page-2');
    await tester.tap(
      find.byKey(const ValueKey('recommendation-menu-bangumi:5000')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('不感兴趣'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    pending.complete(CatalogPageResult(subjects: [_querySubject(5002, '第三部')]));
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
    expect(_QueryTrackingController.requests, hasLength(2));
    expect(find.byKey(const ValueKey('catalog-loading-more')), findsNothing);
    expect(_catalogGridCount(tester), 3);
    expect(
      tester
          .widgetList<PosterCard>(find.byType(PosterCard))
          .map((c) => c.subject.id),
      [5001, 5002, 5000],
    );
  });

  testWidgets('catalogue refresh cannot invalidate a newer filter', (
    tester,
  ) async {
    final pending = Completer<void>();
    _QueryTrackingController.refresh = pending.future;
    addTearDown(() => _QueryTrackingController.refresh = null);
    _QueryTrackingController.requests.clear();
    await _mountQueryHub(tester);
    await tester.tap(find.byTooltip('刷新列表').first);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(1));
    pending.complete();
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(1));
  });

  testWidgets(
    'catalogue refresh coalesces taps and keeps usable rows when cache reset fails',
    (tester) async {
      final pending = Completer<void>();
      _QueryTrackingController.refresh = pending.future;
      _QueryTrackingController.refreshCalls = 0;
      addTearDown(() => _QueryTrackingController.refresh = null);
      await _mountQueryHub(tester);
      final refresh = find.byTooltip('刷新列表').first;
      await tester.tap(refresh);
      await tester.tap(refresh);
      await tester.pump();
      pending.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.refreshCalls, 1);
      expect(find.byType(PosterCard), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'subject list distinguishes failed loads and retries the original category',
    (tester) async {
      var calls = 0;
      await _mountCatalogView(
        tester,
        SubjectListPage(
          title: '音乐',
          loader: (_) async {
            if (++calls == 1) throw TimeoutException('offline');
            return const [_subject];
          },
        ),
      );
      expect(find.text('音乐 暂无结果'), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(
        tester.widget<PosterCard>(find.byType(PosterCard)).subject.id,
        _subject.id,
      );
    },
  );

  testWidgets(
    'home preserves equivalent poster lists and still reflects a new order',
    (tester) async {
      final controller = await _mountCatalogView(tester, const CatalogPage());
      final finder = find.byType(PosterCard).first;
      final poster = tester.widget<PosterCard>(finder);
      controller.replaceRecommendations([..._feed.recommended]);
      await tester.pumpAndSettle();
      expect(tester.widget<PosterCard>(finder), same(poster));
      controller.replaceRecommendations(_feed.recommended.reversed.toList());
      await tester.pumpAndSettle();
      expect(
        tester.widget<PosterCard>(finder).subject.id,
        _feed.recommended.last.id,
      );
      expect(
        tester.widget<PosterCard>(find.byType(PosterCard).at(1)),
        same(poster),
      );
      final menu = find.byKey(const ValueKey('recommendation-menu-bangumi:1'));
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不感兴趣'));
      await tester.pumpAndSettle();
      expect(_FakeAnimeController.lastNotInterested?.id, _subject.id);
      expect(menu, findsNothing);
      expect(
        tester.widget<PosterCard>(finder).subject.id,
        _feed.recommended.last.id,
      );
    },
  );

  testWidgets('duplicate recommendation objects get independent slots', (
    tester,
  ) async {
    final controller = await _mountCatalogView(tester, const CatalogPage());
    controller.replaceRecommendations(const [_subject, _subject]);
    await tester.pumpAndSettle();
    final posters = tester
        .widgetList<PosterCard>(find.byType(PosterCard))
        .take(2)
        .toList();
    expect(posters.map((p) => p.subject.id), [_subject.id, _subject.id]);
    expect(posters.first, isNot(same(posters.last)));
    controller.replaceRecommendations(_feed.recommended);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final page in <Widget>[
    const CatalogPage(),
    const MetadataHubPage(kind: MetadataHubKind.anime),
  ]) {
    testWidgets(
      'unrelated settings preserve visible cards in ${page.runtimeType}',
      (tester) async {
        final controller = await _mountCatalogView(tester, page);
        final posterFinder = find.byType(PosterCard).first;
        final poster = tester.widget<PosterCard>(posterFinder);
        final original = _FakeAnimeController.lastSettings;
        addTearDown(() => _FakeAnimeController.lastSettings = original);
        await controller.updateSettings(original.copyWith(speed: 1.25));
        await tester.pumpAndSettle();
        expect(tester.widget<PosterCard>(posterFinder), same(poster));
      },
    );
  }

  testWidgets('playback progress updates only the visible history widgets', (
    tester,
  ) async {
    final controller = await _mountCatalogView(tester, const CatalogPage());
    final poster = tester.widget<PosterCard>(find.byType(PosterCard).first);
    controller.updateHistory([
      _historyEntries.first.copyWith(positionSeconds: 360),
      ..._historyEntries.skip(1),
    ]);
    await tester.pumpAndSettle();
    final progress = find.byWidgetPredicate(
      (w) => w is LinearProgressIndicator && w.value == .25,
    );
    expect(progress, findsNWidgets(2));
    expect(
      tester.widget<PosterCard>(find.byType(PosterCard).first),
      same(poster),
    );
    controller.updateHistory(const []);
    await tester.pumpAndSettle();
    expect(progress, findsNothing);
    expect(find.text('继续观看'), findsNothing);
  });

  testWidgets(
    'a language preference change invalidates preserved poster metadata',
    (tester) async {
      final initial = _FakeAnimeController.lastServices;
      addTearDown(() => _FakeAnimeController.lastServices = initial);
      final controller = await _mountCatalogView(tester, const CatalogPage());
      const summary = 'A new season of music.';
      controller.replaceRecommendations([_subject.copyWith(summary: summary)]);
      await tester.pumpAndSettle();
      String visibleSummary() => tester
          .widget<PosterCard>(find.byType(PosterCard).first)
          .subject
          .summary;
      expect(visibleSummary(), '暂无中文简介。');
      await controller.updateServices(
        const ExternalServiceSettings(preferBangumiChinese: false),
      );
      await tester.pumpAndSettle();
      expect(visibleSummary(), summary);
    },
  );

  testWidgets('home carousel preserves visible recommendation cards', (
    tester,
  ) async {
    await _mountCatalogView(tester, const CatalogPage());
    final posterFinder = find.byType(PosterCard).first;
    final poster = tester.widget<PosterCard>(posterFinder);
    final controller = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    controller.jumpToPage(1);
    await tester.pumpAndSettle();
    expect(controller.page, 1);
    expect(tester.widget<PosterCard>(posterFinder), same(poster));
  });
  testWidgets(
    'catalogue auto loading keeps one request and ignores stale pages',
    (tester) async {
      final pending = Completer<CatalogPageResult>();
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (query, cursor) async {
        if (query.genre == '奇幻') {
          return CatalogPageResult(subjects: _queryPageSubjects(7000));
        }
        if (cursor != null) return pending.future;
        return CatalogPageResult(
          subjects: _queryPageSubjects(5000),
          nextCursor: 'page-2',
        );
      };
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester);
      await tester.tap(find.widgetWithText(FilterChip, '科幻'));
      await tester.pumpAndSettle();
      final position = _catalogScrollPosition(tester);
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('catalog-loading-more')),
        findsOneWidget,
      );
      expect(_QueryTrackingController.requests, hasLength(2));
      position.jumpTo(position.maxScrollExtent - 20);
      await tester.pump();
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
      expect(_QueryTrackingController.requests, hasLength(2));

      position.jumpTo(0);
      await tester.pump();
      await tester.tap(find.widgetWithText(FilterChip, '奇幻'));
      await tester.pumpAndSettle();
      pending.complete(
        CatalogPageResult(
          subjects: _queryPageSubjects(6000),
          nextCursor: 'stale',
        ),
      );
      await tester.pumpAndSettle();
      expect(_catalogGridCount(tester), 30);
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'catalogue auto loading retains results and retries only on demand after failure',
    (tester) async {
      var fail = true;
      _QueryTrackingController.requests.clear();
      _QueryTrackingController.loader = (_, cursor) async {
        if (cursor != null && fail) throw StateError('fixture page failure');
        return CatalogPageResult(
          subjects: _queryPageSubjects(cursor == null ? 5000 : 6000),
          nextCursor: cursor == null ? 'page-2' : null,
        );
      };
      addTearDown(() => _QueryTrackingController.loader = null);
      await _mountQueryHub(tester);
      await tester.tap(find.widgetWithText(FilterChip, '科幻'));
      await tester.pumpAndSettle();
      final position = _catalogScrollPosition(tester);
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(_catalogGridCount(tester), 30);
      expect(find.text('加载失败，点击重试'), findsOneWidget);
      position.jumpTo(position.maxScrollExtent - 20);
      await tester.pumpAndSettle();
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(2));
      fail = false;
      await tester.tap(find.text('加载失败，点击重试'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests, hasLength(3));
      expect(_catalogGridCount(tester), 60);
      expect(find.text('加载失败，点击重试'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('catalogue auto loading fills a resized viewport', (
    tester,
  ) async {
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) async => CatalogPageResult(
      subjects: _queryPageSubjects(cursor == null ? 5000 : 6000),
      nextCursor: cursor == null ? 'page-2' : null,
    );
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(1));
    tester.view.physicalSize = const Size(2000, 1800);
    await tester.pumpAndSettle();
    expect(_QueryTrackingController.requests, hasLength(2));
    expect(_catalogGridCount(tester), 60);
    expect(tester.takeException(), isNull);
  });

  testWidgets('catalogue auto loading safely finishes after leaving the page', (
    tester,
  ) async {
    final pending = Completer<CatalogPageResult>();
    _QueryTrackingController.requests.clear();
    _QueryTrackingController.loader = (_, cursor) async => cursor != null
        ? pending.future
        : CatalogPageResult(
            subjects: _queryPageSubjects(5000),
            nextCursor: 'page-2',
          );
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    final position = _catalogScrollPosition(tester);
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    expect(_QueryTrackingController.requests, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete(CatalogPageResult(subjects: _queryPageSubjects(6000)));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('old filter response cannot overwrite a newer selection', (
    tester,
  ) async {
    final old = Completer<CatalogPageResult>();
    final recent = Completer<CatalogPageResult>();
    _QueryTrackingController.loader = (query, _) =>
        query.genre == '科幻' ? old.future : recent.future;
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pump();
    expect(
      find.widgetWithText(FilterChip, '奇幻'),
      findsOneWidget,
      reason: 'filters must stay usable while a query is waiting',
    );
    await tester.tap(find.widgetWithText(FilterChip, '奇幻'));
    await tester.pump();
    recent.complete(
      CatalogPageResult(subjects: [_querySubject(5002, '新条件结果')]),
    );
    await tester.pumpAndSettle();
    old.complete(
      CatalogPageResult(
        subjects: [_querySubject(5001, '过期结果')],
        nextCursor: 'stale',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is PosterCard && w.subject.id == 5002),
      findsOneWidget,
    );
    expect(find.text('过期结果'), findsNothing);
    expect(find.byKey(const ValueKey('catalog-load-more')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('query failure shows retry rather than an empty catalogue', (
    tester,
  ) async {
    _QueryTrackingController.loader = (_, _) async =>
        throw StateError('fixture failed');
    addTearDown(() => _QueryTrackingController.loader = null);
    await _mountQueryHub(tester);
    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();
    expect(find.text('片库暂时加载失败'), findsOneWidget);
    expect(find.text('番剧 暂无结果'), findsNothing);
    _QueryTrackingController.loader = (_, _) async =>
        CatalogPageResult(subjects: [_querySubject(5001, '重试恢复')]);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is PosterCard && w.subject.id == 5001),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final width in [320.0, 430.0, 1100.0]) {
    testWidgets('calendar $width supports larger text without overflow', (
      tester,
    ) async {
      _setCatalogViewport(tester, Size(width, 800));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_FakeAnimeController.new),
          ],
          child: MaterialApp(
            theme: AnimeTheme.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: const SchedulePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('前面的日期'), findsNothing);
      expect(find.byTooltip('后面的日期'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'capture actual calendar and filter regression layouts',
    (tester) async {
      for (final family in ['NotoSansSC', 'Microsoft YaHei UI']) {
        final font = FontLoader(family)
          ..addFont(rootBundle.load('assets/fonts/NotoSansSC-400.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoSansSC-600.ttf'));
        await font.load();
      }
      final icons = FontLoader('MaterialIcons')
        ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
      await icons.load();
      const captureKey = ValueKey('catalog-regression-capture');
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> capture(String name) async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(captureKey),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          const output = String.fromEnvironment(
            'ZELUNA_CATALOG_CAPTURE',
            defaultValue: 'output/catalog-regression-20261006',
          );
          final file = File('$output/$name.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      for (final width in [1100.0, 430.0]) {
        tester.view.physicalSize = Size(width, 800);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              animeControllerProvider.overrideWith(_FakeAnimeController.new),
            ],
            child: RepaintBoundary(
              key: captureKey,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: AnimeTheme.dark(),
                home: const SchedulePage(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await capture('calendar-${width.toInt()}');
        expect(find.byTooltip('前面的日期'), findsNothing);
        expect(find.byTooltip('后面的日期'), findsNothing);
        for (var day = 0; day < 7; day++) {
          expect(
            find.byKey(ValueKey('schedule-day-$day')).hitTestable(),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }
      tester.view.physicalSize = const Size(1100, 900);
      _QueryTrackingController.loader = (_, _) async => CatalogPageResult(
        subjects: List.generate(
          8,
          (i) => _querySubject(6000 + i, '测试番剧 ${i + 1}'),
        ),
        nextCursor: 'next',
      );
      addTearDown(() => _QueryTrackingController.loader = null);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_QueryTrackingController.new),
          ],
          child: RepaintBoundary(
            key: captureKey,
            child: MaterialApp(
              theme: AnimeTheme.dark(),
              home: const MetadataHubPage(kind: MetadataHubKind.anime),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('更多筛选'), findsNothing);
      await tester.tap(find.widgetWithText(FilterChip, '2026年'));
      await tester.pumpAndSettle();
      await capture('filters-2026');
      expect(tester.takeException(), isNull);
    },
    skip: !const bool.fromEnvironment('CAPTURE_CATALOG_QA'),
  );

  testWidgets('home shows AniCh style tabs and profile entry', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('最近更新'), findsWidgets);
    expect(find.text('推荐'), findsOneWidget);
    expect(find.text('片库'), findsOneWidget);
    expect(find.text('索引'), findsNothing);
    expect(find.text('分类'), findsNothing);
    expect(find.text('标签'), findsNothing);
    expect(find.text('为你推荐'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
    expect(find.text('画廊'), findsNothing);
    expect(find.text('孤独摇滚！'), findsWidgets);
  });

  testWidgets('a dismissed recommendation stays in its original account', (
    tester,
  ) async {
    final controller = await _mountCatalogView(tester, const CatalogPage());
    final menu = find.byKey(
      const ValueKey('recommendation-menu-wikidata:2875'),
    );
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('不感兴趣'));
    await tester.pumpAndSettle();
    expect(menu, findsNothing);
    controller.switchFixtureAccount();
    await tester.pumpAndSettle();
    expect(menu, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home recommendation can be dismissed as not interested', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.lastNotInterested = null;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    const menuKey = ValueKey('recommendation-menu-wikidata:2875');
    final menu = find.byKey(menuKey);
    expect(menu, findsOneWidget);
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu.hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('不感兴趣'));
    await tester.pumpAndSettle();

    expect(_FakeAnimeController.lastNotInterested?.id, _movieSubject.id);
    expect(find.byKey(menuKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pure chart mode hides inactive not-interested actions', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _PersonalizationDisabledAnimeController.new,
          ),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('recommendation-menu-wikidata:2875')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('rotate-home-recommendations')),
      findsOneWidget,
    );
  });

  testWidgets('home rotates recommendations from the local candidate pool', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.rotateCalls = 0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    final rotate = find.byKey(const ValueKey('rotate-home-recommendations'));
    expect(rotate, findsOneWidget);
    await tester.ensureVisible(rotate);
    await tester.tap(rotate);
    await tester.pump();

    expect(_FakeAnimeController.rotateCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disabled Chinese preference shows the anime original title', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.lastServices = const ExternalServiceSettings(
      preferBangumiChinese: false,
    );
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      _FakeAnimeController.lastServices = const ExternalServiceSettings();
    });

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    expect(find.text('ぼっち・ざ・ろっく！'), findsOneWidget);
  });

  testWidgets('home search stays editable and submits in Android landscape', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(2048, 1152);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    final searchField = find.byType(TextField);
    final editable = find.descendant(
      of: searchField,
      matching: find.byType(EditableText),
    );
    expect(searchField, findsOneWidget);
    expect(editable, findsOneWidget);
    expect(tester.getSize(editable).width, greaterThan(240));

    await tester.tap(searchField);
    await tester.pump();
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
    expect(find.byKey(const ValueKey('appSearchSubmit')), findsOneWidget);

    await tester.enterText(searchField, 'Inception');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    expect(find.byType(SearchPage), findsOneWidget);
  });

  testWidgets('home hero carousel can slide and open detail', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    expect(find.text('孤独摇滚！'), findsWidgets);
    expect(find.text('Inception'), findsWidgets);

    await tester.drag(find.byType(PageView).first, const Offset(-620, 0));
    await tester.pumpAndSettle();

    expect(find.text('Inception'), findsWidgets);

    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();

    expect(find.text('立即播放'), findsOneWidget);
    expect(find.text('Inception'), findsWidgets);
  });

  testWidgets(
    'empty personalized picks do not show the catalog fallback hero',
    (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_ExhaustedPicksController.new),
          ],
          child: const AnimeApp(),
        ),
      );
      await tester.pump();
      expect(find.text('暂时没有新的推荐，试试下拉刷新'), findsOneWidget);
      expect(find.text('查看详情'), findsNothing);
      expect(find.text('新番更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('home hero starts with the feed-selected subject', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _FeedSelectedHeroAnimeController.new,
          ),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();

    final detail = tester.widget<DetailPage>(find.byType(DetailPage));
    expect(detail.subject.id, _subject.id);
    expect(tester.takeException(), isNull);
  });

  testWidgets('schedule selects today and weekday taps stay in sync', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    expect(find.byTooltip('新番时间表'), findsNothing);
    expect(find.text('新番时间表'), findsOneWidget);
    await tester.tap(find.text('新番时间表'));
    await tester.pumpAndSettle();

    expect(find.text('新番时间表'), findsWidgets);

    final todayIndex = DateTime.now().weekday % 7;
    final targetIndex = todayIndex == 1 ? 2 : 1;
    final swipeIndex = targetIndex + 1;
    expect(find.byKey(ValueKey('schedule-result-$todayIndex')), findsOneWidget);
    expect(
      find.byKey(ValueKey('schedule-day-$todayIndex')).hitTestable(),
      findsOneWidget,
    );

    final strip = find.byWidgetPredicate(
      (widget) =>
          widget is ListView && widget.scrollDirection == Axis.horizontal,
    );
    final targetDay = find.byKey(ValueKey('schedule-day-$targetIndex'));
    // The strip starts at today, so earlier days may not be built yet.
    await tester.scrollUntilVisible(
      targetDay.hitTestable(),
      targetIndex < todayIndex ? -220 : 220,
      scrollable: find.descendant(of: strip, matching: find.byType(Scrollable)),
    );
    await tester.tap(targetDay);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.byKey(ValueKey('schedule-result-$targetIndex')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Semantics>(find.byKey(ValueKey('schedule-day-$targetIndex')))
          .properties
          .selected,
      isTrue,
    );

    await tester.drag(find.byType(TabBarView), const Offset(-720, 0));
    await tester.pumpAndSettle();

    expect(find.byKey(ValueKey('schedule-result-$swipeIndex')), findsOneWidget);
    expect(
      tester
          .widget<Semantics>(find.byKey(ValueKey('schedule-day-$swipeIndex')))
          .properties
          .selected,
      isTrue,
    );

    await tester.drag(strip, const Offset(-720, 0));
    await tester.pumpAndSettle();
    expect(find.text('周六'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('schedule-day-6')).hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('schedule subjects still open their detail page', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('新番时间表'));
    await tester.pumpAndSettle();
    final strip = find.byWidgetPredicate(
      (widget) =>
          widget is ListView && widget.scrollDirection == Axis.horizontal,
    );
    final sunday = find.byKey(const ValueKey('schedule-day-0'));
    await tester.scrollUntilVisible(
      sunday.hitTestable(),
      -220,
      scrollable: find.descendant(of: strip, matching: find.byType(Scrollable)),
    );
    await tester.tap(sunday);
    await tester.pumpAndSettle();

    final sundayResult = find.byKey(const ValueKey('schedule-result-0'));
    await tester.tap(
      find.descendant(of: sundayResult, matching: find.byType(PosterCard)),
    );
    await tester.pumpAndSettle();

    expect(find.byType(DetailPage), findsOneWidget);
  });

  testWidgets(
    'library combines a genre, quick tag and searchable tag beyond the home feed',
    (tester) async {
      _QueryTrackingController.requests.clear();
      await _mountCatalogView(
        tester,
        const CatalogPage(),
        create: _QueryTrackingController.new,
      );
      await tester.tap(find.text('片库'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '音乐'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '校园'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('更多标签'));
      await tester.pumpAndSettle();
      expect(find.text('原作'), findsOneWidget);
      expect(find.text('动画制作'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('catalog-tag-search')),
        '室内乐社',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('catalog-choice-室内乐社')));
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      final q = _QueryTrackingController.requests.last.$1;
      expect(q.genre, '音乐');
      expect(q.tags, ['校园', '室内乐社']);
      expect(find.byType(SubjectListPage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile tag picker drops gated tags on close, including typed and pending filters',
    (tester) async {
      _QueryTrackingController.requests.clear();
      final c = await _mountCatalogView(
        tester,
        const MetadataHubPage(kind: MetadataHubKind.anime),
        width: 360,
        create: _QueryTrackingController.new,
      );
      Future<void> search() async {
        await tester.tap(find.text('更多标签'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('catalog-tag-search')),
          '里番',
        );
        await tester.pumpAndSettle();
      }

      final option = find.byKey(const ValueKey('catalog-choice-里番'));
      await search();
      expect(option, findsNothing);
      expect(find.text('其他标签'), findsNothing);
      await tester.tap(find.byTooltip('关闭标签选择'));
      await tester.pumpAndSettle();
      c.contentMode(true);
      await tester.pumpAndSettle();
      await search();
      expect(option, findsOneWidget);
      await tester.tap(option);
      await tester.tap(find.text('应用'));
      await tester.pumpAndSettle();
      expect(_QueryTrackingController.requests.last.$1.tags, ['里番']);
      await tester.tap(find.text('更多标签'));
      await tester.pumpAndSettle();
      c.contentMode(false);
      await tester.pumpAndSettle();
      expect(find.textContaining('里番'), findsNothing);
      expect(find.byKey(const ValueKey('catalog-tag-search')), findsNothing);
      await search();
      expect(option, findsNothing);
      expect(
        _QueryTrackingController.requests.where(
          (r) => r.$1.tags.contains('里番'),
        ),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('side navigation opens metadata pages', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('番剧').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('近期热门番剧与中文资料'), findsNothing);
    _expectInternalMetadataProvidersHidden();
    expect(find.text('孤独摇滚！'), findsWidgets);
    expect(find.text('Breaking Bad'), findsNothing);
    expect(find.text('Inception'), findsNothing);

    await tester.tap(find.text('剧集').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('近期热门剧集与中文资料'), findsNothing);
    expect(find.textContaining('收录 '), findsNothing);
    expect(find.textContaining('中文资料 '), findsNothing);
    expect(find.textContaining('均可尝试规则查源'), findsNothing);
    _expectInternalMetadataProvidersHidden();
    expect(find.text('Breaking Bad'), findsWidgets);

    await tester.tap(find.text('韩剧').last);
    await tester.pumpAndSettle();
    expect(find.text('The Glory'), findsWidgets);
    expect(find.text('本地化韩剧'), findsWidgets);
    expect(find.text('Breaking Bad'), findsNothing);

    await tester.tap(find.text('英剧').last);
    await tester.pumpAndSettle();
    expect(find.text('本地化英剧'), findsWidgets);
    expect(find.text('本地化韩剧'), findsNothing);

    await tester.tap(find.text('日剧').last);
    await tester.pumpAndSettle();
    expect(find.text('本地化日剧'), findsWidgets);
    expect(find.text('本地化英剧'), findsNothing);

    await tester.tap(find.text('美剧').last);
    await tester.pumpAndSettle();
    expect(find.text('本地化美剧'), findsWidgets);
    expect(find.text('更多筛选'), findsNothing);
    await tester.tap(find.text('英语').last);
    await tester.pumpAndSettle();
    expect(find.text('本地化美剧'), findsWidgets);

    await tester.tap(find.text('电影').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('热门电影与开放影片'), findsNothing);
    expect(find.textContaining('可直接播放 '), findsNothing);
    _expectInternalMetadataProvidersHidden();
    expect(find.text('Inception'), findsWidgets);
    expect(find.text('剧场版测试片'), findsNothing);
    expect(find.text('公版测试短片'), findsWidgets);
    expect(find.text('本地化电影'), findsWidgets);
    expect(find.text('更多筛选'), findsNothing);
    expect(find.text('可播放'), findsWidgets);
    expect(find.text('规则查源'), findsNothing);
    expect(find.text('常规电影'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('更多年份').first);
    await tester.pumpAndSettle();
    expect(find.text('2013年'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(find.text('本地化电影'), findsWidgets);

    await tester.tap(find.widgetWithText(FilterChip, '可播放'));
    await tester.pumpAndSettle();
    expect(find.text('公版测试短片'), findsWidgets);
    expect(find.text('Inception'), findsNothing);

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('catalog-filter-播放')),
        matching: find.widgetWithText(FilterChip, '全部'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('科幻').last);
    await tester.pumpAndSettle();
    expect(find.text('Inception'), findsWidgets);
    expect(find.text('The Godfather'), findsNothing);
  });

  testWidgets(
    'playable filter loads backend catalogue entries instead of only direct sources',
    (tester) async {
      _setCatalogViewport(tester, const Size(1200, 800));

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(
              _BackendPlayableCatalogController.new,
            ),
          ],
          child: const MaterialApp(
            home: MetadataHubPage(kind: MetadataHubKind.movie),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('更多筛选'), findsNothing);
      await tester.tap(find.widgetWithText(FilterChip, '可播放'));
      await tester.pumpAndSettle();

      expect(find.text('后端测试电影'), findsWidgets);
      expect(find.text('Inception'), findsNothing);
      expect(find.text('可播放'), findsWidgets);
    },
  );

  testWidgets('metadata refresh waits for the controller to be ready', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    _DelayedMetadataController.reset();
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_DelayedMetadataController.new),
        ],
        child: const MaterialApp(
          home: MetadataHubPage(kind: MetadataHubKind.anime),
        ),
      ),
    );
    await tester.pump();

    expect(_DelayedMetadataController.earlyDiscoveryCalls, 0);

    _DelayedMetadataController.completeBuild();
    await tester.pumpAndSettle();

    expect(_DelayedMetadataController.earlyDiscoveryCalls, 0);
    expect(_DelayedMetadataController.refreshDiscoveryCalls, 1);
    expect(find.text('2026 测试番剧'), findsWidgets);
  });

  testWidgets('detail hides internal provider metadata', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(
      _catalogFixture(
        const MaterialApp(home: DetailPage(subject: _playableMovieSubject)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('开放许可媒体，可直接播放'), findsWidgets);
    _expectInternalMetadataProvidersHidden();
  });

  testWidgets('detail does not write history before the player has a frame', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));
    _HistoryTrackingAnimeController.addHistoryCalls = 0;

    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) =>
              const DetailPage(subject: _playableMovieSubject),
        ),
        GoRoute(
          path: '/player',
          builder: (context, state) =>
              const Scaffold(body: Center(child: Text('测试播放页'))),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _HistoryTrackingAnimeController.new,
          ),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('立即播放'));
    await tester.pumpAndSettle();

    expect(find.text('测试播放页'), findsOneWidget);
    expect(_HistoryTrackingAnimeController.addHistoryCalls, 0);
  });

  testWidgets('detail hands a prefetched verified line directly to player', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    PlaySessionRequest? capturedRequest;
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) => const DetailPage(subject: _subject),
        ),
        GoRoute(
          path: '/player',
          builder: (context, state) {
            capturedRequest = state.extra as PlaySessionRequest;
            return const Scaffold(body: Center(child: Text('测试播放页')));
          },
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _PrefetchedLineAnimeController.new,
          ),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('继续第 1 集'));
    await tester.pumpAndSettle();

    expect(find.text('测试播放页'), findsOneWidget);
    expect(capturedRequest?.initialLine?.id, _prefetchedLine.id);
    expect(capturedRequest?.resumePosition, const Duration(minutes: 2));
    expect(capturedRequest?.inventoryScope, isNotNull);
    final request = capturedRequest!;
    final origin = request.inventoryScope!;
    expect(request.forInventory(origin), same(request));
    expect(request.forInventory((origin.$1 + 1, origin.$2)), isNull);
    final refreshed = request.forInventory((origin.$1, Object()))!;
    expect(refreshed.initialLine, isNull);
    expect(refreshed.episode, same(request.episode));
    expect(refreshed.resumePosition, request.resumePosition);
    expect(capturedRequest?.resumePosition, const Duration(minutes: 2));
  });

  testWidgets('profile history preview expands in place', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('观看记录').first);
    await tester.pumpAndSettle();

    expect(find.text('历史记录'), findsOneWidget);
    expect(find.text('全部历史 ›'), findsOneWidget);

    await tester.tap(find.text('全部历史 ›'));
    await tester.pumpAndSettle();

    expect(find.text('收起历史'), findsOneWidget);
    expect(find.text('第7集'), findsOneWidget);
  });

  testWidgets('side history opens standalone playable history page', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (context, state) => const HistoryPage()),
        GoRoute(
          path: '/player',
          builder: (context, state) =>
              const Scaffold(body: Center(child: Text('测试播放页'))),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pump();

    expect(find.text('历史记录'), findsWidgets);
    expect(find.text('全部历史'), findsOneWidget);
    expect(find.text('个人中心'), findsNothing);
    expect(find.textContaining('第1集'), findsWidgets);

    await tester.tap(find.textContaining('第1集').last);
    await tester.pumpAndSettle();

    expect(find.text('测试播放页'), findsOneWidget);
  });

  testWidgets(
    'history does not open player after the account context changes',
    (tester) async {
      _setCatalogViewport(tester, const Size(1200, 800));

      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (context, state) => const HistoryPage()),
          GoRoute(
            path: '/player',
            builder: (context, state) =>
                const Scaffold(body: Center(child: Text('不应打开的播放页'))),
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(
              _StaleAfterDetailAnimeController.new,
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('第1集').last);
      await tester.pumpAndSettle();

      expect(find.text('不应打开的播放页'), findsNothing);
      expect(find.byType(HistoryPage), findsOneWidget);
    },
  );

  testWidgets('top back on root navigation falls back instead of blanking', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    expect(find.text('个人中心'), findsOneWidget);

    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('为你推荐'), findsOneWidget);
    expect(find.text('个人中心'), findsNothing);
  });

  testWidgets('settings navigation opens consolidated playback entries', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 800));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();

    expect(find.text('设置'), findsWidgets);
    expect(find.text('主页设置'), findsOneWidget);
    expect(find.text('下载管理'), findsNothing);
    expect(find.text('播放规则'), findsNothing);
    expect(find.text('自定义仓库'), findsNothing);
    expect(find.text('外部源目录'), findsNothing);
    expect(find.text('弹幕显示'), findsOneWidget);
    expect(find.text('弹幕来源'), findsOneWidget);
    expect(find.text('播放设置'), findsOneWidget);
    expect(find.text('在线服务'), findsOneWidget);

    await tester.ensureVisible(find.text('播放设置'));
    await tester.tap(find.text('播放设置'));
    await tester.pumpAndSettle();
    expect(find.text('播放速度'), findsOneWidget);
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets(
      'a slow old search cannot replace a selected movie scope on $width',
      (tester) async {
        _setCatalogViewport(tester, Size(width, 880));
        final account = _RaceSearch();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => account)],
            child: const MaterialApp(home: SearchPage(keyword: '测试')),
          ),
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(FilterChip, '电影'));
        await tester.pumpAndSettle();
        expect(account.queries, [null, SubjectContentType.movie]);
        expect(account.resourceCalls, 1);
        expect(find.text('Inception'), findsWidgets);
        account.catalog.complete([_subject, _liveSubject]);
        account.resources.completeError(TimeoutException('old request'));
        await tester.pumpAndSettle();
        expect(find.text('Inception'), findsWidgets);
        expect(find.text('孤独摇滚！'), findsNothing);
        expect(find.text('直播频道'), findsNothing);
        expect(find.text('重试'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'home previews give way to authoritative results and obey their category',
    (tester) async {
      final account = _RaceSearch();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => account)],
          child: const MaterialApp(home: SearchPage(keyword: '孤独')),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('孤独摇滚！'), findsWidgets);
      expect(find.text('首页匹配，正在查找更多结果…'), findsOneWidget);
      expect(find.text('Inception'), findsNothing);
      expect(account.queries, [null]);
      account.catalog.complete([_movieSubject]);
      account.resources.complete(const SourceAdapterBatch());
      await tester.pumpAndSettle();
      expect(find.text('孤独摇滚！'), findsNothing);
      expect(find.text('首页匹配，正在查找更多结果…'), findsNothing);
      expect(find.text('Inception'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'partial BT results survive a second external outage during retry',
    (tester) async {
      final account = _PartialResourceSearch();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => account)],
          child: const MaterialApp(home: SearchPage(keyword: '测试')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('测试字幕组资源'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(account.resourceCalls, 2);
      expect(account.catalogCalls, 1);
      expect(find.text('测试字幕组资源'), findsOneWidget);
      account.next.completeError(TimeoutException('external'));
      await tester.pumpAndSettle();
      expect(find.text('测试字幕组资源'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed catalog retries without hiding valid external resources',
    (tester) async {
      final account = _RetrySearch();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => account)],
          child: const MaterialApp(home: SearchPage(keyword: '测试')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('测试字幕组资源'), findsOneWidget);
      expect(find.text('影视搜索暂时失败，已展示其他资源。'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(find.text('测试字幕组资源'), findsOneWidget);
      expect(account.resourceCalls, 1);
      expect(account.catalogCalls, 2);
      account.next.complete([_subject]);
      await tester.pumpAndSettle();
      expect(find.text('影视与资料'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a scoped outage offers a retry and distinguishes a valid empty reply',
    (tester) async {
      final account = _RetrySearch();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => account)],
          child: const MaterialApp(
            home: SearchPage(keyword: '测试', scope: SubjectContentType.anime),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('没有找到相关内容'), findsNothing);
      await tester.tap(find.text('重新搜索'));
      await tester.pump();
      account.next.complete([]);
      await tester.pumpAndSettle();
      expect(find.text('没有找到相关内容'), findsOneWidget);
      expect(account.catalogCalls, 2);
      expect(account.resourceCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final scope in [null, SubjectContentType.anime]) {
    testWidgets(
      'catalog first paint does not wait on external resources $scope',
      (tester) async {
        final account = _SlowResourceSearch();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => account)],
            child: MaterialApp(
              home: SearchPage(keyword: '测试', scope: scope),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(account.resourceCalls, scope == null ? 1 : 0);
        expect(find.text('影视与资料'), findsOneWidget);
        if (scope == null) {
          account.resources.completeError(TimeoutException('offline'));
          await tester.pump();
          await tester.pump();
          expect(find.text('影视与资料'), findsOneWidget);
          expect(find.text('部分外部资源暂时打不开，已展示其余结果。'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );
  }

  testWidgets('search separates M3U live channels and external BT resources', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(1200, 900));

    await tester.pumpWidget(
      _catalogFixture(const MaterialApp(home: SearchPage(keyword: '测试'))),
    );
    await tester.pumpAndSettle();

    expect(find.text('影视与资料'), findsOneWidget);
    expect(find.text('直播频道'), findsOneWidget);
    expect(find.text('测试直播频道'), findsWidgets);

    await tester.drag(
      find.byType(CustomScrollView).last,
      const Offset(0, -400),
    );
    await tester.pumpAndSettle();
    expect(find.text('BT / 磁力资源'), findsOneWidget);
    expect(find.text('测试字幕组资源'), findsOneWidget);

    final openButton = find.widgetWithText(FilledButton, '外部客户端打开');
    await tester.ensureVisible(openButton);
    await tester.tap(openButton);
    await tester.pumpAndSettle();
    expect(find.text('交给外部 BT 客户端？'), findsOneWidget);
    expect(find.textContaining('暴露你的公网 IP'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'live source routes keep approvals and repository categories separate',
    (tester) async {
      _setCatalogViewport(tester, const Size(1200, 1150));
      final original = _FakeAnimeController.lastRulePlugins;
      addTearDown(() => _FakeAnimeController.lastRulePlugins = original);
      RulePlugin plugin(
        String id,
        RuleContentType type, {
        bool manual = false,
      }) => RulePlugin(
        id: 'custom:$id',
        name: '测试来源 $id',
        version: '1.0',
        source: RuleSourceKind.custom,
        contentType: type,
        engine: 'native',
        updatedAt: _testRuleDate,
        qualityScore: 60,
        tags: const ['用户导入'],
        baseUrl: 'https://$id.example/',
        searchUrl: 'https://$id.example/search?wd=@keyword',
        searchable: true,
        quickSearch: true,
        filterable: false,
        requiresCaptcha: manual,
        kazumi: const KazumiParserConfig(
          searchList: '//article',
          searchName: '//h2',
          searchResult: '//a',
          chapterRoads: '//ul',
          chapterResult: '//li/a',
        ),
      );
      final rules = [
        plugin('anime', RuleContentType.anime),
        plugin('manual', RuleContentType.anime, manual: true),
        plugin('series', RuleContentType.series),
        plugin('movie', RuleContentType.movie),
      ];
      _FakeAnimeController.lastRulePlugins = RulePluginState(
        installedIds: {for (final rule in rules) rule.id},
        customRules: rules,
      );
      await tester.pumpWidget(_catalogFixture(const AnimeApp()));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AnimeApp)),
      );
      Future<void> tap(Finder widget) async {
        await tester.ensureVisible(widget.first);
        await tester.pumpAndSettle();
        await tester.tap(widget.hitTestable().first);
        await tester.pumpAndSettle();
      }

      await tap(find.text('设置').last);
      await tap(find.text('扩展来源'));
      expect(container.read(routerProvider).state.uri.path, '/profile/rules');
      expect(find.text('扩展播放来源'), findsOneWidget);
      expect(find.text('自动来源'), findsOneWidget);
      expect(find.text('测试 TVBox'), findsOneWidget);
      expect(find.text('可以提供 2 条播放线路'), findsOneWidget);
      for (final type in RuleContentType.values) {
        expect(
          find.byKey(ValueKey('ruleGroupRefresh:${type.name}')),
          findsOneWidget,
        );
        expect(
          find.byKey(ValueKey('ruleGroupToggle:${type.name}')),
          findsOneWidget,
        );
      }
      await tap(find.byTooltip('展开番剧规则'));
      expect(find.byTooltip('收起番剧规则'), findsOneWidget);
      Finder toggle(String id) => find.byKey(ValueKey('ruleToggle:custom:$id'));
      for (final (id, label) in [('anime', '待授权'), ('manual', '需手动验证')]) {
        final card = find.byKey(ValueKey('installedRule:custom:$id'));
        expect(
          find.descendant(of: card, matching: find.text(label)),
          findsOneWidget,
        );
        expect(
          tester.widget<Switch>(toggle(id)).onChanged != null,
          id == 'anime',
        );
      }
      await tap(toggle('anime'));
      expect(find.text('确认规则权限'), findsOneWidget);
      expect(find.text('批准并启用'), findsOneWidget);
      await tap(find.text('取消'));
      expect(tester.widget<Switch>(toggle('anime')).value, isFalse);
      final saved = container
          .read(animeControllerProvider)
          .requireValue
          .rulePlugins;
      expect(saved.enabledIds, isEmpty);
      expect(saved.approvedPermissionDigests, isEmpty);
      expect(find.text('待授权'), findsOneWidget);
      await tap(find.byTooltip('更多操作'));
      expect(find.text('更新规则'), findsNothing);
      expect(find.text('移除规则'), findsOneWidget);
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      expect(find.text('移除规则'), findsNothing);
      await tap(find.byTooltip('添加规则'));
      expect(find.text('粘贴 GitHub 仓库或规则文件地址'), findsOneWidget);
      expect(find.text('手动添加站点'), findsOneWidget);
      await tap(find.text('从来源合集导入'));
      expect(
        container.read(routerProvider).state.uri.path,
        '/profile/rules/repository',
      );
      expect(find.text('来源合集'), findsWidgets);
      expect(find.text('自定义仓库'), findsOneWidget);
      await tap(find.text('粘贴仓库地址'));
      expect(find.text('添加自定义仓库'), findsOneWidget);
      expect(find.text('扫描 / 预览'), findsOneWidget);
      expect(find.textContaining('先列出里面的文件'), findsOneWidget);
      await tap(find.text('取消'));
      for (final type in RuleContentType.values) {
        await tap(find.byKey(ValueKey('ruleRepositorySegment:${type.name}')));
        for (final rule in rules) {
          expect(
            find.byKey(ValueKey('ruleCard:${rule.id}')),
            type == rule.contentType ? findsOneWidget : findsNothing,
          );
        }
      }
      await tap(find.byTooltip('返回'));
      expect(container.read(routerProvider).state.uri.path, '/profile/rules');
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .rulePlugins
            .approvedPermissionDigests,
        isEmpty,
      );
    },
  );

  testWidgets(
    'live source routes retain the current package switch after navigation',
    (tester) async {
      _setCatalogViewport(tester, const Size(1200, 900));
      _FakeAnimeController.lastSourceToggle = null;
      await tester.pumpWidget(_catalogFixture(const AnimeApp()));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AnimeApp)),
      );
      final router = container.read(routerProvider);
      router.go('/profile/rules');
      await tester.pumpAndSettle();
      expect(find.text('测试 TVBox'), findsOneWidget);
      // A source with zero playback rules must not gain a package switch.
      expect(find.text('测试直播'), findsNothing);
      expect(
        find.byKey(const ValueKey('automaticRulePackage:source:m3u')),
        findsNothing,
      );
      final sourceSwitch = find.byKey(
        const ValueKey('automaticRulePackage:source:tvbox'),
      );
      expect(tester.widget<Switch>(sourceSwitch).value, isTrue);
      for (final enabled in [false, true]) {
        await tester.tap(sourceSwitch);
        await tester.pumpAndSettle();
        expect(_FakeAnimeController.lastSourceToggle, (
          'source:tvbox',
          enabled,
        ));
        final state = container
            .read(animeControllerProvider)
            .requireValue
            .sourceCatalog;
        expect(state.activePlaybackRuleCount, enabled ? 2 : 0);
        expect(
          state.sources.singleWhere((s) => s.id == 'source:m3u').enabled,
          isFalse,
        );
        router.go('/settings');
        await tester.pumpAndSettle();
        router.go('/profile/rules');
        await tester.pumpAndSettle();
        expect(tester.widget<Switch>(sourceSwitch).value, enabled);
      }
    },
  );

  testWidgets('playback settings rows are actionable', (tester) async {
    _setCatalogViewport(tester, const Size(1200, 900));

    await tester.pumpWidget(_catalogFixture(const AnimeApp()));
    await tester.pump();

    await tester.tap(find.text('设置').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放设置').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('播放速度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放速度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1.5x'));
    await tester.pumpAndSettle();

    expect(_FakeAnimeController.lastSettings.speed, 1.5);
  });

  testWidgets('recommended catalog cards can be downranked without hiding', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1200);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.lastNotInterested = null;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      _catalogFixture(
        const MaterialApp(home: MetadataHubPage(kind: MetadataHubKind.anime)),
      ),
    );
    await tester.pumpAndSettle();

    const menuKey = ValueKey('recommendation-menu-bangumi:1');
    expect(find.byKey(menuKey), findsOneWidget);
    await tester.ensureVisible(find.byKey(menuKey));
    await tester.tap(find.byKey(menuKey));
    await tester.pumpAndSettle();
    await tester.tap(find.text('不感兴趣'));
    await tester.pumpAndSettle();

    expect(_FakeAnimeController.lastNotInterested?.id, _subject.id);
    expect(find.byKey(menuKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'all metadata hubs use responsive sort controls without overflow',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final width in const [430.0, 1200.0]) {
        tester.view.physicalSize = Size(width, 900);
        for (final kind in MetadataHubKind.values) {
          await tester.pumpWidget(
            _catalogFixture(MaterialApp(home: MetadataHubPage(kind: kind))),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(
            find.byKey(const ValueKey('catalog-sort-dropdown')),
            width < 760 ? findsOneWidget : findsNothing,
          );
          expect(
            find.byKey(const ValueKey('catalog-sort-segmented')),
            width < 760 ? findsNothing : findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      }
    },
  );

  testWidgets('desktop catalog sorting survives local filters', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.lastCatalogSort = null;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      _catalogFixture(
        const MaterialApp(home: MetadataHubPage(kind: MetadataHubKind.movie)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final sortControl = find.byKey(const ValueKey('catalog-sort-segmented'));
    await tester.tap(
      find.descendant(of: sortControl, matching: find.text('高分')),
    );
    await tester.pumpAndSettle();
    expect(_FakeAnimeController.lastCatalogSort, CatalogSortMode.topRated);

    await tester.tap(find.widgetWithText(FilterChip, '科幻'));
    await tester.pumpAndSettle();

    final segmented = tester.widget<SegmentedButton<CatalogSortMode>>(
      sortControl,
    );
    expect(segmented.selected, {CatalogSortMode.topRated});
    expect(_FakeAnimeController.lastCatalogSort, CatalogSortMode.topRated);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile catalog sorting uses a dropdown', (tester) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    _FakeAnimeController.lastCatalogSort = null;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      _catalogFixture(
        const MaterialApp(home: MetadataHubPage(kind: MetadataHubKind.anime)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byKey(const ValueKey('catalog-sort-dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('最新').last);
    await tester.pumpAndSettle();

    expect(_FakeAnimeController.lastCatalogSort, CatalogSortMode.latest);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile metadata filters stay collapsed until requested', (
    tester,
  ) async {
    _setCatalogViewport(tester, const Size(430, 900));

    await tester.pumpWidget(
      _catalogFixture(
        const MaterialApp(home: MetadataHubPage(kind: MetadataHubKind.movie)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const ValueKey('mobileMetadataFilters')), findsOneWidget);
    expect(find.text('常规电影'), findsOneWidget);
    expect(find.text('动画电影'), findsOneWidget);
    expect(find.text('更多标签'), findsOneWidget);
    expect(find.byKey(const ValueKey('mobileFilter-年份')), findsNothing);

    await tester.tap(find.text('更多筛选'));
    await tester.pumpAndSettle();

    expect(find.byType(FilterChip), findsWidgets);
    expect(find.byKey(const ValueKey('mobileFilter-年份')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

void _setCatalogViewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _catalogFixture(
  Widget child, {
  _FakeAnimeController Function() create = _FakeAnimeController.new,
}) => ProviderScope(
  overrides: [animeControllerProvider.overrideWith(create)],
  child: child,
);

Future<void> _mountQueryHub(
  WidgetTester tester, {
  MetadataHubKind kind = MetadataHubKind.anime,
  double width = 1200,
}) async {
  await _mountCatalogView(
    tester,
    MetadataHubPage(kind: kind),
    width: width,
    create: _QueryTrackingController.new,
  );
}

Future<_FakeAnimeController> _mountCatalogView(
  WidgetTester tester,
  Widget page, {
  double width = 1200,
  _FakeAnimeController Function() create = _FakeAnimeController.new,
}) async {
  _setCatalogViewport(tester, Size(width, 1100));
  await tester.pumpWidget(
    _catalogFixture(MaterialApp(home: page), create: create),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
        tester.element(find.byWidget(page)),
        listen: false,
      ).read(animeControllerProvider.notifier)
      as _FakeAnimeController;
}

ScrollPosition _catalogScrollPosition(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position;

int? _catalogGridCount(WidgetTester tester) => tester
    .widget<SliverGrid>(find.byType(SliverGrid))
    .delegate
    .estimatedChildCount;

List<AnimeSubject> _queryPageSubjects(
  int start, {
  MetadataHubKind kind = MetadataHubKind.anime,
}) => List.generate(30, (index) {
  final template = switch (kind) {
    MetadataHubKind.anime => _subject,
    MetadataHubKind.series => _seriesSubject,
    MetadataHubKind.movie => _movieSubject,
    MetadataHubKind.animatedFilm => AnimeSubject.fromJson({
      ..._movieSubject.toJson(),
      'animation': true,
    }),
  };
  return AnimeSubject.fromJson({
    ...template.toJson(),
    'id': start + index,
    'stableKey': 'fixture:${kind.name}:${start + index}',
    'title': '分页作品 ${start + index}',
    'date': '2026-10-01',
  });
});

AnimeSubject _querySubject(int id, String title) => AnimeSubject.fromJson({
  ..._subject.toJson(),
  'id': id,
  'stableKey': 'bangumi:$id',
  'title': title,
  'date': '2026-10-01',
  'coverUrl': null,
  'bannerUrl': null,
});

class _QueryTrackingController extends _FakeAnimeController {
  static final requests = <(CatalogQuery, String?)>[];
  static Future<CatalogPageResult> Function(CatalogQuery, String?)? loader;
  static int refreshCalls = 0;
  static Future<void>? refresh;
  @override
  Future<void> invalidateMetadataCache(String kind) async {
    refreshCalls++;
    await refresh;
  }

  @override
  Future<CatalogPageResult> queryCatalog(CatalogQuery query, {String? cursor}) {
    requests.add((query, cursor));
    return loader?.call(query, cursor) ??
        super.queryCatalog(query, cursor: cursor);
  }
}

final _savedAnimatedFilm = _movieSubject.copyWith(
  source: 'bangumi',
  stableKey: 'bangumi:2875',
  animation: true,
);

class _SavedFilmController extends _QueryTrackingController {
  List<LibraryEntry> get saved => state.requireValue.history;
  @override
  Future<AnimeState> build() async => (await super.build()).copyWith(
    history: [
      LibraryEntry(
        subject: _savedAnimatedFilm,
        updatedAt: DateTime(2026),
        positionSeconds: 310,
      ),
    ],
  );
}

class _FilmSearch extends _FakeAnimeController {
  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async => [
    _movieSubject.copyWith(title: '同名 真人剧场版', animation: false),
    _movieSubject.copyWith(
      title: '同名 动画电影',
      source: 'tmdb:movie:1190',
      stableKey: 'tmdb:movie:1190',
      animation: true,
    ),
  ];
}

class _RaceSearch extends _SlowResourceSearch {
  final catalog = Completer<List<AnimeSubject>>();
  final queries = <SubjectContentType?>[];
  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async {
    queries.add(scope);
    if (scope == null) return catalog.future;
    return [_movieSubject];
  }
}

class _PartialResourceSearch extends _FakeAnimeController {
  int resourceCalls = 0;
  int catalogCalls = 0;
  final next = Completer<SourceAdapterBatch<TorrentResource>>();
  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async {
    catalogCalls++;
    return const [];
  }

  @override
  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) async {
    if (++resourceCalls > 1) return next.future;
    final success = await super.searchTorrentResources(keyword);
    return SourceAdapterBatch(
      items: success.items,
      failures: const [
        SourceAdapterFailure(
          sourceId: 'offline',
          sourceName: '离线源',
          message: '超时',
        ),
      ],
    );
  }
}

class _RetrySearch extends _FakeAnimeController {
  int resourceCalls = 0;
  int catalogCalls = 0;
  final next = Completer<List<AnimeSubject>>();
  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async {
    if (++catalogCalls == 1) throw TimeoutException('offline');
    return next.future;
  }

  @override
  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) {
    resourceCalls++;
    return super.searchTorrentResources(keyword);
  }
}

class _SlowResourceSearch extends _FakeAnimeController {
  int resourceCalls = 0;
  final resources = Completer<SourceAdapterBatch<TorrentResource>>();

  @override
  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) {
    resourceCalls++;
    return resources.future;
  }
}

class _FakeAnimeController extends AnimeController {
  void contentMode(bool enabled) {
    state = AsyncData(
      state.requireValue.copyWith(showRestrictedContent: enabled),
    );
  }

  void switchFixtureAccount() {
    final stamp = DateTime.utc(2026, 8, 2);
    final account = LocalAccount(
      id: 'other',
      email: '',
      nickname: '本地样本',
      createdAt: stamp,
      lastLoginAt: stamp,
    );
    state = AsyncData(
      state.requireValue.copyWith(
        accountSession: LocalAccountSession(current: account),
      ),
    );
  }

  void updateHistory(List<LibraryEntry> entries) {
    state = AsyncData(state.requireValue.copyWith(history: entries));
  }

  void replaceRecommendations(List<AnimeSubject> items) {
    final feed = state.requireValue.homeFeed;
    state = AsyncData(
      state.requireValue.copyWith(
        homeFeed: AnimeHomeFeed(
          hero: feed.hero,
          recent: feed.recent,
          recommended: items,
          index: feed.index,
          categories: feed.categories,
          tags: feed.tags,
        ),
      ),
    );
  }

  static PlaybackSettings lastSettings = const PlaybackSettings();
  static ExternalServiceSettings lastServices = const ExternalServiceSettings();
  static (String, bool)? lastSourceToggle;
  static CatalogSortMode? lastCatalogSort;
  static AnimeSubject? lastNotInterested;
  static int rotateCalls = 0;
  static RulePluginState lastRulePlugins = const RulePluginRepository()
      .defaultState();

  @override
  Future<AnimeState> build() async {
    return AnimeState(
      homeFeed: _feed,
      history: _historyEntries,
      settings: lastSettings,
      services: lastServices,
      rulePlugins: lastRulePlugins,
      sourceCatalog: _sourceCatalog,
    );
  }

  @override
  Future<void> updateSettings(PlaybackSettings settings) async {
    lastSettings = settings;
    state = AsyncData(
      (state.value ?? const AnimeState(homeFeed: _feed)).copyWith(
        settings: settings,
      ),
    );
  }

  @override
  Future<void> updateServices(ExternalServiceSettings settings) async {
    lastServices = settings;
    state = AsyncData(
      (state.value ?? const AnimeState(homeFeed: _feed)).copyWith(
        services: settings,
      ),
    );
  }

  @override
  Future<void> toggleVideoSource(String id, bool enabled) async {
    lastSourceToggle = (id, enabled);
    final current = state.value ?? const AnimeState(homeFeed: _feed);
    final toggled = current.sourceCatalog.toggleSource(id, enabled);
    final activePlaybackRuleCount = toggled.sources
        .where((source) => source.enabled)
        .fold<int>(
          0,
          (count, source) => count + toggled.playbackRuleCountFor(source.id),
        );
    state = AsyncData(
      current.copyWith(
        sourceCatalog: toggled.copyWith(
          activePlaybackRuleCount: activePlaybackRuleCount,
        ),
      ),
    );
  }

  @override
  Future<List<AnimeSubject>> categorySubjects(String name) async {
    return const [_subject];
  }

  @override
  Future<List<AnimeSubject>> tagSubjects(String name) async {
    return const [_subject];
  }

  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async {
    return const [_subject, _liveSubject];
  }

  @override
  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) async {
    return SourceAdapterBatch<TorrentResource>(
      items: [
        TorrentResource(
          id: 'torrent:test',
          sourceId: 'torrent:fixture',
          sourceName: '测试 BT 源',
          title: '测试字幕组资源',
          category: '动画',
          sizeLabel: '1.2 GB',
          seeders: 12,
          magnetUri: Uri.parse(
            'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
          ),
          infoHash: '0123456789abcdef0123456789abcdef01234567',
        ),
      ],
    );
  }

  @override
  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) async {
    lastCatalogSort = query.sort;
    final items = switch (query.contentType) {
      SubjectContentType.anime => await discoverSubjects(sort: query.sort),
      SubjectContentType.series => await seriesSubjects(sort: query.sort),
      SubjectContentType.movie => await movieSubjects(sort: query.sort),
    };
    return CatalogPageResult(subjects: items.where(query.matches).toList());
  }

  @override
  Future<List<AnimeSubject>> discoverSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async {
    lastCatalogSort = sort;
    return const [_subject, _seriesSubject, _movieSubject];
  }

  @override
  Future<List<AnimeSubject>> seriesSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async {
    lastCatalogSort = sort;
    return const [
      _seriesSubject,
      _koreanSeriesSubject,
      _localizedUsSeriesSubject,
      _localizedUkSeriesSubject,
      _localizedKoreanSeriesSubject,
      _localizedJapaneseSeriesSubject,
    ];
  }

  @override
  Future<List<AnimeSubject>> movieSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async {
    lastCatalogSort = sort;
    return const [
      _movieSubject,
      _playableMovieSubject,
      _movieDramaSubject,
      _localizedMovieSubject,
    ];
  }

  @override
  Future<void> markRecommendationNotInterested(AnimeSubject subject) async {
    lastNotInterested = subject;
  }

  @override
  void rotateRecommendations() {
    rotateCalls++;
  }

  @override
  Future<Map<int, List<AnimeSubject>>> weeklySchedule() async {
    return const {
      0: [_subject],
      1: [],
      2: [],
      3: [],
      4: [],
      5: [],
      6: [_subject],
    };
  }

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    final episodes = [
      for (var i = 1; i <= 12; i++)
        AnimeEpisode(
          id: subject.id * 1000 + i,
          subjectId: subject.id,
          number: i,
          title: '',
          airdate: '2022-10-${(7 + i).toString().padLeft(2, '0')}',
          duration: '24:00',
          description: '',
          thumbnailUrl: null,
        ),
    ];
    return AnimeDetailBundle(
      subject: subject,
      episodes: episodes,
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  @override
  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedAccountContextVersion,
  }) async {
    final current = state.value ?? const AnimeState(homeFeed: _feed);
    state = AsyncData(
      current.copyWith(
        history: [
          LibraryEntry(
            subject: subject,
            episode: episode,
            updatedAt: _testRuleDate,
            note: episode == null ? '打开详情' : '播放到 ${episode.displayTitle}',
          ),
          ...current.history.where((item) => item.subject.id != subject.id),
        ],
      ),
    );
    return true;
  }
}

class _PersonalizationDisabledAnimeController extends _FakeAnimeController {
  @override
  Future<AnimeState> build() async => (await super.build()).copyWith(
    homePreferences: const HomePreferences(personalizedRecommendations: false),
  );
}

class _BackendPlayableCatalogController extends _FakeAnimeController {
  @override
  Future<List<AnimeSubject>> movieSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async => const [_movieSubject];

  @override
  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) async => const CatalogPageResult(subjects: [_backendPlayableMovieSubject]);
}

class _PrefetchedLineAnimeController extends _FakeAnimeController {
  @override
  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    return _prefetchedLine;
  }
}

class _ExhaustedPicksController extends _FakeAnimeController {
  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: const AnimeHomeFeed(
      hero: _subject,
      recent: [_subject],
      recommended: [],
      index: [_subject],
      categories: [],
      tags: [],
    ),
  );
}

class _FeedSelectedHeroAnimeController extends _FakeAnimeController {
  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: _subject,
      recent: const [_subject],
      recommended: [
        AnimeSubject.fromJson({
          ..._movieSubject.toJson(),
          'bannerUrl': 'banner-art',
        }),
      ],
      index: const [_subject, _movieSubject],
      categories: const [],
      tags: const [],
    ),
  );
}

class _DelayedMetadataController extends AnimeController {
  static late Completer<AnimeState> _buildCompleter;
  static bool _ready = false;
  static int earlyDiscoveryCalls = 0;
  static int refreshDiscoveryCalls = 0;

  static void reset() {
    _buildCompleter = Completer<AnimeState>();
    _ready = false;
    earlyDiscoveryCalls = 0;
    refreshDiscoveryCalls = 0;
  }

  static void completeBuild() {
    _buildCompleter.complete(const AnimeState(homeFeed: _feed));
  }

  @override
  Future<AnimeState> build() async {
    final value = await _buildCompleter.future;
    _ready = true;
    return value;
  }

  @override
  Future<List<AnimeSubject>> discoverSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async {
    if (!_ready) {
      earlyDiscoveryCalls++;
      throw StateError('controller is not ready');
    }
    if (waitForRefresh) {
      refreshDiscoveryCalls++;
      return const [_futureAnimeSubject];
    }
    return const [_subject];
  }
}

class _HistoryTrackingAnimeController extends _FakeAnimeController {
  static int addHistoryCalls = 0;

  @override
  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) => null;

  @override
  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedAccountContextVersion,
  }) async {
    addHistoryCalls++;
    return false;
  }
}

class _StaleAfterDetailAnimeController extends _FakeAnimeController {
  int _contextVersion = 1;

  @override
  int get accountContextVersion => _contextVersion;

  @override
  bool isAccountContextCurrent(int version) => version == _contextVersion;

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    _contextVersion++;
    return super.detail(subject);
  }
}

final _testRuleDate = DateTime(2026, 5, 5);

const _prefetchedLine = PlaybackLine(
  id: 'prefetched-line',
  episodeId: 1001,
  providerId: 'zeluna:site:test',
  providerName: '在线服务 · test',
  title: '预取线路',
  quality: '1080P',
  format: 'hls',
  url: 'https://cdn.example/video.m3u8',
  serverVerified: true,
  available: true,
);

const _futureAnimeSubject = AnimeSubject(
  id: 2026,
  title: '2026 测试番剧',
  originalTitle: 'Future Anime',
  summary: '用于验证首启后台刷新。',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-07-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [AnimeCategory(name: '动画')],
  tags: [],
  totalEpisodes: 12,
);

const _subject = AnimeSubject(
  id: 1,
  title: '孤独摇滚！',
  originalTitle: 'ぼっち・ざ・ろっく！',
  summary: '怕生少女加入乐队的故事。',
  coverUrl: null,
  bannerUrl: null,
  date: '2022-10-08',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全12集',
  categories: [
    AnimeCategory(name: '动画'),
    AnimeCategory(name: '音乐'),
  ],
  tags: [AnimeTag(name: '音乐', count: 100)],
  totalEpisodes: 12,
);

const _liveSubject = AnimeSubject(
  id: 99001,
  title: '测试直播频道',
  originalTitle: '测试直播频道',
  summary: '来自测试直播源的频道。',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: '直播',
  language: '未知',
  region: '未知',
  status: '直播',
  categories: [AnimeCategory(name: '直播')],
  tags: [AnimeTag(name: 'M3U')],
  totalEpisodes: 1,
  source: 'm3u-channel:source:m3u:fixture',
);

const _movieSubject = AnimeSubject(
  id: 2875,
  title: 'Inception',
  originalTitle: 'Inception',
  summary: '一名盗梦者接受在他人潜意识中植入想法的任务。',
  coverUrl: null,
  bannerUrl: null,
  date: '2010-07-08',
  platform: 'Movie',
  language: 'English',
  region: 'United States',
  status: '电影',
  categories: [
    AnimeCategory(name: '电影'),
    AnimeCategory(name: 'Science fiction'),
    AnimeCategory(name: 'Action'),
  ],
  tags: [
    AnimeTag(name: 'Wikidata'),
    AnimeTag(name: 'IMDb'),
  ],
  totalEpisodes: 1,
  source: 'wikidata',
);

const _seriesSubject = AnimeSubject(
  id: 169,
  title: 'Breaking Bad',
  originalTitle: 'Breaking Bad',
  summary: '一位化学教师在绝境中走向犯罪世界。',
  coverUrl: null,
  bannerUrl: null,
  date: '2008-01-20',
  platform: 'Scripted',
  language: 'English',
  region: 'United States',
  status: 'Ended',
  categories: [
    AnimeCategory(name: 'Drama'),
    AnimeCategory(name: 'Crime'),
  ],
  tags: [AnimeTag(name: 'TVMaze')],
  totalEpisodes: 62,
  source: 'tvmaze',
);

const _koreanSeriesSubject = AnimeSubject(
  id: 57841,
  title: 'The Glory',
  originalTitle: '더 글로리',
  summary: '一名女性围绕校园暴力展开漫长复仇。',
  coverUrl: null,
  bannerUrl: null,
  date: '2022-12-30',
  platform: 'Scripted',
  language: 'Korean',
  region: 'South Korea',
  status: 'Ended',
  categories: [
    AnimeCategory(name: 'Drama'),
    AnimeCategory(name: 'Thriller'),
  ],
  tags: [AnimeTag(name: 'TVMaze')],
  totalEpisodes: 16,
  source: 'tvmaze',
);

const _localizedUsSeriesSubject = AnimeSubject(
  id: 57842,
  title: '本地化美剧',
  originalTitle: 'Localized US Series',
  summary: '地区与语言已经本地化。',
  coverUrl: null,
  bannerUrl: null,
  date: '2023-01-01',
  platform: '剧集',
  language: '英语',
  region: '美国',
  status: '已完结',
  categories: [AnimeCategory(name: '剧情')],
  tags: [],
  totalEpisodes: 10,
  source: 'tvmaze:tt-local-us',
);

const _localizedUkSeriesSubject = AnimeSubject(
  id: 57843,
  title: '本地化英剧',
  originalTitle: 'Localized UK Series',
  summary: '地区与语言已经本地化。',
  coverUrl: null,
  bannerUrl: null,
  date: '2023-01-01',
  platform: '剧集',
  language: '英语',
  region: '英国',
  status: '已完结',
  categories: [AnimeCategory(name: '剧情')],
  tags: [],
  totalEpisodes: 8,
  source: 'tvmaze:tt-local-uk',
);

const _localizedKoreanSeriesSubject = AnimeSubject(
  id: 57844,
  title: '本地化韩剧',
  originalTitle: 'Localized Korean Series',
  summary: '地区与语言已经本地化。',
  coverUrl: null,
  bannerUrl: null,
  date: '2023-01-01',
  platform: '剧集',
  language: '韩语',
  region: '韩国',
  status: '已完结',
  categories: [AnimeCategory(name: '剧情')],
  tags: [],
  totalEpisodes: 16,
  source: 'tvmaze:tt-local-kr',
);

const _localizedJapaneseSeriesSubject = AnimeSubject(
  id: 57845,
  title: '本地化日剧',
  originalTitle: 'Localized Japanese Series',
  summary: '地区与语言已经本地化。',
  coverUrl: null,
  bannerUrl: null,
  date: '2023-01-01',
  platform: '剧集',
  language: '日语',
  region: '日本',
  status: '已完结',
  categories: [AnimeCategory(name: '剧情')],
  tags: [],
  totalEpisodes: 10,
  source: 'tvmaze:tt-local-jp',
);

const _movieDramaSubject = AnimeSubject(
  id: 47703,
  title: 'The Godfather',
  originalTitle: 'The Godfather',
  summary: '科里昂家族权力交接中的犯罪史诗。',
  coverUrl: null,
  bannerUrl: null,
  date: '1972-03-14',
  platform: 'Movie',
  language: 'English',
  region: 'United States',
  status: '电影',
  categories: [
    AnimeCategory(name: '电影'),
    AnimeCategory(name: 'Crime'),
    AnimeCategory(name: 'Drama'),
  ],
  tags: [
    AnimeTag(name: 'Wikidata'),
    AnimeTag(name: 'IMDb'),
  ],
  totalEpisodes: 1,
  source: 'wikidata',
);

const _localizedMovieSubject = AnimeSubject(
  id: 47704,
  title: '本地化电影',
  originalTitle: 'Localized Movie',
  summary: '平台、语言和地区已经本地化。',
  coverUrl: null,
  bannerUrl: null,
  date: '2024-01-01',
  platform: '电影',
  language: '英语',
  region: '美国',
  status: '电影',
  categories: [AnimeCategory(name: '电影')],
  tags: [],
  totalEpisodes: 1,
  source: 'custom-metadata',
);

const _playableMovieSubject = AnimeSubject(
  id: 70001,
  title: '公版测试短片',
  originalTitle: 'Public Domain Test Short',
  summary: '来自 Wikimedia Commons 的开放许可媒体，可直接播放。',
  coverUrl: null,
  bannerUrl: null,
  date: '2025-05-01',
  platform: 'Movie',
  language: 'English',
  region: 'Internet Archive',
  status: 'Internet Archive',
  categories: [AnimeCategory(name: '纪录片')],
  tags: [AnimeTag(name: 'Internet Archive')],
  totalEpisodes: 1,
  source: 'archive:public-domain-test-short',
);

const _backendPlayableMovieSubject = AnimeSubject(
  id: 70002,
  title: '后端测试电影',
  originalTitle: 'Backend Playback Test Movie',
  summary: '来自后端播放目录的测试影片。',
  coverUrl: null,
  bannerUrl: null,
  date: '2025-06-01',
  platform: 'Movie',
  language: 'English',
  region: 'United States',
  status: '电影',
  categories: [AnimeCategory(name: '纪录片')],
  tags: [AnimeTag(name: 'TMDB')],
  totalEpisodes: 1,
  source: 'tmdb:movie:70002',
);

const _feed = AnimeHomeFeed(
  hero: _subject,
  recent: [_subject],
  recommended: [_subject, _movieSubject],
  index: [_subject, _movieSubject],
  categories: [
    AnimeCategory(name: '动画', count: 2),
    AnimeCategory(name: '剧场版', count: 1),
  ],
  tags: [
    AnimeTag(name: 'TV', count: 1),
    AnimeTag(name: '剧场版', count: 1),
  ],
);

final _historyEntries = [
  for (var i = 1; i <= 7; i++)
    LibraryEntry(
      subject: _subject.copyWith(summary: '测试历史 $i'),
      episode: AnimeEpisode(
        id: 1000 + i,
        subjectId: _subject.id,
        number: i,
        title: '',
        airdate: '2022-10-${(7 + i).toString().padLeft(2, '0')}',
        duration: '24:00',
        description: '',
        thumbnailUrl: null,
      ),
      updatedAt: DateTime(2026, 5, 5, 12, i),
      note: '测试历史 $i',
      positionSeconds: i == 1 ? 120 : 0,
      durationSeconds: i == 1 ? 1440 : 0,
    ),
];

const _sourceCatalog = SourceCatalogState(
  version: 1,
  totalSources: 2,
  playbackRuleCounts: {'source:tvbox': 2, 'source:m3u': 0},
  availablePlaybackRuleCount: 2,
  activePlaybackRuleCount: 2,
  sources: [
    VideoSource(
      id: 'source:tvbox',
      name: '测试 TVBox',
      kind: VideoSourceKind.tvBox,
      importUrl: 'https://example.com/tvbox.json',
      baseUrl: 'https://example.com/tvbox.json',
      tags: ['TVBox', '动漫'],
      supportsSearch: true,
      usesNativePlayer: true,
      enabled: true,
      health: 'unknown',
      message: 'TVBox 配置，2 个可解析静态站点',
    ),
    VideoSource(
      id: 'source:m3u',
      name: '测试直播',
      kind: VideoSourceKind.liveM3u,
      importUrl: 'https://example.com/live.m3u',
      baseUrl: 'https://example.com/live.m3u',
      tags: ['直播', 'M3U'],
      usesNativePlayer: true,
      enabled: false,
      health: 'unknown',
      message: 'M3U 直播源，12 个频道',
    ),
  ],
);
