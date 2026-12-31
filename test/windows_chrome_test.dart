import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/search_history_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:anime/src/sources/external_source_adapters.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

class _Controller extends AnimeController {
  CatalogQuery? query;

  @override
  Future<Map<int, List<AnimeSubject>>> weeklySchedule() async => {
    for (var day = 0; day < 7; day++)
      day: [
        AnimeSubject.fromJson({'id': day + 1, 'title': '动画 $day'}),
      ],
  };

  @override
  Future<List<AnimeSubject>> movieSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) async => const [];

  @override
  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) async {
    this.query = query;
    return const CatalogPageResult(subjects: []);
  }

  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) async => const [];

  @override
  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) async => const SourceAdapterBatch<TorrentResource>();

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed.fromJson({'hero': <String, dynamic>{}}),
  );
}

class _History extends SearchHistoryStore {
  @override
  Future<List<String>> load(String accountId) async => ['Previous title'];
}

const _bodyKey = ValueKey('windowsTestContent');
const _toggleKey = ValueKey('sideNavigationToggle');

ProviderScope _scope(Widget child) => ProviderScope(
  overrides: [
    animeControllerProvider.overrideWith(_Controller.new),
    searchHistoryStoreProvider.overrideWithValue(_History()),
  ],
  child: child,
);

Widget _window(Widget chrome, {double textScale = 1}) => _scope(
  MaterialApp(
    theme: ThemeData(platform: TargetPlatform.windows),
    home: chrome,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
  ),
);

void _size(WidgetTester tester, double width, double height, {double dpr = 1}) {
  tester.view.devicePixelRatio = dpr;
  tester.view.physicalSize = Size(width * dpr, height * dpr);
}

