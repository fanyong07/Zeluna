import 'package:anime/src/app/anime_app.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

AnimeSubject _work(
  int id,
  String title, {
  String? key,
  String source = 'bangumi',
}) => AnimeSubject.fromJson({
  'id': id,
  'title': title,
  'source': source,
  'stableKey': key,
});

final _series = _work(77, '星原纪事');

MediaDownloadTask _file(
  int episode, {
  int? season,
  AnimeSubject? work,
  MediaDownloadTaskStatus status = MediaDownloadTaskStatus.completed,
  bool pending = false,
}) {
  final subject = work ?? _series;
  final date = DateTime.utc(2026, 11, 1);
  final id = '${subject.identityKey}-${season ?? 0}-$episode';
  return MediaDownloadTask(
    id: id,
    subject: subject,
    episode: AnimeEpisode(
      id: 100 + episode,
      subjectId: subject.id,
      number: episode,
      seasonNumber: season,
      seasonEpisodeNumber: season == null ? null : episode,
      title: '',
      airdate: null,
      duration: '24:00',
      description: '',
    ),
    createdAt: date,
    updatedAt: date,
    status: status,
    verificationPending: pending,
    totalBytes: 1024,
    downloadedBytes: status == MediaDownloadTaskStatus.completed ? 1024 : 512,
    localPath: status == MediaDownloadTaskStatus.completed
        ? '/example/${subject.id}-${season ?? 0}-$episode.mp4'
        : null,
  );
}

class _Owner extends AnimeController {
  _Owner(this.files);
  final List<MediaDownloadTask> files;
  int version = 1;
  String? paused;
  PlaySessionRequest? request;

  @override
  int get accountContextVersion => version;
  @override
  bool isAccountContextCurrent(int value) => value == version;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: _series,
      recent: const [],
      recommended: const [],
      index: const [],
      categories: const [],
      tags: const [],
    ),
    offlineTasks: files,
  );

  void publish(List<MediaDownloadTask> tasks) {
    state = AsyncData(state.requireValue.copyWith(offlineTasks: tasks));
  }

  @override
  Future<void> pauseDownload(String taskId) async {
    paused = taskId;
  }
}

Future<_Owner> _mount(
  WidgetTester tester,
  List<MediaDownloadTask> tasks, {
  Size size = const Size(1366, 900),
  TargetPlatform platform = TargetPlatform.windows,
  double scale = 1,
  bool profile = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final owner = _Owner(tasks);
  final container = ProviderContainer(
    overrides: [animeControllerProvider.overrideWith(() => owner)],
  );
  addTearDown(container.dispose);
  final router = profile
      ? (container.read(routerProvider)..go('/profile'))
      : GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => const DownloadManagementPage(),
            ),
            GoRoute(
              path: '/player',
              builder: (_, state) {
                owner.request = state.extra as PlaySessionRequest;
                return const Scaffold(body: Text('本地播放'));
              },
            ),
          ],
        );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: AnimeTheme.dark().copyWith(platform: platform),
        routerConfig: router,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return owner;
}

