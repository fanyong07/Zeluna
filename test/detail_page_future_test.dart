import 'dart:async';
import 'dart:convert';

import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final width in [360.0, 1200.0]) {
    testWidgets('stable detail tabs during both requests at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = _SlowDetailController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: DetailPage(subject: _subjectA)),
        ),
      );
      await tester.pump();
      void expectTabs(int index) {
        final bar = tester.widget<TabBar>(find.byType(TabBar));
        expect(bar.tabs.cast<Tab>().map((tab) => tab.text), [
          '简介',
          '选集',
          '角色',
          '职员',
          '推荐',
        ]);
        expect(
          DefaultTabController.of(tester.element(find.byType(TabBar))).index,
          index,
        );
      }

      expectTabs(0);
      await tester.tap(find.widgetWithText(Tab, '角色'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expectTabs(2);
      expect(find.text('正在加载角色资料…'), findsOneWidget);
      controller.ready.complete();
      await tester.pumpAndSettle();
      expectTabs(2);
      expect(find.text('正在加载角色资料…'), findsOneWidget);
      expect(find.text('立即播放'), findsOneWidget);
      controller.publishEnrichedDetail();
      controller.extras.complete();
      await tester.pumpAndSettle();
      expectTabs(2);
      expect(find.text('主角'), findsOneWidget);
      expect(find.text('CV: 测试配音'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, '职员'));
      await tester.pumpAndSettle();
      expectTabs(3);
      expect(find.text('暂无职员资料'), findsOneWidget);
      expect(controller.requestedSubjectIds, [1]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('empty metadata resolves even without a second publication', (
    tester,
  ) async {
    final controller = _SlowDetailController()..ready.complete();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: DetailPage(subject: _subjectA)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(Tab, '推荐'));
    await tester.pumpAndSettle();
    expect(find.text('正在加载相关推荐…'), findsOneWidget);
    controller.extras.complete();
    await tester.pumpAndSettle();
    expect(find.text('暂无相关推荐'), findsOneWidget);
    expect(controller.requestedSubjectIds, [1]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a slow episode request never hides the card synopsis', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = _SlowDetailController();
    final card = _subjectA.copyWith(summary: '从海报打开就能读到的作品介绍');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => controller)],
        child: MaterialApp(home: DetailPage(subject: card)),
      ),
    );
    await tester.pump();
    expect(find.text(card.summary), findsOneWidget);
    expect(find.text('暂无可播放集数'), findsNothing);
    expect(find.text('正在加载选集…'), findsOneWidget);
    await tester.tap(find.text('选集'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('第一集'), findsNothing);
    controller.ready.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('detailEpisodeGrid')), findsOneWidget);
    expect(find.text('立即播放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'pending details show the summary immediately and retry only once before manual retry',
    (tester) async {
      final controller = _PendingDetailController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: DetailPage(subject: _subjectA)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('分集准备中的作品介绍'), findsWidgets);
      expect(find.textContaining('分集资料'), findsWidgets);
      expect(find.text('暂无可播放集数'), findsWidgets);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(controller.calls, 2);
      expect(find.text('分集准备中的作品介绍'), findsWidgets);
      await tester.pump(const Duration(seconds: 25));
      expect(controller.calls, 2);
      await tester.tap(find.text('重新加载'));
      await tester.pumpAndSettle();
      expect(controller.calls, 3);
      expect(find.text('暂无可播放集数'), findsNothing);
      expect(find.text('重新加载'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('leaving a pending detail cancels its automatic retry', (
    tester,
  ) async {
    final controller = _PendingDetailController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: DetailPage(subject: _subjectA)),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
    expect(controller.calls, 1);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets(
      'bad detail disables playback and retries against the same identity on $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        int calls = 0;
        final client = MockClient((request) async {
          expect(request.url.path, endsWith('/subject/bangumi:1'));
          final valid = ++calls > 1;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'stable_id': valid ? 'bangumi:1' : 'bangumi:2',
                'title': valid ? '重新加载的作品' : '错误的作品',
                'episodes': [
                  {'number': 39, 'title': '第三十九集', 'source_episode_id': 77},
                ],
                'detail_complete': true,
              }),
            ),
            200,
          );
        });
        addTearDown(client.close);
        final controller = _RepositoryDetailController(
          ZelunaBackendCatalogRepository(
            baseUrl: 'https://backend.example',
            client: client,
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => controller)],
            child: const MaterialApp(home: DetailPage(subject: _subjectA)),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          controller.requestedSubjectIds,
          isEmpty,
          reason: 'malformed data must not enter the offline fallback',
        );
        expect(find.text('错误的作品'), findsNothing);
        expect(find.text('暂无可播放集数'), findsWidgets);
        expect(find.text('作品或分集信息有误，暂时无法播放。'), findsOneWidget);
        await tester.tap(find.text('重新加载'));
        await tester.pumpAndSettle();
        expect(calls, 2);
        expect(find.text('重新加载的作品'), findsWidgets);
        expect(find.text('暂无可播放集数'), findsNothing);
        expect(find.text('重新加载'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'detail future survives unrelated state rebuilds and refreshes by identity',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final harnessKey = GlobalKey<_DetailHarnessState>();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_DetailController.new),
          ],
          child: MaterialApp(home: _DetailHarness(key: harnessKey)),
        ),
      );
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(DetailPage)),
      );
      final controller =
          container.read(animeControllerProvider.notifier) as _DetailController;
      expect(controller.requestedSubjectIds, [1]);

      final heroBeforeProgress = tester.widget(
        find.byKey(const ValueKey('detailHero')),
      );
      controller.publishDownloadProgress(25);
      await tester.pump();
      controller.publishDownloadProgress(50);
      await tester.pump();
      expect(controller.requestedSubjectIds, [1]);
      expect(
        identical(
          tester.widget(find.byKey(const ValueKey('detailHero'))),
          heroBeforeProgress,
        ),
        isTrue,
        reason: 'download progress must not rebuild the entire detail hero',
      );

      harnessKey.currentState!.show(_sameIdentitySubject);
      await tester.pump();
      expect(controller.requestedSubjectIds, [1]);

      controller.publishEnrichedDetail();
      await tester.pump();
      expect(find.text('补充资料已到达'), findsWidgets);
      expect(controller.requestedSubjectIds, [1]);

      harnessKey.currentState!.show(_subjectB);
      await tester.pumpAndSettle();
      expect(controller.requestedSubjectIds, [1, 2]);
      expect(find.text('第二部动画'), findsWidgets);
    },
  );
}

