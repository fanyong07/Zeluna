import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/catalog/catalog_controller.dart'
    show catalogDetailKey;
import 'package:anime/src/catalog/catalog_detail.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/catalog/content_visibility.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

const _capture = String.fromEnvironment('ZELUNA_CATALOG_CAPTURE');
const _boundary = ValueKey('capture');

AnimeSubject _show(int id, {bool movie = false}) => AnimeSubject(
  id: id,
  title: const {1: '星原纪事', 2: '北境来信', 3: '返航日'}[id] ?? '夏夜旅途 $id',
  originalTitle: '',
  summary: '一次短暂的停靠，让两位旅人找到了失散多年的朋友。',
  coverUrl: null,
  bannerUrl: null,
  date: '2025-09-01',
  platform: movie ? '电影' : 'TV',
  language: '日语',
  region: '日本',
  status: '已完结',
  categories: const [AnimeCategory(name: '冒险')],
  tags: const [],
  ratingScore: 8.7,
  totalEpisodes: movie ? 1 : 24,
);

AnimeEpisode _chapter(int id, int season, int number) => AnimeEpisode(
  id: season * 100 + number,
  subjectId: id,
  number: (season - 1) * 12 + number,
  seasonNumber: season,
  seasonEpisodeNumber: number,
  title: '',
  airdate: null,
  duration: '24:00',
  description: '',
);

AnimeDetailBundle _detail(AnimeSubject subject) => AnimeDetailBundle(
  subject: subject,
  episodes: [
    for (final season in [1, 2])
      for (final number in [1, 2, 3]) _chapter(subject.id, season, number),
  ],
  characters: const [],
  staff: const [],
  recommendations: const [],
);

class _Controller extends AnimeController {
  final pending = <int, Completer<AnimeDetailBundle>>{};
  final requests = <PlaySessionRequest>[];
  int version = 1;
  int loads = 0;
  @override
  Future<void> setShowRestrictedContent(bool value) async {
    state = AsyncData(
      state.requireValue.copyWith(showRestrictedContent: value),
    );
  }

  List<MediaDownloadTask> tasks = [];
  LibraryEntry? restored;
  @override
  bool get supportsOfflineDownloads => true;
  @override
  int get accountContextVersion => version;
  @override
  bool isAccountContextCurrent(int value) => version == value;
  @override
  Future<AnimeState> build() async => AnimeState(
    settings: const PlaybackSettings(rememberLine: false),
    homeFeed: AnimeHomeFeed(
      hero: _show(3),
      recent: [_show(4)],
      recommended: [for (int i = 5; i < 29; i++) _show(i)],
      index: const [],
      categories: const [],
      tags: const [],
    ),
    offlineTasks: tasks,
    history: [
      ?restored,
      for (final id in [1, 2])
        LibraryEntry(
          subject: _show(id),
          episode: _chapter(id, 2, 3),
          updatedAt: DateTime.utc(2025),
          positionSeconds: 240 * id,
          durationSeconds: 1440,
        ),
    ],
  );
  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) {
    loads++;
    return pending[subject.id]?.future ?? Future.value(_detail(subject));
  }

  void reorder() {
    final view = state.requireValue;
    state = AsyncData(view.copyWith(history: view.history.reversed.toList()));
  }

  void replaceHero() {
    final view = state.requireValue;
    final feed = view.homeFeed;
    state = AsyncData(
      view.copyWith(
        homeFeed: feed.withPicks([_show(75), ...feed.recommended], const {}),
      ),
    );
  }

  void updateFirstPosition(int seconds) {
    final view = state.requireValue;
    state = AsyncData(
      view.copyWith(
        history: [
          view.history.first.copyWith(positionSeconds: seconds),
          ...view.history.skip(1),
        ],
      ),
    );
  }

  void confirm(AnimeDetailBundle detail) {
    state = AsyncData(
      state.requireValue.copyWith(
        selectedSubjects: {catalogDetailKey(detail.subject): detail},
      ),
    );
  }
}