void main() {
  setUp(() {
    sideNavigationCollapsed.value = false;
  });

  tearDown(() {
    sideNavigationCollapsed.value = false;
  });

  test('only Windows uses an immediate route in normal motion mode', () {
    for (final theme in [
      AnimeTheme.light(),
      AnimeTheme.dark(),
      AnimeTheme.dark(reduceMotion: true),
    ]) {
      final windows =
          theme.pageTransitionsTheme.builders[TargetPlatform.windows]!;
      expect(windows.transitionDuration, Duration.zero);
      expect(windows.reverseTransitionDuration, Duration.zero);
    }
    final android = AnimeTheme.dark()
        .pageTransitionsTheme
        .builders[TargetPlatform.android]!;
    expect(android.transitionDuration, greaterThan(Duration.zero));
    expect(android.reverseTransitionDuration, greaterThan(Duration.zero));
  });

  testWidgets('calendar switches weekdays in place', (tester) async {
    addTearDown(tester.view.reset);
    _size(tester, 1267, 714);
    await tester.pumpWidget(_window(const SchedulePage()));
    await tester.pumpAndSettle();
    final tabs = tester.widget<TabBarView>(find.byType(TabBarView)).controller!;
    expect(tabs.animationDuration, Duration.zero);
    final x = tester.getTopLeft(find.byType(TabBarView)).dx;
    for (final day in [0, 5, 4]) {
      await tester.tap(find.byKey(ValueKey('schedule-day-$day')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(tabs.index, day);
      expect(tabs.indexIsChanging, isFalse);
      expect(
        tester.getTopLeft(find.byKey(ValueKey('schedule-result-$day'))).dx,
        closeTo(x, 0.01),
      );
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'all seven Windows weekdays fit above the catalog at every size',
    (tester) async {
      addTearDown(tester.view.reset);
      for (final scale in [1.0, 1.6, 2.0]) {
        _size(tester, 802, 618);
        await tester.pumpWidget(
          _window(const SchedulePage(), textScale: scale),
        );
        await tester.pumpAndSettle();
        for (final width in [
          430.0,
          526.0,
          619.0,
          620.0,
          802.0,
          955.0,
          1267.0,
          2048.0,
        ]) {
          _size(tester, width, 618, dpr: 1.25);
          await tester.pumpAndSettle();
          final grid = tester.getRect(find.byType(TabBarView));
          for (var day = 0; day < 7; day++) {
            final tile = find.byKey(ValueKey('schedule-day-$day'));
            expect(tile.hitTestable(), findsOneWidget);
            final rect = tester.getRect(tile);
            expect(rect.left, greaterThanOrEqualTo(grid.left - .1));
            expect(rect.right, lessThanOrEqualTo(grid.right + .1));
          }
          expect(find.byTooltip('后面的日期'), findsNothing);
          expect(
            tester.takeException(),
            isNull,
            reason: 'width $width scale $scale',
          );
        }
      }
    },
  );

  testWidgets('Windows sidebar, nested pages and back switch in place', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    _size(tester, 1267, 714);
    final router = GoRouter(
      routes: [
        for (final item in ChromeDestination.values)
          GoRoute(
            path: item.route,
            builder: (_, _) => AppChrome(
              active: item,
              child: SizedBox.expand(key: ValueKey(item)),
            ),
          ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      _scope(
        MaterialApp.router(
          theme: AnimeTheme.dark().copyWith(platform: TargetPlatform.windows),
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final target = tester.getRect(
      find.byKey(const ValueKey(ChromeDestination.home)),
    );
    for (final item in [
      ...ChromeDestination.values.skip(1),
      ChromeDestination.home,
    ]) {
      await tester.tap(find.text(item.label).hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final page = find.byKey(ValueKey(item));
      expect(tester.getRect(page), target, reason: item.route);
      expect(find.byType(AppChrome), findsOneWidget);
      expect(
        ModalRoute.of(tester.element(page))!.animation!.isCompleted,
        isTrue,
      );
      await tester.pumpAndSettle();
    }
    final navigator = Navigator.of(
      tester.element(find.byKey(const ValueKey(ChromeDestination.home))),
    );
    const key = ValueKey('nested-page');
    final route = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(key: key),
    );
    navigator.push(route);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.getTopLeft(find.byKey(key)), Offset.zero);
    expect(route.animation!.isCompleted, isTrue);
    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(key), findsNothing);
    expect(
      tester.getRect(find.byKey(const ValueKey(ChromeDestination.home))),
      target,
    );
  });

  testWidgets('filters reflow and keep the active catalog query when hidden', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    _size(tester, 955, 712);
    await tester.pumpWidget(
      _window(const MetadataHubPage(kind: MetadataHubKind.movie)),
    );
    await tester.pumpAndSettle();
    final controller =
        ProviderScope.containerOf(
              tester.element(find.byType(MetadataHubPage)),
              listen: false,
            ).read(animeControllerProvider.notifier)
            as _Controller;
    final genre = find.text('科幻');
    await tester.tap(genre);
    await tester.pumpAndSettle();
    expect(controller.query?.genre, '科幻');
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    expect(controller.query?.year, 2025);
    final toggle = find.byKey(const ValueKey('windowsFilters'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('科幻  ·  2025年'), findsOneWidget);
    _size(tester, 430, 340, dpr: 1.5);
    await tester.pumpAndSettle();
    expect(find.text('电影'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(genre, findsOneWidget);
    expect(tester.takeException(), isNull);
    _size(tester, 2048, 1104, dpr: 1.25);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('语言')).dy,
      tester.getTopLeft(find.text('题材')).dy,
    );
    expect(
      tester.getTopLeft(find.text('播放')).dy,
      tester.getTopLeft(find.text('年份')).dy,
    );
    expect(controller.query?.genre, '科幻');
    expect(controller.query?.year, 2025);
    await tester.tap(find.byTooltip('重置筛选'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('重置筛选'), findsNothing);
    await tester.tap(find.text('热门'));
    await tester.pumpAndSettle();
    expect(controller.query?.sort, CatalogSortMode.popular);
    expect(controller.query?.year, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'movie and global results never light up the anime rail by default',
    (tester) async {
      addTearDown(tester.view.reset);
      _size(tester, 1267, 714);
      await tester.pumpWidget(
        _window(
          const SearchPage(keyword: 'Fate', scope: SubjectContentType.movie),
        ),
      );
      await tester.pumpAndSettle();
      AppChrome shell() => tester.widget<AppChrome>(find.byType(AppChrome));
      expect(shell().active, ChromeDestination.movie);
      expect(shell().windowsHighlight, isTrue);
      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();
      expect(shell().windowsHighlight, isFalse);
      await tester.tap(find.text('剧集').last);
      await tester.pumpAndSettle();
      expect(shell().active, ChromeDestination.series);
      expect(shell().windowsHighlight, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'search stays centered above content and keeps focus through rail and tab changes',
    (tester) async {
      addTearDown(tester.view.reset);
      _size(tester, 1267, 714);
      await tester.pumpWidget(
        _window(
          const AppChrome(
            active: ChromeDestination.home,
            windowsTabs: SizedBox(height: 42, child: Text('Windows tabs')),
            child: SizedBox.expand(key: _bodyKey),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      final content = find.byKey(_bodyKey);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      final focus = tester.widget<TextField>(field).focusNode!;
      expect(focus.hasFocus, isTrue);
      expect(find.text('Previous title'), findsOneWidget);

      for (final width in [
        955.0,
        966.0,
        1046.0,
        1100.0,
        1120.0,
        1174.0,
        1209.0,
        1210.0,
        1267.0,
        1707.0,
        2048.0,
        2560.0,
      ]) {
        _size(tester, width, 714, dpr: 1.25);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'width $width');
        expect(
          tester.getCenter(field).dx,
          closeTo(tester.getCenter(content).dx, .1),
          reason: 'width $width',
        );
        expect(focus.hasFocus, isTrue);
        expect(find.text('Windows tabs'), findsOneWidget);
        expect(find.byTooltip('最小化'), findsOneWidget);
        expect(find.byTooltip('最大化'), findsOneWidget);
        expect(find.byTooltip('关闭'), findsOneWidget);
        if (width == 955 || width == 966) {
          expect(tester.getTopLeft(content).dx, 68);
        }
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Previous title'), findsNothing);
      expect(focus.hasFocus, isFalse);
      await tester.tap(find.byKey(_toggleKey));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(content).dx, 68);
      expect(
        tester.getCenter(field).dx,
        closeTo(tester.getCenter(content).dx, .1),
      );
      await tester.tap(find.byKey(_toggleKey));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(content).dx, 196);
      expect(
        tester.getCenter(field).dx,
        closeTo(tester.getCenter(content).dx, .1),
      );
    },
  );

  testWidgets(
    'short windows keep actions, search submission and back accessible',
    (tester) async {
      addTearDown(tester.view.reset);
      _size(tester, 414, 320);
      var backs = 0;
      String? submitted;
      for (final scale in [1.0, 1.6]) {
        await tester.pumpWidget(
          _window(
            AppChrome(
              active: ChromeDestination.movie,
              onBack: () => backs++,
              onSearch: (s) => submitted = s,
              trailing: IconButton(
                tooltip: '刷新',
                onPressed: () {},
                icon: const Icon(Icons.refresh),
              ),
              child: const SizedBox.expand(key: _bodyKey),
            ),
            textScale: scale,
          ),
        );
        for (final width in [
          414.0,
          430.0,
          509.0,
          510.0,
          619.0,
          620.0,
          720.0,
          790.0,
          980.0,
        ]) {
          _size(tester, width, 320, dpr: 1.5);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'width $width');
          final rect = tester.getRect(find.byType(TextField));
          expect(
            rect.left,
            greaterThanOrEqualTo(tester.getRect(find.byTooltip('返回')).right),
          );
          expect(
            rect.right,
            lessThanOrEqualTo(tester.getRect(find.byTooltip('刷新')).left),
          );
        }
      }
      await tester.enterText(find.byType(TextField), 'Fate');
      await tester.tap(find.byKey(const ValueKey('appSearchSubmit')));
      await tester.pump();
      expect(submitted, 'Fate');
      await tester.tap(find.byTooltip('清空'));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(backs, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow windows navigate via an overlay without squeezing the body',
    (tester) async {
      addTearDown(tester.view.reset);
      _size(tester, 430, 560);
      final router = GoRouter(
        routes: [
          for (final item in ChromeDestination.values)
            GoRoute(
              path: item.route,
              builder: (_, _) => AppChrome(
                active: item,
                showSearch: false,
                title: 'Current page',
                child: const SizedBox.expand(key: _bodyKey),
              ),
            ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        _scope(
          MaterialApp.router(
            theme: ThemeData(platform: TargetPlatform.windows),
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('电影'), findsNothing);
      expect(tester.getSize(find.byKey(_bodyKey)).width, 430);
      await tester.tap(find.byKey(_toggleKey));
      await tester.pumpAndSettle();
      expect(find.text('电影'), findsOneWidget);
      expect(tester.getSize(find.byKey(_bodyKey)).width, 430);
      await tester.tap(find.text('电影'));
      await tester.pumpAndSettle();
      expect(router.state.uri.path, '/movies');
      expect(find.byType(Drawer), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('secondary rail is excluded from the search axis', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    _size(tester, 2048, 1104);
    await tester.pumpWidget(
      _window(
        const AppChrome(
          active: ChromeDestination.schedule,
          rightRail: Text('追番列表'),
          child: SizedBox.expand(key: _bodyKey),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('追番列表'), findsOneWidget);
    expect(
      tester.getCenter(find.byType(TextField)).dx,
      closeTo(tester.getCenter(find.byKey(_bodyKey)).dx, .1),
    );
    expect(tester.takeException(), isNull);
  });
}