class _DetailHarness extends StatefulWidget {
  const _DetailHarness({super.key});

  @override
  State<_DetailHarness> createState() => _DetailHarnessState();
}

class _DetailHarnessState extends State<_DetailHarness> {
  AnimeSubject _subject = _subjectA;

  void show(AnimeSubject subject) {
    setState(() => _subject = subject);
  }

  @override
  Widget build(BuildContext context) => DetailPage(subject: _subject);
}

class _SlowDetailController extends _DetailController {
  final ready = Completer<void>();
  final extras = Completer<void>();
  @override
  Future<void>? pendingDetailMetadata(AnimeSubject subject) =>
      extras.isCompleted ? null : extras.future;

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    await ready.future;
    return super.detail(subject);
  }
}

class _PendingDetailController extends _DetailController {
  int calls = 0;
  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    if (++calls > 2) return super.detail(subject);
    return CatalogDetailPending(subject.copyWith(summary: '分集准备中的作品介绍'));
  }
}

class _RepositoryDetailController extends _DetailController {
  _RepositoryDetailController(this.repository);
  final ZelunaBackendCatalogRepository repository;

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async =>
      await repository.detail(subject) ?? await super.detail(subject);
}

class _DetailController extends AnimeController {
  final requestedSubjectIds = <int>[];

  @override
  Future<AnimeState> build() async =>
      AnimeState(homeFeed: BangumiMetadataRepository().fallbackHomeFeed());

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    requestedSubjectIds.add(subject.id);
    return AnimeDetailBundle(
      subject: subject,
      episodes: [
        AnimeEpisode(
          id: subject.id * 100 + 1,
          subjectId: subject.id,
          number: 1,
          title: '第一集',
          airdate: '2026-01-01',
          duration: '24:00',
          description: '',
        ),
      ],
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  void publishEnrichedDetail() {
    final current = state.value!;
    final key = catalogDetailKey(_subjectA);
    state = AsyncData(
      current.copyWith(
        selectedSubjects: {
          key: AnimeDetailBundle(
            subject: _subjectA.copyWith(summary: '补充资料已到达'),
            episodes: const [_episodeA],
            characters: const [
              AnimeCharacter(
                id: 2,
                name: '测试角色',
                relation: '主角',
                cv: '测试配音',
                summary: '',
              ),
            ],
            staff: const [],
            recommendations: const [],
          ),
        },
      ),
    );
  }

  void publishDownloadProgress(int downloadedBytes) {
    final current = state.value!;
    final now = DateTime.utc(2026, 7, 20);
    state = AsyncData(
      current.copyWith(
        offlineTasks: [
          MediaDownloadTask(
            id: 'active-download',
            subject: _subjectA,
            episode: _episodeA,
            createdAt: now,
            updatedAt: now,
            status: MediaDownloadTaskStatus.downloading,
            downloadedBytes: downloadedBytes,
            totalBytes: 100,
          ),
        ],
      ),
    );
  }
}

const _episodeA = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '第一集',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '',
);

const _subjectA = AnimeSubject(
  id: 1,
  title: '第一部动画',
  originalTitle: 'First Anime',
  summary: '简介',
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

const _sameIdentitySubject = AnimeSubject(
  id: 1,
  title: '第一部动画（资料更新）',
  originalTitle: 'First Anime',
  summary: '更新后的简介',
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

const _subjectB = AnimeSubject(
  id: 2,
  title: '第二部动画',
  originalTitle: 'Second Anime',
  summary: '简介',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-04-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);
