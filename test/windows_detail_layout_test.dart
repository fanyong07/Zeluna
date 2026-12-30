import 'dart:async';

import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

void main() {
  testWidgets('separate synopsis and full-width episodes survive resizing', (
    tester,
  ) async {
    final controller = _Controller(
      subject: _subject.copyWith(
        title: '跨越漫长旅途的同行者与他们的故事' * 3,
        summary: '旅途没有终点，同行的人仍会相遇。' * 60,
      ),
      episodes: List.generate(240, (i) => _episode(i + 1)),
    );
    await _pump(tester, controller);
    final poster = find.byKey(const ValueKey('windowsDetailPoster'));
    final summary = find.byKey(const ValueKey('windowsDetailSummary'));
    final scroll = find.byKey(const ValueKey('detailUnifiedScroll'));
    final action = _action('立即播放');
    for (final size in const [
      Size(430, 340),
      Size(519, 420),
      Size(520, 420),
      Size(620, 480),
      Size(640, 480),
      Size(960, 680),
      Size(1120, 720),
      Size(1280, 760),
      Size(2048, 1104),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size');
      expect(tester.getSize(poster).aspectRatio, closeTo(2 / 3, 0.001));
      expect(action.hitTestable(), findsOneWidget, reason: '$size');
      expect(find.widgetWithText(Tab, '简介'), findsOneWidget);
      expect(find.widgetWithText(Tab, '选集'), findsOneWidget);
      expect(find.widgetWithText(Tab, '概览'), findsNothing);
      expect(_tile(0).hitTestable(), findsNothing);
      if (size.width >= 1280) {
        final synopsis = tester.getRect(summary);
        expect(synopsis.width, lessThanOrEqualTo(760));
        expect(synopsis.right, lessThan(tester.getTopLeft(find.text('分类')).dx));
        expect(tester.widget<Text>(summary).maxLines, isNull);
      }
    }
    await _showEpisodes(tester);
    final header = find.byKey(const ValueKey('detailSummaryHeader'));
    final batch = find.byKey(const ValueKey('detailBatchDownloadButton'));
    for (final (size, count) in const [
      (Size(2048, 1104), 6),
      (Size(1280, 760), 4),
      (Size(526, 506), 2),
      (Size(430, 600), 1),
      (Size(2048, 1104), 6),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size');
      expect(batch, findsOneWidget);
      expect(
        tester.getRect(_tile(0)).left,
        closeTo(tester.getRect(header).left, 1),
      );
      expect(
        tester.getRect(_tile(count - 1)).right,
        closeTo(tester.getRect(header).right, 1),
      );
      expect(tester.getRect(_tile(0)).height, closeTo(58, 0.001));
      expect(
        tester.getRect(_tile(count)).top - tester.getRect(_tile(0)).top,
        closeTo(68, 0.001),
      );
      expect(
        find.descendant(
          of: _tile(0),
          matching: find.byIcon(Icons.play_arrow_rounded),
        ),
        findsOneWidget,
      );
      expect(summary.hitTestable(), findsNothing);
    }
    expect(controller.requests, 1);
    expect(_tile(239), findsNothing, reason: '长目录应按需构建');
    await tester.drag(scroll, const Offset(0, -620));
    await tester.pumpAndSettle();
    expect(poster, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'detail tabs survive slow loading, empty episodes and DPI changes',
    (tester) async {
      final pending = Completer<AnimeDetailBundle>();
      final controller = _Controller(episodes: [], pending: pending.future);
      await _pump(tester, controller);
      expect(_action('正在加载选集…'), findsOneWidget);
      expect(tester.widgetList<Tab>(find.byType(Tab)).map((tab) => tab.text), [
        '简介',
        '选集',
        '角色',
        '职员',
        '推荐',
      ]);
      expect(_tile(0), findsNothing);
      pending.complete(
        const AnimeDetailBundle(
          subject: _subject,
          episodes: [],
          characters: [
            AnimeCharacter(
              id: 1,
              name: '明月',
              relation: '主角',
              cv: '配音',
              summary: '',
            ),
          ],
          staff: [AnimeStaff(id: 2, name: '阿晖', role: '导演', career: '')],
          recommendations: [
            AnimeRecommendation(subject: _subject, relation: '续篇'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(_action('暂无可播放集数'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('detailBatchDownloadButton')),
        findsNothing,
      );
      tester.view.physicalSize = const Size(1536, 1024);
      for (final (scale, tab, expected) in const [
        (1.0, '角色', '主角'),
        (1.25, '职员', '导演'),
        (1.5, '推荐', '续篇'),
        (2.0, '简介', '相遇在旅途的第一天。'),
      ]) {
        tester.view.devicePixelRatio = scale;
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(Tab, tab));
        await tester.pumpAndSettle();
        expect(find.text(expected), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      expect(controller.requests, 1);
    },
  );

  testWidgets(
    'resume, selected tile and playback use the same season and episode',
    (tester) async {
      final first = _episode(3, season: 1, local: 3);
      final current = _episode(15, season: 2, local: 3);
      final controller = _Controller(
        episodes: [first, current],
        history: _episode(15, season: 2, local: 3),
      );
      PlaySessionRequest? request;
      final router = await _pump(
        tester,
        controller,
        onPlay: (value) => request = value,
      );
      await _showEpisodes(tester);
      expect(_selected(0), findsNothing);
      expect(_selected(1), findsOneWidget);
      expect(tester.widget<Tooltip>(_tile(1)).message, contains('第2季'));
      await tester.tap(_action('继续第 2 季 · 第 3 集'));
      await tester.pumpAndSettle();
      expect(request?.episode, same(current));
      expect(request?.resumePosition, const Duration(minutes: 2));
      controller.setHistory(first);
      router.pop();
      await tester.pumpAndSettle();
      expect(_selected(0), findsOneWidget);
      expect(_selected(1), findsNothing);
      await tester.tap(_tile(1));
      await tester.pumpAndSettle();
      expect(request?.episode, same(current));
      expect(request?.resumePosition, Duration.zero);
      expect(controller.requests, 1);
    },
  );

  testWidgets(
    'missing and ambiguous history require an explicit episode choice',
    (tester) async {
      final controller = _Controller(
        episodes: [_episode(3, season: 1), _episode(3, season: 2)],
        history: _episode(4),
      );
      PlaySessionRequest? request;
      await _pump(tester, controller, onPlay: (value) => request = value);
      for (final number in [4, 3]) {
        controller.setHistory(_episode(number));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(Tab, '简介'));
        await tester.pumpAndSettle();
        expect(find.textContaining('请手动选集'), findsOneWidget);
        await tester.tap(_action('立即播放'));
        await tester.pumpAndSettle();
        expect(_tile(0).hitTestable(), findsOneWidget);
        expect(_selected(0), findsNothing);
        expect(_selected(1), findsNothing);
        expect(request, isNull);
      }
      await tester.tap(_tile(1));
      await tester.pumpAndSettle();
      expect(request?.episode.seasonNumber, 2);
    },
  );

  testWidgets(
    'single movie keeps its synopsis, actions and no redundant grid',
    (tester) async {
      final movie = _subject.copyWith(source: 'tmdb:movie', totalEpisodes: 1);
      await _pump(
        tester,
        _Controller(
          subject: movie,
          episodes: [_episode(1)],
          history: _episode(1),
        ),
      );
      expect(_action('继续播放'), findsOneWidget);
      expect(find.text('选集'), findsNothing);
      expect(find.text('简介'), findsOneWidget);
      expect(find.text('标签'), findsOneWidget);
      expect(_action('想看'), findsOneWidget);
      expect(_action('收藏'), findsOneWidget);
      expect(_action('下载'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _showEpisodes(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(Tab, '选集'));
  await tester.pump();
  final episodes = find.byKey(const ValueKey('detailEpisodeGrid'));
  expect(episodes, findsOneWidget);
  expect(
    tester.getRect(episodes).left,
    closeTo(
      tester.getRect(find.byKey(const ValueKey('detailSummaryHeader'))).left,
      1,
    ),
  );
  expect(
    DefaultTabController.of(tester.element(episodes)).animationDuration,
    Duration.zero,
  );
  await tester.pumpAndSettle();
  expect(episodes, findsOneWidget);
}

Finder _tile(int index) => find.byKey(ValueKey('windowsEpisode-$index'));

Finder _action(String label) => find.descendant(
  of: find.byKey(const ValueKey('detailHero')),
  matching: find.text(label),
);

Finder _selected(int index) => find.descendant(
  of: _tile(index),
  matching: find.byWidgetPredicate(
    (w) => w is Semantics && w.properties.selected == true,
  ),
);

Future<GoRouter> _pump(
  WidgetTester tester,
  _Controller owner, {
  ValueChanged<PlaySessionRequest>? onPlay,
}) async {
  tester.view.physicalSize = const Size(1280, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => DetailPage(subject: owner.subject),
      ),
      GoRoute(
        path: '/player',
        builder: (_, state) {
          onPlay?.call(state.extra as PlaySessionRequest);
          return const Scaffold();
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => owner)],
      child: MaterialApp.router(
        theme: AnimeTheme.dark().copyWith(
          platform: TargetPlatform.windows,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        routerConfig: router,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return router;
}

class _Controller extends AnimeController {
  _Controller({
    this.subject = _subject,
    required this.episodes,
    this.history,
    this.pending,
  });

  final AnimeSubject subject;
  final List<AnimeEpisode> episodes;
  final AnimeEpisode? history;
  final Future<AnimeDetailBundle>? pending;
  int requests = 0;

  @override
  bool get supportsOfflineDownloads => true;

  LibraryEntry _entry(AnimeEpisode episode) => LibraryEntry(
    subject: subject,
    episode: episode,
    updatedAt: DateTime.utc(2026),
    positionSeconds: 120,
    durationSeconds: 1440,
  );

  void setHistory(AnimeEpisode value) {
    state = AsyncData(state.requireValue.copyWith(history: [_entry(value)]));
  }

  @override
  Future<AnimeState> build() async => AnimeState(
    settings: const PlaybackSettings(rememberLine: false),
    homeFeed: const AnimeHomeFeed(
      hero: _subject,
      recent: [_subject],
      recommended: [_subject],
      index: [_subject],
      categories: [],
      tags: [],
    ),
    history: [if (history case final episode?) _entry(episode)],
  );

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    requests++;
    if (pending != null) return pending!;
    return AnimeDetailBundle(
      subject: subject,
      episodes: episodes,
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }
}

AnimeEpisode _episode(int number, {int? season, int? local}) => AnimeEpisode(
  id: number,
  subjectId: _subject.id,
  number: number,
  seasonNumber: season,
  seasonEpisodeNumber: local,
  title: '同行之人',
  airdate: null,
  duration: '24:00',
  description: '',
);

const _subject = AnimeSubject(
  id: 101,
  title: '同行',
  originalTitle: '同行',
  summary: '相遇在旅途的第一天。',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  ratingScore: 8.6,
  ratingTotal: 165,
  categories: [AnimeCategory(name: '动画')],
  tags: [AnimeTag(name: '音乐', count: 100)],
  totalEpisodes: 24,
);