Future<GoRouter> _pump(
  WidgetTester tester,
  _Controller controller, {
  bool windows = false,
  bool indexed = false,
  bool animations = false,
  Widget home = const CatalogPage(),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = windows
      ? const Size(1366, 820)
      : const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final landing = GoRoute(path: '/', builder: (_, _) => home);
  final router = GoRouter(
    routes: [
      if (indexed)
        StatefulShellRoute.indexedStack(
          builder: (_, _, shell) => shell,
          branches: [
            StatefulShellBranch(routes: [landing]),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/profile',
                  builder: (_, _) => const Scaffold(body: Text('profile')),
                ),
              ],
            ),
          ],
        )
      else
        landing,
      GoRoute(
        path: '/profile/offline',
        builder: (_, _) => const Scaffold(body: Text('downloads')),
      ),
      GoRoute(
        path: '/player',
        builder: (_, state) {
          controller.requests.add(state.extra as PlaySessionRequest);
          return const Scaffold(body: Text('player'));
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => controller)],
      child: RepaintBoundary(
        key: _boundary,
        child: MaterialApp.router(
          debugShowCheckedModeBanner: false,
          theme: AnimeTheme.dark().copyWith(
            platform: windows ? TargetPlatform.windows : TargetPlatform.android,
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(disableAnimations: !animations),
            child: child!,
          ),
          routerConfig: router,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return router;
}

Future<void> _save(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundary),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('$_capture/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
  expect(tester.takeException(), isNull);
}

MediaDownloadTask _saved(
  AnimeSubject show,
  AnimeEpisode episode, {
  bool pending = false,
}) => MediaDownloadTask(
  id: '${episode.id}',
  subject: show,
  episode: episode,
  createdAt: DateTime.utc(2025),
  updatedAt: DateTime.utc(2025),
  localPath: '/test/${episode.id}.mp4',
  status: MediaDownloadTaskStatus.completed,
  verificationPending: pending,
);

_Controller _offline(
  AnimeSubject show, {
  List<MediaDownloadTask> tasks = const [],
}) {
  final controller = _Controller()..tasks = tasks;
  controller.pending[show.id] = Completer<AnimeDetailBundle>()
    ..complete(CatalogOfflineDetail(show));
  return controller;
}

AnimeDetailBundle _confirmed(
  AnimeSubject subject,
  List<AnimeEpisode> episodes,
) => AnimeDetailBundle(
  subject: subject,
  episodes: episodes,
  characters: const [],
  staff: const [],
  recommendations: const [],
);

void main() {
  testWidgets('a retained detail is redacted as soon as the switch closes', (
    tester,
  ) async {
    final c = _Controller();
    final subject = _show(3).copyWith(restrictedContent: true);
    await _pump(tester, c, home: DetailPage(subject: subject));
    expect(find.text('当前内容不可用'), findsOneWidget);
    await c.setShowRestrictedContent(true);
    await tester.pumpAndSettle();
    expect(find.textContaining(subject.title), findsWidgets);
    await c.setShowRestrictedContent(false);
    await tester.pumpAndSettle();
    expect(find.textContaining(subject.title), findsNothing);
    expect(find.text('当前内容不可用'), findsOneWidget);
    expect(c.loads, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restricted detail never requests or draws the original card', (
    tester,
  ) async {
    final c = _Controller();
    final subject = _show(1).copyWith(restrictedContent: true);
    await _pump(tester, c, home: DetailPage(subject: subject));
    expect(c.loads, 0);
    expect(find.textContaining(subject.title), findsNothing);
    expect(find.text('当前内容不可用'), findsOneWidget);
  });

  testWidgets('restricted detail response cannot fall back to a public card', (
    tester,
  ) async {
    final c = _Controller();
    final reply = c.pending[1] = Completer<AnimeDetailBundle>();
    await _pump(tester, c, home: DetailPage(subject: _show(1)));
    reply.completeError(const RestrictedContentException());
    await tester.pumpAndSettle();
    expect(find.textContaining(_show(1).title), findsNothing);
    expect(find.text('当前内容不可用'), findsOneWidget);
    expect(c.requests, isEmpty);
  });

  testWidgets('restricted detail response prevents history offline fallback', (
    tester,
  ) async {
    final c = _Controller();
    final reply = c.pending[1] = Completer<AnimeDetailBundle>();
    await _pump(tester, c);
    await tester.tap(find.text(_show(1).title).hitTestable().first);
    await tester.pump();
    expect(c.loads, 1);
    reply.completeError(const RestrictedContentException());
    await tester.pumpAndSettle();
    expect(c.requests, isEmpty);
    expect(find.text('player'), findsNothing);
  });

  if (_capture.isNotEmpty) {
    setUpAll(() async {
      for (final name in ['NotoSansSC', 'Microsoft YaHei UI']) {
        await (FontLoader(name)
              ..addFont(rootBundle.load('assets/fonts/NotoSansSC-400.ttf'))
              ..addFont(rootBundle.load('assets/fonts/NotoSansSC-600.ttf')))
            .load();
      }
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    });
  }
  for (final windows in [false, true]) {
    final device = windows ? 'windows' : 'phone';
    testWidgets('$device cannot hand a held press to another history row', (
      tester,
    ) async {
      final c = _Controller();
      await _pump(tester, c, windows: windows);
      final queue = windows
          ? find.byKey(const ValueKey('windows-home-queue'))
          : find.byType(CatalogPage);
      Finder row(String title) => find
          .descendant(of: queue, matching: find.text(title))
          .hitTestable()
          .first;
      final finger = await tester.startGesture(tester.getCenter(row('星原纪事')));
      await tester.pump();
      c.reorder();
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(c.loads, 0);
      await tester.tap(row('北境来信'));
      await tester.pumpAndSettle();
      expect(c.requests.single.subject.id, 2);
    });
    testWidgets('$device cannot open a new banner under a held press', (
      tester,
    ) async {
      final c = _Controller();
      await _pump(tester, c, windows: windows, animations: true);
      final button = find.text('查看详情').hitTestable().first;
      final down = await tester.startGesture(tester.getCenter(button));
      await tester.pump();
      c.replaceHero();
      await tester.pumpAndSettle();
      expect(find.text(_show(75).title), findsWidgets);
      await down.up();
      await tester.pumpAndSettle();
      expect(c.loads, 0);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(tester.widget<DetailPage>(find.byType(DetailPage)).subject.id, 75);
    });
    if (_capture.isNotEmpty) {
      testWidgets('capture $device home', (tester) async {
        await _pump(tester, _Controller(), windows: windows);
        await _save(tester, '$device-home');
        tester.view.physicalSize = windows
            ? const Size(430, 340)
            : const Size(320, 640);
        await tester.pumpAndSettle();
        await _save(tester, '$device-home-small');
      });
      testWidgets('capture $device episodes', (tester) async {
        await _pump(
          tester,
          _Controller(),
          windows: windows,
          home: DetailPage(subject: _show(1)),
        );
        await _save(tester, '$device-detail');
        await tester.tap(find.widgetWithText(Tab, '选集'));
        await tester.pumpAndSettle();
        await _save(tester, '$device-episodes');
      });
    }
    if (_capture.isNotEmpty) {
      testWidgets('capture $device offline detail', (tester) async {
        final show = _show(5);
        final c = _offline(show, tasks: [_saved(show, _chapter(5, 2, 3))]);
        await _pump(
          tester,
          c,
          windows: windows,
          home: DetailPage(subject: show),
        );
        await _save(tester, '$device-offline');
        await tester.tap(find.widgetWithText(Tab, '选集'));
        await tester.pumpAndSettle();
        await _save(tester, '$device-offline-episodes');
      });
    }
    testWidgets(
      '$device offline numbers cannot open or queue invented identities',
      (tester) async {
        final show = _show(5);
        final c = _offline(show);
        await _pump(
          tester,
          c,
          windows: windows,
          home: DetailPage(subject: show),
        );
        expect(find.textContaining('临时编号'), findsWidgets);
        expect(find.text('立即播放'), findsNothing);
        await tester.tap(find.widgetWithText(Tab, '选集'));
        await tester.pumpAndSettle();
        expect(find.text('批量缓存'), findsNothing);
        expect(find.text('第1集'), findsOneWidget);
        await tester.tap(find.text('第1集'));
        await tester.pumpAndSettle();
        expect(c.loads, 2);
        expect(c.requests, isEmpty);
        expect(find.text('重新加载'), findsOneWidget);
      },
    );
    testWidgets(
      '$device offline local episode preserves the downloaded season and line',
      (tester) async {
        final show = _show(5);
        final c = _offline(
          show,
          tasks: [
            _saved(_show(6), _chapter(6, 1, 3)),
            _saved(show, _chapter(5, 1, 3), pending: true),
            _saved(show, _chapter(5, 2, 3)),
          ],
        );
        await _pump(
          tester,
          c,
          windows: windows,
          home: DetailPage(subject: show),
        );
        await tester.tap(find.widgetWithText(Tab, '选集'));
        await tester.pumpAndSettle();
        expect(find.textContaining('第1季'), findsNothing);
        await tester.tap(find.textContaining('第2季').hitTestable().first);
        await tester.pumpAndSettle();
        expect(c.loads, 1);
        final request = c.requests.single;
        expect(request.episode, same(c.tasks.last.episode));
        expect(request.episodes.single, same(request.episode));
        expect(request.offlineOnly, isTrue);
        expect(request.initialLine?.id, 'offline:203');
      },
    );
    testWidgets('$device detail, selected row and manual season filter agree', (
      tester,
    ) async {
      final c = _Controller();
      await _pump(
        tester,
        c,
        windows: windows,
        home: DetailPage(subject: _show(1)),
      );
      expect(find.text('继续第 2 季 · 第 3 集'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      final prefix = windows ? 'windowsEpisode' : 'episode';
      Finder row(int index) => find.byKey(ValueKey('$prefix-$index'));
      Finder selected(int index) => find.descendant(
        of: row(index),
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected == true,
        ),
      );
      expect(selected(0), findsNothing);
      expect(selected(5), findsOneWidget);
      expect(find.text('第2季 · 第3集'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, '第 1 季'));
      await tester.pumpAndSettle();
      expect(row(5), findsNothing);
      // Late detail publication and a visit to another tab must not reset
      // the user's filter to all seasons or change the selected episode.
      c.confirm(_detail(_show(1)));
      await tester.pumpAndSettle();
      expect(row(5), findsNothing);
      await tester.tap(find.widgetWithText(Tab, '推荐'));
      await tester.pumpAndSettle();
      expect(find.text('暂无相关推荐'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '第 1 季'))
            .selected,
        isTrue,
      );
      expect(row(5), findsNothing);
      await tester.tap(row(2));
      await tester.pumpAndSettle();
      final request = c.requests.single;
      expect(request.episode.id, 103);
      expect(request.resumePosition, Duration.zero);
      expect(request.episodes, hasLength(6));
    });
    testWidgets(
      '$device home resumes a precise season and position in one tap',
      (tester) async {
        final c = _Controller();
        await _pump(tester, c, windows: windows);
        final card = find.text('北境来信').hitTestable();
        expect(card, findsOneWidget);
        await tester.tap(card);
        await tester.pumpAndSettle();
        final opening = c.requests.single;
        expect(opening.subject.id, 2);
        expect(opening.episode.id, 203);
        expect(opening.episode.seasonNumber, 2);
        expect(opening.episode.displayNumber, 3);
        expect(opening.resumePosition, const Duration(seconds: 480));
      },
    );
  }
  testWidgets(
    'offline movie opens management instead of downloading a guessed episode',
    (tester) async {
      final show = _show(5, movie: true);
      final c = _offline(
        show,
        tasks: [_saved(show, _chapter(5, 1, 1), pending: true)],
      );
      await _pump(tester, c, home: DetailPage(subject: show));
      expect(find.text('立即播放'), findsNothing);
      await tester.tap(find.text('本地下载'));
      await tester.pumpAndSettle();
      expect(find.text('downloads'), findsOneWidget);
      expect(c.requests, isEmpty);
    },
  );
  for (final fromHome in [true, false]) {
    testWidgets(
      'offline resume prefers the precise verified file fromHome=$fromHome',
      (tester) async {
        final show = _show(1);
        final c = _offline(
          show,
          tasks: [
            _saved(_show(6), _chapter(6, 2, 3)),
            _saved(show, _chapter(1, 1, 3)),
            _saved(show, _chapter(1, 2, 3), pending: true),
            _saved(show, _chapter(1, 2, 3)),
          ],
        );
        await _pump(
          tester,
          c,
          home: fromHome ? const CatalogPage() : DetailPage(subject: show),
        );
        await tester.tap(
          find.text(fromHome ? '星原纪事' : '继续第 2 季 · 第 3 集').hitTestable().first,
        );
        await tester.pumpAndSettle();
        final request = c.requests.single;
        expect(request.offlineOnly, isTrue);
        expect(request.initialLine?.id, 'offline:203');
        expect(request.episode, same(c.tasks.last.episode));
        expect(request.episodes.single, same(request.episode));
        expect(request.resumePosition, const Duration(minutes: 4));
      },
    );
  }
  testWidgets(
    'offline recovery surfaces a failed confirmation and allows retry',
    (tester) async {
      final show = _show(5);
      final c = _offline(show);
      await _pump(tester, c, home: DetailPage(subject: show));
      await tester.tap(find.text('选择集数'));
      await tester.pumpAndSettle();
      final failed = c.pending[5] = Completer<AnimeDetailBundle>();
      await tester.tap(find.text('第1集'));
      await tester.pump();
      failed.completeError(const FormatException());
      await tester.pumpAndSettle();
      expect(c.requests, isEmpty);
      expect(find.textContaining('信息有误'), findsOneWidget);
      c.pending[5] = Completer<AnimeDetailBundle>()..complete(_detail(show));
      await tester.tap(find.text('重新加载'));
      await tester.pumpAndSettle();
      expect(find.text('第2季 · 第3集'), findsOneWidget);
    },
  );
  for (final trusted in [false, true]) {
    testWidgets(
      'offline recovery checks old placeholder evidence beyond a numeric collision trusted=$trusted',
      (tester) async {
        final show = _show(5);
        final placeholder = CatalogOfflineDetail(show).episodes.first;
        final row = trusted
            ? AnimeEpisode.fromJson({
                ...placeholder.toJson(),
                'stableKey': 'bangumi:5:episode:5001',
              })
            : placeholder;
        final entry = LibraryEntry(
          subject: show,
          episode: row,
          updatedAt: DateTime.utc(2025),
          positionSeconds: 240,
          durationSeconds: 1440,
        );
        final c = _offline(show)
          ..restored = LibraryEntry.fromJson(entry.toJson());
        await _pump(tester, c);
        await tester.tap(find.text(show.title).hitTestable().first);
        await tester.pumpAndSettle();
        if (trusted) {
          expect(c.requests.single.episode.id, 5001);
          expect(c.requests.single.resumePosition, const Duration(minutes: 4));
        } else {
          expect(c.requests, isEmpty);
          expect(find.byType(DetailPage), findsOneWidget);
          expect(find.text('选择集数'), findsOneWidget);
          expect(find.text('继续第 1 集'), findsNothing);
        }
      },
    );
  }
  testWidgets(
    'offline detail never borrows a conflicting work with the same numeric id',
    (tester) async {
      final show = _show(5).copyWith(stableKey: 'work:current');
      final other = show.copyWith(stableKey: 'work:other');
      final c = _offline(show, tasks: [_saved(other, _chapter(5, 2, 3))])
        ..restored = LibraryEntry(
          subject: other,
          episode: _chapter(5, 2, 3),
          updatedAt: DateTime.utc(2025),
        );
      await _pump(tester, c, home: DetailPage(subject: show));
      expect(find.text('选择集数'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      expect(find.text('已下载'), findsNothing);
      expect(find.textContaining('第2季'), findsNothing);
      expect(c.requests, isEmpty);
    },
  );
  testWidgets('offline detail can still resume an exact saved season', (
    tester,
  ) async {
    final show = _show(1);
    final c = _offline(show);
    await _pump(tester, c, home: DetailPage(subject: show));
    await tester.tap(find.text('继续第 2 季 · 第 3 集'));
    await tester.pumpAndSettle();
    final request = c.requests.single;
    expect(request.episode.id, 203);
    expect(request.resumePosition, const Duration(minutes: 4));
    expect(request.episodes.single, same(request.episode));
  });
  testWidgets(
    'offline local selection resolves only a confirmed split-part number',
    (tester) async {
      final show = _show(5);
      final c = _offline(show);
      await _pump(tester, c, home: DetailPage(subject: show));
      final exact = AnimeEpisode(
        id: 512351,
        subjectId: 5,
        number: 39,
        seasonEpisodeNumber: 1,
        title: '',
        airdate: null,
        duration: '',
        description: '',
      );
      c.pending[5] = Completer<AnimeDetailBundle>()
        ..complete(_confirmed(show, [exact]));
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第1集'));
      await tester.pumpAndSettle();
      expect(c.requests.single.episode, same(exact));
      expect(c.requests.single.resumePosition, Duration.zero);
    },
  );
  testWidgets('offline picker keeps only the last choice while confirming', (
    tester,
  ) async {
    final show = _show(5);
    final c = _offline(show);
    final router = await _pump(tester, c, home: DetailPage(subject: show));
    await tester.tap(find.text('选择集数'));
    await tester.pumpAndSettle();
    final first = c.pending[5] = Completer<AnimeDetailBundle>();
    await tester.tap(find.text('第1集'));
    await tester.pump();
    final second = c.pending[5] = Completer<AnimeDetailBundle>();
    await tester.tap(find.text('第2集'));
    await tester.pump();
    final rows = _confirmed(show, [_chapter(5, 1, 1), _chapter(5, 1, 2)]);
    second.complete(rows);
    await tester.pumpAndSettle();
    expect(c.requests.single.episode.id, 102);
    expect(c.requests.single.episodes, hasLength(2));
    router.pop();
    await tester.pumpAndSettle();
    first.complete(rows);
    await tester.pumpAndSettle();
    expect(c.requests, hasLength(1));
  });
  testWidgets('offline picker can switch to a verified file while confirming', (
    tester,
  ) async {
    final show = _show(5);
    final c = _offline(show, tasks: [_saved(show, _chapter(5, 2, 3))]);
    final router = await _pump(tester, c, home: DetailPage(subject: show));
    await tester.tap(find.text('选择集数'));
    await tester.pumpAndSettle();
    final reply = c.pending[5] = Completer<AnimeDetailBundle>();
    await tester.tap(find.text('第1集'));
    await tester.pump();
    await tester.tap(find.textContaining('第2季').hitTestable().first);
    await tester.pumpAndSettle();
    expect(c.requests.single.episode.id, 203);
    expect(c.requests.single.offlineOnly, isTrue);
    router.pop();
    await tester.pumpAndSettle();
    reply.complete(_confirmed(show, [_chapter(5, 1, 1)]));
    await tester.pumpAndSettle();
    expect(c.requests, hasLength(1));
  });
  for (final scenario in ['overlap', 'missing', 'account', 'foreign', 'left']) {
    testWidgets('offline confirmation rejects $scenario', (tester) async {
      final show = _show(5);
      final c = _offline(show);
      await _pump(tester, c, home: DetailPage(subject: show));
      final reply = c.pending[5] = Completer<AnimeDetailBundle>();
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第1集'));
      await tester.pump();
      if (scenario == 'account') c.version++;
      if (scenario == 'left') await tester.pumpWidget(const SizedBox());
      reply.complete(switch (scenario) {
        'overlap' => _detail(show),
        'missing' => _confirmed(show, [_chapter(5, 1, 2)]),
        'foreign' => _confirmed(_show(6), [_chapter(6, 1, 1)]),
        _ => _confirmed(show, [_chapter(5, 1, 1)]),
      });
      await tester.pumpAndSettle();
      expect(c.requests, isEmpty);
    });
  }
  testWidgets('a released tap still owns its work after a history reorder', (
    tester,
  ) async {
    final c = _Controller();
    final pending = c.pending[1] = Completer<AnimeDetailBundle>();
    await _pump(tester, c);
    await tester.tap(find.text('星原纪事').hitTestable().first);
    await tester.pump();
    c.reorder();
    await tester.pump();
    pending.complete(_detail(_show(1)));
    await tester.pumpAndSettle();
    expect(c.requests.single.subject.id, 1);
  });

  testWidgets('a newer position is actionable during an older lookup', (
    tester,
  ) async {
    final c = _Controller();
    final pending = c.pending[1] = Completer<AnimeDetailBundle>();
    await _pump(tester, c);
    final title = find.text('星原纪事').hitTestable().first;
    await tester.tap(title);
    await tester.pump();
    await tester.tap(title);
    await tester.pump();
    expect(c.loads, 1);
    c.updateFirstPosition(475);
    await tester.pump();
    await tester.tap(title);
    pending.complete(_detail(_show(1)));
    await tester.pumpAndSettle();
    expect(c.requests.single.resumePosition, const Duration(seconds: 475));
  });

  for (final details in [false, true]) {
    testWidgets(
      'a press from an old account cannot start a lookup (details=$details)',
      (tester) async {
        final c = _Controller();
        await _pump(tester, c);
        final target = details
            ? find.byTooltip('作品详情与选集').first
            : find.text('星原纪事').hitTestable().first;
        final finger = await tester.startGesture(tester.getCenter(target));
        await tester.pump();
        c.version++;
        await finger.up();
        await tester.pumpAndSettle();
        expect(c.loads, 0);
        expect(c.requests, isEmpty);
      },
    );
  }

  testWidgets('a held provisional number cannot open its replacement', (
    tester,
  ) async {
    final show = _show(5);
    final c = _offline(show);
    await _pump(tester, c, home: DetailPage(subject: show));
    await tester.tap(find.widgetWithText(Tab, '选集'));
    await tester.pumpAndSettle();
    final finger = await tester.startGesture(
      tester.getCenter(find.text('第1集')),
    );
    await tester.pump();
    c.confirm(_confirmed(show, [_chapter(5, 1, 2)]));
    await tester.pump();
    await finger.up();
    await tester.pumpAndSettle();
    expect(c.requests, isEmpty);
    await tester.tap(find.text('第1季 · 第2集'));
    await tester.pumpAndSettle();
    expect(c.requests.single.episode.id, 102);
  });

  for (final picker in [false, true]) {
    testWidgets('leaving a retained branch revokes playback (picker=$picker)', (
      tester,
    ) async {
      final subject = _show(picker ? 5 : 1);
      final c = picker ? _offline(subject) : _Controller();
      final router = await _pump(
        tester,
        c,
        indexed: true,
        home: picker ? DetailPage(subject: subject) : const CatalogPage(),
      );
      if (picker) {
        await tester.tap(find.widgetWithText(Tab, '选集'));
        await tester.pumpAndSettle();
      }
      final reply = c.pending[subject.id] = Completer<AnimeDetailBundle>();
      final target = find
          .text(picker ? '第1集' : subject.title)
          .hitTestable()
          .first;
      await tester.tap(target);
      await tester.pump();
      expect(c.loads, picker ? 2 : 1);
      router.go('/profile');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      router.go('/');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(target, findsOneWidget);
      if (!picker) {
        c.pending.remove(subject.id);
        await tester.tap(target);
        await tester.pumpAndSettle();
        expect(c.requests.single.episode.id, 203);
        router.pop();
        await tester.pumpAndSettle();
      }
      reply.complete(_confirmed(subject, [_chapter(subject.id, 1, 1)]));
      await tester.pumpAndSettle();
      expect(c.requests, hasLength(picker ? 0 : 1));
    });
  }

  testWidgets('a phone queue accepts A then B then A while both are loading', (
    tester,
  ) async {
    final c = _Controller();
    final first = c.pending[1] = Completer<AnimeDetailBundle>();
    final second = c.pending[2] = Completer<AnimeDetailBundle>();
    await _pump(tester, c);
    for (final title in ['星原纪事', '北境来信', '星原纪事']) {
      await tester.tap(find.text(title).hitTestable());
      await tester.pump();
    }
    second.complete(_detail(_show(2)));
    await tester.pump();
    expect(c.requests, isEmpty);
    first.complete(_detail(_show(1)));
    await tester.pumpAndSettle();
    expect(c.requests.single.subject.id, 1);
    expect(c.requests.single.episode.id, 203);
  });

  testWidgets('opening details cancels a pending resume even after back', (
    tester,
  ) async {
    final c = _Controller();
    final pending = c.pending[2] = Completer<AnimeDetailBundle>();
    await _pump(tester, c);
    await tester.tap(find.text('北境来信').hitTestable());
    await tester.pump();
    await tester.tap(find.byTooltip('作品详情与选集').first);
    await tester.pumpAndSettle();
    expect(find.byType(DetailPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(DetailPage))).pop();
    await tester.pumpAndSettle();
    pending.complete(_detail(_show(2)));
    await tester.pumpAndSettle();
    expect(c.requests, isEmpty);
  });

  testWidgets(
    'returning to recommendations can retry the same pending episode',
    (tester) async {
      final c = _Controller();
      final pending = c.pending[1] = Completer<AnimeDetailBundle>();
      await _pump(tester, c);
      await tester.tap(find.text('星原纪事').hitTestable());
      await tester.pump();
      await tester.tap(find.text('最近更新').first);
      await tester.pump();
      await tester.tap(find.text('推荐').first);
      await tester.pump();
      await tester.tap(find.text('星原纪事').hitTestable());
      pending.complete(_detail(_show(1)));
      await tester.pumpAndSettle();
      expect(c.requests.single.episode.id, 203);
    },
  );

  testWidgets('account switch cancels a slow resume', (tester) async {
    final c = _Controller();
    final pending = c.pending[2] = Completer<AnimeDetailBundle>();
    await _pump(tester, c, windows: true);
    await tester.tap(find.text('北境来信'));
    await tester.pump();
    c.version++;
    pending.complete(_detail(_show(2)));
    await tester.pumpAndSettle();
    expect(c.loads, 1);
    expect(c.requests, isEmpty);
  });

  testWidgets('missing movie history keeps manual choice available on phone', (
    tester,
  ) async {
    final c = _Controller();
    final movie = _show(1, movie: true);
    c.pending[1] = Completer<AnimeDetailBundle>()
      ..complete(
        AnimeDetailBundle(
          subject: movie,
          episodes: [_chapter(1, 1, 1)],
          characters: const [],
          staff: const [],
          recommendations: const [],
        ),
      );
    await _pump(tester, c, home: DetailPage(subject: movie));
    expect(find.textContaining('请手动选集'), findsWidgets);
    await tester.tap(find.widgetWithText(Tab, '选集'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('episode-0')));
    await tester.pumpAndSettle();
    expect(c.requests.single.episode.id, 101);
    expect(c.requests.single.resumePosition, Duration.zero);
  });

  for (final windows in [false, true]) {
    testWidgets('late movie picker keeps the active tab on Windows=$windows', (
      tester,
    ) async {
      final c = _Controller();
      final movie = _show(1, movie: true);
      final pending = c.pending[1] = Completer<AnimeDetailBundle>();
      await _pump(
        tester,
        c,
        home: DetailPage(subject: movie),
        windows: windows,
      );
      expect(find.widgetWithText(Tab, '选集'), findsNothing);
      await tester.tap(find.widgetWithText(Tab, '角色'));
      await tester.pumpAndSettle();
      expect(find.text('正在加载角色资料…'), findsOneWidget);
      pending.complete(
        AnimeDetailBundle(
          subject: movie,
          episodes: [_chapter(1, 1, 1)],
          characters: const [],
          staff: const [],
          recommendations: const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('请手动选集'), findsWidgets);
      expect(find.widgetWithText(Tab, '选集'), findsOneWidget);
      expect(find.text('暂无角色资料'), findsOneWidget);
      await tester.tap(find.text('立即播放').first);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detailEpisodeGrid')), findsOneWidget);
      expect(c.requests, isEmpty);
    });
  }
  testWidgets(
    'later selection supersedes a slow resume including after return',
    (tester) async {
      final c = _Controller();
      final pending = c.pending[1] = Completer<AnimeDetailBundle>();
      final router = await _pump(tester, c, windows: true);
      final first = find.descendant(
        of: find.byKey(const ValueKey('windows-home-queue')),
        matching: find.text('星原纪事'),
      );
      await tester.tap(first);
      await tester.pump();
      await tester.tap(first);
      await tester.pump();
      await tester.tap(find.text('北境来信'));
      await tester.pumpAndSettle();
      expect(c.loads, 2);
      expect(c.requests.single.subject.id, 2);
      router.pop();
      await tester.pumpAndSettle();
      pending.complete(_detail(_show(1)));
      await tester.pumpAndSettle();
      expect(c.requests, hasLength(1));
      expect(find.byType(CatalogPage), findsOneWidget);
    },
  );
}
