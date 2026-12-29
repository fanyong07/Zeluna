import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:anime/src/shared_ui/windows_poster_grid.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _spotlight = find.byKey(const ValueKey('windows-home-spotlight'));
final _queue = find.byKey(const ValueKey('windows-home-queue'));
final _expand = find.byKey(const ValueKey('expand-home-recommendations'));

void main() {
  testWidgets('Windows home tracks the actual poster columns during resize', (
    tester,
  ) async {
    await _mount(tester, history: 8);
    for (final size in const [
      Size(430, 340),
      Size(620, 400),
      Size(740, 560),
      Size(960, 640),
      Size(1280, 720),
      Size(1707, 912),
      Size(2560, 1400),
      Size(820, 620),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size');
      final area = tester.getRect(_spotlight);
      final columns = WindowsPosterGrid.columns(area.width);
      final cards = find.byType(PosterCard);
      final art = tester.getSize(
        find.byKey(const ValueKey('windows-home-artwork')).first,
      );
      expect(art.aspectRatio, lessThanOrEqualTo(2.36));
      if (size.width == 2560) {
        final poster = find.descendant(
          of: _spotlight,
          matching: find.byWidgetPredicate(
            (widget) => widget is PosterArt && widget.coverUrl == 'cover-0',
          ),
        );
        expect(tester.getSize(poster).aspectRatio, closeTo(2 / 3, 0.01));
      }
      expect(find.byTooltip('下一张'), findsOneWidget);
      // On short windows the resume strip is on the first screen. Scroll to
      // the lazily built grid before measuring it, then reset for the resize.
      final viewport = Scrollable.of(tester.element(_spotlight));
      if (cards.evaluate().isEmpty) {
        expect(area.width, lessThan(900), reason: '$size');
        final firstPoster = find.byWidgetPredicate(
          (w) => w is PosterCard && w.subject.id == 1,
        );
        await tester.scrollUntilVisible(
          firstPoster,
          120,
          scrollable: find.byElementPredicate((e) => e == viewport.context),
          maxScrolls: 6,
        );
        await tester.pumpAndSettle();
        expect(firstPoster.hitTestable(), findsOneWidget);
      }
      expect(tester.getRect(cards.first).left, closeTo(area.left, 0.1));
      expect(
        tester.getRect(cards.at(columns - 1)).right,
        closeTo(area.right, 0.1),
      );
      final grid = tester.widget<SliverGrid>(find.byType(SliverGrid).first);
      expect(grid.delegate.estimatedChildCount! % columns, 0);
      if (area.width < 900) {
        expect(_queue, findsNothing);
      } else {
        final panel = tester.getRect(_queue);
        expect(panel.right, closeTo(area.right, 0.1));
        expect(panel.bottom, closeTo(area.bottom, 0.1));
        final first = columns - (columns / 3).round();
        expect(tester.getRect(cards.at(first)).left, closeTo(panel.left, 0.1));
      }
      if (viewport.position.pixels != 0) {
        viewport.position.jumpTo(0);
        await tester.pumpAndSettle();
      }
    }
  });

  testWidgets(
    'Windows full batch and all eight progress entries are reachable',
    (tester) async {
      await _mount(tester, history: 8);
      final seen = <String>{};
      for (var i = 0; i < 3; i++) {
        final notes = find.descendant(
          of: _queue,
          matching: find.textContaining('观看到'),
        );
        seen.addAll(tester.widgetList<Text>(notes).map((text) => text.data!));
        final next = find.descendant(
          of: _queue,
          matching: find.widgetWithIcon(
            IconButton,
            Icons.chevron_right_rounded,
          ),
        );
        if (next.evaluate().isEmpty ||
            tester.widget<IconButton>(next).onPressed == null) {
          break;
        }
        await tester.tap(next);
        await tester.pumpAndSettle();
      }
      expect(seen.length, 8);
      expect(find.text('展开全部 24 部'), findsOneWidget);
      int count() => tester
          .widget<SliverGrid>(find.byType(SliverGrid).first)
          .delegate
          .estimatedChildCount!;
      final preview = count();
      expect(preview, lessThan(24));
      await tester.tap(_expand);
      await tester.pumpAndSettle();
      expect(count(), 24);
      await tester.tap(_expand);
      await tester.pumpAndSettle();
      expect(count(), preview);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Windows with no history can preview another featured title', (
    tester,
  ) async {
    await _mount(tester, history: 0);
    expect(find.text('更多精选'), findsOneWidget);
    final other = find
        .descendant(of: _queue, matching: find.textContaining('片单作品'))
        .first;
    final title = tester.widget<Text>(other).data!;
    await tester.tap(other);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _queue, matching: find.text(title)),
      findsNothing,
    );
    expect(
      find.descendant(of: _spotlight, matching: find.text(title)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows large text keeps details and carousel controls apart', (
    tester,
  ) async {
    await _mount(tester, history: 8, scale: 1.6);
    for (final width in [430.0, 720.0, 1250.0, 1800.0]) {
      tester.view.physicalSize = Size(width, 900);
      await tester.pumpAndSettle();
      final controls = find.byKey(const ValueKey('homeCarouselControls'));
      expect(
        tester.getRect(find.text('查看详情')).bottom,
        lessThanOrEqualTo(tester.getRect(controls).top),
      );
      expect(tester.takeException(), isNull, reason: '$width');
    }
  });

  testWidgets('Windows progress updates leave recommendation cards mounted', (
    tester,
  ) async {
    final controller = await _mount(tester, history: 1);
    final card = find.byType(PosterCard).first;
    final before = tester.widget<PosterCard>(card);
    final location = tester.getRect(card);
    controller.progress(600);
    await tester.pumpAndSettle();
    final indicator = find.descendant(
      of: _queue,
      matching: find.byType(LinearProgressIndicator),
    );
    expect(tester.widget<LinearProgressIndicator>(indicator).value, 0.5);
    expect(find.textContaining('10:00'), findsOneWidget);
    expect(tester.widget<PosterCard>(card), same(before));
    controller.progress(null);
    await tester.pumpAndSettle();
    expect(find.text('更多精选'), findsOneWidget);
    expect(tester.getRect(card), location);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows empty recommendations expose a working refresh button', (
    tester,
  ) async {
    final controller = await _mount(tester, history: 1);
    controller.emptyPicks();
    await tester.pumpAndSettle();
    expect(_spotlight, findsNothing);
    expect(_expand, findsNothing);
    expect(find.text('继续观看'), findsWidgets);
    await tester.tap(find.text('暂无推荐，点击刷新'));
    await tester.pumpAndSettle();
    expect(controller.refreshes, 1);
    expect(tester.takeException(), isNull);
  });
}

Future<_Controller> _mount(
  WidgetTester tester, {
  required int history,
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1260, 860);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final controller = _Controller(history);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => controller)],
      child: MaterialApp(
        theme: AnimeTheme.dark().copyWith(platform: TargetPlatform.windows),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: child!,
        ),
        home: const CatalogPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

