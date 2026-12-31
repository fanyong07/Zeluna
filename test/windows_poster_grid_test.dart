import 'dart:async';

import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/catalog/catalog_query.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:anime/src/shared_ui/skeleton.dart';
import 'package:anime/src/shared_ui/windows_poster_grid.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _subject = AnimeSubject(
  id: 42,
  title: '这是一部片名很长的测试作品',
  originalTitle: '',
  summary: '',
  coverUrl: 'demo:FF123456',
  bannerUrl: null,
  date: '2026',
  platform: 'TV',
  language: '',
  region: '',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);

class _CatalogController extends AnimeController {
  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: _subject,
      recent: const [_subject],
      recommended: const [],
      index: const [_subject],
      categories: List.generate(
        32,
        (i) => AnimeCategory(name: '题材$i', count: 234),
      ),
      tags: List.generate(32, (i) => AnimeTag(name: '风格$i', count: 123)),
    ),
  );

  CatalogQuery? query;
  @override
  Future<CatalogPageResult> queryCatalog(
    CatalogQuery q, {
    String? cursor,
  }) async {
    query = q;
    return CatalogPageResult(
      subjects: List.generate(
        30,
        (i) => AnimeSubject.fromJson({
          ..._subject.toJson(),
          'id': 200 + i,
          'stableKey': 'bangumi:${200 + i}',
        }),
      ),
    );
  }
}

Widget _desktop(Widget page, {double textScale = 1}) => MaterialApp(
  theme: ThemeData(platform: TargetPlatform.windows),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(
      textScaler: TextScaler.linear(textScale),
      disableAnimations: true,
    ),
    child: child!,
  ),
  home: page,
);

Widget _wall({
  VoidCallback? onOpen,
  VoidCallback? onMenu,
  double textScale = 1,
  bool loading = false,
}) => _desktop(
  Scaffold(
    body: loading
        ? const PosterGridSkeleton(count: 8)
        : Builder(
            builder: (context) => GridView.builder(
              gridDelegate: WindowsPosterGrid(context),
              itemCount: 24,
              itemBuilder: (context, index) => PosterCard(
                subject: _subject,
                onTap: onOpen ?? () {},
                trailing: index == 0
                    ? InkWell(
                        key: const ValueKey('options'),
                        onTap: onMenu,
                        child: const SizedBox(
                          width: 40,
                          height: 36,
                          child: Icon(Icons.more_horiz_rounded, size: 18),
                        ),
                      )
                    : null,
              ),
            ),
          ),
  ),
  textScale: textScale,
);