void main() {
  testWidgets(
    'profile preview selects works before truncation and opens the chosen season',
    (tester) async {
      final other = _work(102, '静海');
      await _mount(
        tester,
        [
          _file(2),
          _file(1),
          _file(1, work: other, season: 2),
          _file(2, work: other, season: 2),
        ],
        profile: true,
        size: const Size(1536, 980),
      );
      expect(find.text('星原纪事'), findsOneWidget);
      expect(find.text('静海'), findsOneWidget);
      await tester.tap(find.text('静海'));
      await tester.pumpAndSettle();
      expect(find.text('2 部作品 · 4 个任务'), findsOneWidget);
      expect(find.text('第2季 · 第1集'), findsOneWidget);
      expect(find.text('第1集'), findsNothing);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.byType(ProfilePage), findsOneWidget);
      expect(find.text('静海'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop pairs empty favorites and downloads without the old tools',
    (tester) async {
      await _mount(tester, [], profile: true, size: const Size(1536, 864));
      expect(find.textContaining('还没有追番'), findsNothing);
      expect(find.text('还没有下载任务'), findsNothing);
      expect(find.text('观看概览'), findsNothing);
      expect(find.text('反馈记录'), findsNothing);
      final favorites = find.text('我的收藏').hitTestable();
      final downloads = find.text('本地下载').hitTestable();
      expect(favorites, findsOneWidget);
      expect(downloads, findsOneWidget);
      expect(tester.getTopLeft(favorites).dy, tester.getTopLeft(downloads).dy);
      await tester.tap(favorites);
      await tester.pumpAndSettle();
      expect(find.text('还没有收藏'), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      await tester.tap(downloads);
      await tester.pumpAndSettle();
      expect(find.byType(DownloadManagementPage), findsOneWidget);
      await tester.tap(find.byTooltip('返回'));
      await tester.pumpAndSettle();
      expect(find.text('追番列表').hitTestable(), findsOneWidget);
      expect(find.text('下载管理').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'two completed episodes share one expandable work and keep their own playback',
    (tester) async {
      final two = _file(2);
      final owner = await _mount(tester, [two, _file(1)]);
      expect(find.text('1 部作品 · 2 个任务'), findsOneWidget);
      expect(find.text('星原纪事'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNothing);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放本地文件'), findsNWidgets(2));
      expect(
        tester.getTopLeft(find.text('第1集')).dy,
        lessThan(tester.getTopLeft(find.text('第2集')).dy),
      );
      await tester.tap(find.byTooltip('播放本地文件').last);
      await tester.pumpAndSettle();
      expect(owner.request!.episode.id, two.episode.id);
      expect(owner.request!.initialLine!.url, 'file:///example/77-0-2.mp4');
      expect(owner.request!.offlineOnly, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'season numbers disambiguate two first episodes and a progress update keeps the work open',
    (tester) async {
      final second = _file(
        1,
        season: 2,
        status: MediaDownloadTaskStatus.downloading,
      );
      final first = _file(1, season: 1);
      final owner = await _mount(tester, [second, first]);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('第1季 · 第1集')).dy,
        lessThan(tester.getTopLeft(find.text('第2季 · 第1集')).dy),
      );
      owner.publish([first, second.copyWith(downloadedBytes: 768)]);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        .75,
      );
      await tester.tap(find.byTooltip('暂停'));
      expect(owner.paused, second.id);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(find.text('第2季 · 第1集'), findsNothing);
      expect(find.byTooltip('移除任务'), findsNothing);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除下载文件'));
      await tester.pumpAndSettle();
      expect(find.textContaining('星原纪事 · 第1季 · 第1集'), findsOneWidget);
      await tester.tap(find.text('保留'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'stable work identity groups renamed copies but splits reused numbers and names',
    (tester) async {
      final a = _work(8, '同名作品', key: 'series:otter');
      final b = _work(8, '同名作品', key: 'series:fox');
      final renamed = _work(101, '原片名', key: 'series:otter');
      final owner = await _mount(tester, [
        _file(2, work: a),
        _file(4, work: b),
        _file(1, work: renamed),
      ]);
      expect(find.text('2 部作品 · 3 个任务'), findsOneWidget);
      await tester.tap(find.text('同名作品'));
      await tester.pumpAndSettle();
      expect(find.text('第1集'), findsOneWidget);
      expect(find.text('第2集'), findsOneWidget);
      expect(find.text('同名作品 · 第4集'), findsOneWidget);
      expect(find.text('第4集'), findsNothing);
      owner.publish([
        _file(1, work: _work(8, '同名作品', source: 'tmdb:tv')),
        _file(2, work: _work(8, '同名作品', source: 'bangumi')),
        _file(3, work: _work(8, '同名作品', source: 'tmdb:movie')),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('3 部作品 · 3 个任务'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNWidgets(3));
    },
  );

  testWidgets(
    'a removed episode never leaves a stale file or action in the open work',
    (tester) async {
      final owner = await _mount(tester, [_file(1), _file(2, pending: true)]);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('校验并播放'), findsOneWidget);
      final oldPlay = tester
          .widget<IconButton>(
            find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip == '播放本地文件',
            ),
          )
          .onPressed!;
      owner.publish([_file(2, pending: true)]);
      oldPlay();
      await tester.pumpAndSettle();
      expect(owner.request, isNull);
      expect(find.text('星原纪事 · 第2集'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNothing);
      owner.publish([]);
      await tester.pumpAndSettle();
      expect(find.text('还没有下载任务'), findsOneWidget);
      expect(find.byTooltip('校验并播放'), findsNothing);
    },
  );

  testWidgets(
    'on a short phone the network preference scrolls away and both episodes remain usable',
    (tester) async {
      final owner = await _mount(
        tester,
        [_file(1), _file(2)],
        platform: TargetPlatform.android,
        size: const Size(640, 320),
        scale: 1.5,
      );
      const key = ValueKey('wifiOnlyDownloadSwitch');
      expect(find.byKey(key), findsOneWidget);
      await tester.ensureVisible(find.text('星原纪事'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('收起分集'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('第2集'),
        100,
        scrollable: find
            .ancestor(of: find.text('星原纪事'), matching: find.byType(Scrollable))
            .first,
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byTooltip('播放本地文件').last);
      await tester.pumpAndSettle();
      expect(find.byKey(key).hitTestable(), findsNothing);
      await tester.tap(find.byTooltip('播放本地文件').last);
      await tester.pumpAndSettle();
      expect(owner.request!.episode.id, _file(2).episode.id);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'progress refreshes the live episode without rebuilding the other rows',
    (tester) async {
      final one = _file(1);
      final two = _file(2, status: MediaDownloadTaskStatus.downloading);
      final owner = await _mount(tester, [one, two]);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      final title = tester.widget<Text>(find.text('第1集'));
      owner.publish([one, two.copyWith(downloadedBytes: 880)]);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text('第1集')), same(title));
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        880 / 1024,
      );
      owner.publish([
        one,
        two.copyWith(status: MediaDownloadTaskStatus.paused),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('1 集已暂停'), findsOneWidget);
      expect(find.byTooltip('继续下载'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a phone groups an existing single download as a second episode arrives',
    (tester) async {
      final first = _file(1);
      final second = _file(2);
      final owner = await _mount(
        tester,
        [first],
        platform: TargetPlatform.android,
        size: const Size(390, 844),
        profile: true,
      );
      final page = find
          .ancestor(
            of: find.text('本地下载').first,
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('全部下载 (1 部)'),
        360,
        scrollable: page,
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('播放本地文件'), findsOneWidget);
      owner.publish([second, first]);
      await tester.pumpAndSettle();
      expect(find.text('全部下载 (1 部)'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNothing);
      expect(find.text('2 集 · 已完成'), findsOneWidget);
      await tester.ensureVisible(find.text('2 集 · 已完成'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2 集 · 已完成'));
      await tester.pumpAndSettle();
      expect(find.text('1 部作品 · 2 个任务'), findsOneWidget);
      expect(find.byTooltip('播放本地文件'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a large season builds only visible rows and scrolls to the last episode',
    (tester) async {
      await _mount(tester, [for (var n = 240; n > 0; n--) _file(n)]);
      await tester.tap(find.text('星原纪事'));
      await tester.pumpAndSettle();
      expect(find.text('第1集'), findsOneWidget);
      expect(find.byTooltip('播放本地文件').evaluate().length, lessThan(32));
      expect(find.text('第240集'), findsNothing);
      final scroll = Scrollable.of(tester.element(find.text('第1集'))).position;
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('第240集').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