class _Controller extends AnimeController {
  _Controller(this.historyCount);
  final int historyCount;
  int refreshes = 0;

  void progress(int? seconds) {
    final current = state.requireValue;
    state = AsyncData(
      current.copyWith(
        history: [
          if (seconds != null)
            current.history.first.copyWith(positionSeconds: seconds),
        ],
      ),
    );
  }

  void emptyPicks() {
    final current = state.requireValue;
    state = AsyncData(
      current.copyWith(
        homeFeed: current.homeFeed.withPicks(const [], const {}),
      ),
    );
  }

  @override
  Future<void> refreshHome() async {
    refreshes++;
  }

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: _subject(0),
      recommended: [for (var i = 1; i <= 24; i++) _subject(i)],
      recent: [_subject(26)],
      index: const [],
      categories: const [],
      tags: const [],
    ),
    history: [
      for (var i = 0; i < historyCount; i++)
        LibraryEntry(
          subject: _subject(30 + i),
          updatedAt: DateTime.utc(2026, 1, i + 1),
          note: '观看到第 ${i + 1} 集',
          positionSeconds: (i + 1) * 20,
          durationSeconds: 1200,
        ),
    ],
  );

  AnimeSubject _subject(int id) => AnimeSubject(
    id: id,
    title: id == 0 ? '这是用于窄窗验证的非常长的推荐标题' : '片单作品 $id',
    originalTitle: '',
    summary: '在熟悉的城市里，少年和他的伙伴们展开了一段意想不到的旅程。',
    // Non-network fixtures let the widget exercise both artwork layouts offline.
    coverUrl: id == 0 || id >= 30 ? 'cover-$id' : null,
    bannerUrl: id == 0 ? 'banner-$id' : null,
    date: '2026-04-01',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '已完结',
    categories: const [],
    tags: const [],
    totalEpisodes: 12,
    ratingScore: 8.6,
    ratingTotal: 80,
  );
}