void main() {
  test('poster density changes gradually with the available width', () {
    int previous = 1;
    for (var width = 320.0; width <= 4096; width++) {
      final count = WindowsPosterGrid.columns(width);
      final poster =
          (width + WindowsPosterGrid.gap) / count - WindowsPosterGrid.gap;
      expect(count, inInclusiveRange(previous, previous + 1));
      expect(poster, inInclusiveRange(120, 196));
      previous = count;
    }
    expect([406.0, 591.0, 524.0, 600.0].map(WindowsPosterGrid.columns), [
      3,
      3,
      3,
      4,
    ]);
    expect([843.0, 854.0].map(WindowsPosterGrid.columns), [5, 5]);
    expect([1435.0, 1776.0].map(WindowsPosterGrid.columns), [8, 10]);
    expect([2288.0, 2432.0].map(WindowsPosterGrid.columns), [12, 12]);
  });

  testWidgets('artwork, titles and loading cells share the same geometry', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final (width, dpr, scale) in [
      (396.0, 1.0, 2.0),
      (843.0, 1.25, 1.0),
      (854.0, 1.5, 1.5),
      (1435.0, 1.5, 1.0),
      (1776.0, 1.25, 1.0),
      (2432.0, 1.0, 1.0),
    ]) {
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = Size(width, 800) * dpr;
      await tester.pumpWidget(_wall(textScale: scale));
      final columns = WindowsPosterGrid.columns(width);
      final art = find.byType(PosterArt);
      final first = tester.getRect(art.first);
      final second = tester.getRect(art.at(1));
      final last = tester.getRect(art.at(columns - 1));
      final nextRow = tester.getRect(art.at(columns));
      final titles = find.byTooltip(_subject.title);
      expect(first.width / first.height, closeTo(2 / 3, 1e-6));
      expect(second.size, first.size);
      expect(
        tester.getTopLeft(titles.first).dy,
        tester.getTopLeft(titles.at(1)).dy,
      );
      expect(first.left, 0);
      expect(last.right, closeTo(width, 1e-6));
      expect(second.left - first.right, closeTo(WindowsPosterGrid.gap, 1e-6));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(_wall(textScale: scale, loading: true));
      final boxes = find.byWidgetPredicate(
        (w) => w is SkeletonBox && w.width == double.infinity,
      );
      expect(tester.getRect(boxes.first), first);
      expect(tester.getRect(boxes.at(columns - 1)), last);
      expect(tester.getRect(boxes.at(columns)), nextRow);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('hover keeps art still and options do not open details', (
    tester,
  ) async {
    var opened = 0;
    var menus = 0;
    await tester.pumpWidget(
      _wall(onOpen: () => opened++, onMenu: () => menus++),
    );
    final art = find.byType(PosterArt).first;
    final before = tester.getRect(art);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: before.center);
    addTearDown(mouse.removePointer);
    await tester.pumpAndSettle();
    expect(tester.getRect(art), before);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
    final options = find.byKey(const ValueKey('options'));
    expect(tester.getSize(options), const Size(28, 26));
    await tester.tap(options);
    expect(menus, 1);
    expect(opened, 0);
    await tester.tap(find.byKey(const ValueKey('posterCardInk')).first);
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('subject list keeps the loading grid origin when data arrives', (
    tester,
  ) async {
    final subjects = Completer<List<AnimeSubject>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_CatalogController.new),
        ],
        child: _desktop(
          SubjectListPage(title: '题材', loader: (_) => subjects.future),
        ),
      ),
    );
    await tester.pump();
    final boxes = find.byWidgetPredicate(
      (w) => w is SkeletonBox && w.width == double.infinity,
    );
    final first = tester.getRect(boxes.first);
    final second = tester.getRect(boxes.at(1));
    subjects.complete(const [_subject, _subject]);
    await tester.pumpAndSettle();
    final art = find.byType(PosterArt);
    expect(tester.getRect(art.first), first);
    expect(tester.getRect(art.at(1)), second);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'library filters preserve the full poster grid at changing Windows widths',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(955, 820);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_CatalogController.new),
          ],
          child: _desktop(const CatalogPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('片库'));
      await tester.pumpAndSettle();
      final controller =
          ProviderScope.containerOf(
                tester.element(find.byType(CatalogPage)),
                listen: false,
              ).read(animeControllerProvider.notifier)
              as _CatalogController;
      expect(find.byType(SubjectListPage), findsNothing);
      await tester.tap(find.text('奇幻'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('校园'));
      await tester.pumpAndSettle();
      for (final width in [
        430.0,
        619.0,
        620.0,
        955.0,
        966.0,
        1707.0,
        2048.0,
        2560.0,
      ]) {
        tester.view.physicalSize = Size(width, 820);
        await tester.pumpAndSettle();
        final art = find.byType(PosterArt);
        final grid = tester.getRect(find.byType(CustomScrollView));
        final first = tester.getRect(art.first);
        final columns = WindowsPosterGrid.columns(grid.width);
        final last = tester.getRect(art.at(columns - 1));
        expect(first.width / first.height, closeTo(2 / 3, 1e-6));
        expect(first.left, closeTo(grid.left, 1e-6));
        expect(last.right, closeTo(grid.right, 1e-6));
        expect(controller.query?.genre, '奇幻');
        expect(controller.query?.tags, ['校园']);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
