import 'dart:async';

import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

void main() {
  testWidgets('download page shows real progress and pause action', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    _DownloadPageController.pausedTaskId = null;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_DownloadPageController.new),
        ],
        child: const MaterialApp(home: DownloadManagementPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('下载管理'), findsOneWidget);
    expect(find.text('全部下载'), findsOneWidget);
    expect(find.text('返回'), findsNothing);
    expect(find.text('正在下载'), findsOneWidget);
    expect(find.textContaining('512.0 KB / 1.0 MB'), findsOneWidget);
    final progress = tester.widgetList<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(progress.any((item) => item.value == 0.5), isTrue);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    expect(_DownloadPageController.pausedTaskId, 'task-1');
  });

  for (final action in ['暂停', '播放本地文件']) {
    testWidgets('rendered $action is ignored after an account switch', (
      tester,
    ) async {
      final controller = _StaleDownloadPageController();
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const DownloadManagementPage()),
          GoRoute(
            path: '/player',
            builder: (_, _) => const Scaffold(body: Text('旧账号文件')),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => controller)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      if (action == '暂停') {
        controller.setTasks([_task]);
        await tester.pumpAndSettle();
      }
      final rendered = tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == action,
            ),
          )
          .onPressed!;
      controller._contextVersion++;
      controller.setTasks([_task.copyWith(localPath: 'other.mp4')]);
      rendered();
      await tester.pumpAndSettle();
      expect(controller.pauseCalls, 0);
      expect(find.text('旧账号文件'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('download task layout stays usable at 320 logical pixels', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_DownloadPageController.new),
        ],
        child: const MaterialApp(home: DownloadManagementPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('下载管理'), findsOneWidget);
    expect(find.byTooltip('暂停'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'download playback defers history until the player reports a first frame',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      _StaleDownloadPageController.historyCalls = 0;

      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => const DownloadManagementPage(),
          ),
          GoRoute(
            path: '/player',
            builder: (context, state) =>
                const Scaffold(body: Center(child: Text('不应打开的播放页'))),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(
              _StaleDownloadPageController.new,
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('播放本地文件'));
      await tester.pumpAndSettle();

      expect(find.text('不应打开的播放页'), findsOneWidget);
      expect(_StaleDownloadPageController.historyCalls, 0);
    },
  );

  for (final result in ['valid', 'missing', 'account changed', 'retry']) {
    testWidgets('pending local playback waits for verification: $result', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = _PendingController();
      PlaySessionRequest? request;
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const DownloadManagementPage()),
          GoRoute(
            path: '/player',
            builder: (_, state) {
              request = state.extra! as PlaySessionRequest;
              return const Scaffold(body: Text('本地播放页面'));
            },
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => controller)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('待校验'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNothing);
      expect(find.byTooltip('删除下载文件'), findsOneWidget);
      final play = find.byTooltip('校验并播放');
      await tester.tap(play);
      await tester.tap(play);
      await tester.pump();
      expect(controller.clicks, 1);
      expect(request, isNull);
      if (result == 'account changed') controller._contextVersion++;
      controller.check.complete(
        result == 'retry'
            ? null
            : controller.pending.copyWith(
                verificationPending: false,
                status: result == 'missing'
                    ? MediaDownloadTaskStatus.missing
                    : MediaDownloadTaskStatus.completed,
                message: '本地文件已不存在，请重新下载',
              ),
      );
      await tester.pumpAndSettle();
      if (result == 'valid') {
        expect(request?.offlineOnly, isTrue);
        final current = controller.playbackInventoryScope;
        expect(request?.inventoryScope, current);
        expect(request!.forInventory((current.$1, Object())), same(request));
        expect(request!.forInventory((current.$1 + 1, current.$2)), isNull);
        expect(request?.resumePosition, const Duration(seconds: 38));
        expect(request?.episode.id, _episode.id);
        expect(request?.initialLine?.url, startsWith('file:'));
        router.pop();
        await tester.pumpAndSettle();
        expect(router.canPop(), isFalse);
      } else {
        expect(request, isNull);
        if (result == 'missing') {
          expect(find.text('本地文件已不存在，请重新下载'), findsOneWidget);
        }
        if (result == 'retry') {
          expect(find.text('暂时无法校验本地文件，请稍后重试'), findsOneWidget);
          await tester.tap(play);
          await tester.pumpAndSettle();
          expect(controller.clicks, 2);
        }
      }
      expect(tester.takeException(), isNull);
    });
  }
}

class _PendingController extends _StaleDownloadPageController {
  final pending = _task.copyWith(
    status: MediaDownloadTaskStatus.completed,
    localPath: r'C:\Anime\episode-1.mp4',
    verificationPending: true,
  );
  final check = Completer<MediaDownloadTask?>();
  var clicks = 0;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
    history: [
      LibraryEntry(
        subject: _subject,
        updatedAt: DateTime.utc(2026, 10),
        episode: AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'stableKey': null,
          'id': 102,
          'number': 2,
        }),
        positionSeconds: 70,
        durationSeconds: 1440,
        previousEpisodes: {
          _episode.identityKey(
            subjectKey: _subject.identityKey,
          ): EpisodeCheckpoint(
            38,
            1440,
            EpisodeWatchStage.watching,
            DateTime.utc(2026, 9),
          ),
        },
      ),
    ],
    offlineTasks: [pending],
  );

  @override
  Future<MediaDownloadTask?> verifyForPlayback(MediaDownloadTask task) {
    clicks++;
    return check.future;
  }
}

class _DownloadPageController extends AnimeController {
  static String? pausedTaskId;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
    offlineTasks: [_task],
  );

  @override
  Future<void> pauseDownload(String taskId) async {
    pausedTaskId = taskId;
  }
}

class _StaleDownloadPageController extends AnimeController {
  static int historyCalls = 0;
  int _contextVersion = 1;
  var pauseCalls = 0;

  void setTasks(List<MediaDownloadTask> tasks) {
    state = AsyncData(state.requireValue.copyWith(offlineTasks: tasks));
  }

  @override
  Future<void> pauseDownload(String taskId) async {
    pauseCalls++;
  }

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
    offlineTasks: [
      _task.copyWith(
        status: MediaDownloadTaskStatus.completed,
        localPath: r'C:\Anime\episode-1.mp4',
      ),
    ],
  );

  @override
  int get accountContextVersion => _contextVersion;

  @override
  bool isAccountContextCurrent(int version) => version == _contextVersion;

  @override
  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedAccountContextVersion,
  }) async {
    historyCalls++;
    _contextVersion++;
    return true;
  }
}

final _task = MediaDownloadTask(
  id: 'task-1',
  subject: _subject,
  episode: _episode,
  createdAt: DateTime.utc(2026, 7, 18),
  updatedAt: DateTime.utc(2026, 7, 18),
  status: MediaDownloadTaskStatus.downloading,
  providerName: 'Direct MP4',
  format: 'MP4',
  url: 'https://cdn.example/video.mp4',
  downloadedBytes: 512 * 1024,
  totalBytes: 1024 * 1024,
  message: '正在通过 Direct MP4 下载',
);

const _subject = AnimeSubject(
  id: 1,
  title: '测试动画',
  originalTitle: 'Test Anime',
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
  totalEpisodes: 12,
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
