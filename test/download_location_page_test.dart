import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/download_locations.dart';
import 'package:anime/src/data/media_download_backend.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _previous = 'D:/影视/旧目录/很长很长的项目文件夹/第 01 集.hls/index.m3u8';
const _selected = 'E:/下载/本机视频/Zeluna Downloads';
const _original = 'C:/Documents/anime_downloads';

class _Memory extends Fake implements EnumerableStore, BatchStore {
  final values = <String, Object?>{};
  @override
  Iterable<String> get keys => values.keys;
  @override
  Object? get(String key) => values[key];
  @override
  Future<void> put(String key, Object? value) async => values[key] = value;
  @override
  Future<void> putAll(Map<String, Object?> values) async =>
      this.values.addAll(values);
}

class _Backend extends Fake
    implements MediaDownloadBackend, ConfigurableDownloads, DownloadLocations {
  _Backend(this.mobile);
  final bool mobile;
  String? revealed;
  int calls = 0;
  bool fail = false;
  int? moved;
  String path = _selected;
  @override
  DownloadLocations get locations => this;
  @override
  void attach(EnumerableStore storage) {}
  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async => const MediaDownloadVerification(
    status: MediaDownloadFileStatus.valid,
    bytes: 345,
  );
  @override
  Future<DownloadLocation> current() async => DownloadLocation(
    path: path,
    defaultPath: _original,
    canBrowse: !mobile,
    canReveal: !mobile,
    storageParents: mobile
        ? ['/storage/0/Android/data/app/files/Download']
        : [],
  );
  @override
  Future<String> target(String? parent) async =>
      parent == null ? _original : '$parent/Zeluna Downloads';
  @override
  Future<void> reveal(String path) async {
    revealed = path;
  }

  @override
  Future<PreparedDownloads> prepare(
    String path,
    List<MediaDownloadTask> tasks, {
    required void Function(int done, int total) onProgress,
  }) async {
    calls++;
    if (fail) throw const DownloadLocationError('空间不足');
    onProgress(0, 345);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    onProgress(345, 345);
    moved = tasks.length;
    this.path = path;
    return PreparedDownloads(
      settings: const {},
      paths: {for (final task in tasks) task.id: '$path/第 01 集.hls/index.m3u8'},
      rollback: () async {},
      retire: (_) async => true,
    );
  }
}

class _Controller extends AnimeController {
  _Controller(this.backend, this.empty);
  final _Backend backend;
  final bool empty;
  late final DownloadController domain;
  @override
  bool get isDownloadDomainReady => true;
  @override
  Future<AnimeState> build() async {
    final subject = AnimeSubject.fromJson({
      'id': 17,
      'title': '测试剧集',
      'source': 'bangumi',
    });
    final now = DateTime.utc(2026);
    final task = MediaDownloadTask(
      id: 'test',
      subject: subject,
      episode: const AnimeEpisode(
        id: 1,
        subjectId: 17,
        number: 1,
        title: '第一集',
        airdate: null,
        duration: '23:00',
        description: '',
      ),
      createdAt: now,
      updatedAt: now,
      status: MediaDownloadTaskStatus.completed,
      localPath: _previous,
      downloadedBytes: 345,
      totalBytes: 345,
    );
    final storage = _Memory();
    await storage.put(AccountController.libraryKeyFor(null, 'offlineTasks'), [
      if (!empty) task.toJson(),
    ]);
    final service = MediaDownloadService(backend: backend);
    domain = DownloadController(
      storage: storage,
      service: service,
      resolveLines: (_, _) async => [],
      publishSnapshot: (snapshot) {
        if (state.hasValue) {
          state = AsyncData(
            state.requireValue.copyWith(offlineTasks: snapshot.tasks),
          );
        }
      },
    );
    ref.onDispose(domain.dispose);
    ref.onDispose(service.dispose);
    await domain.loadForAccount(accountId: null, contextVersion: 1);
    return AnimeState(
      homeFeed: AnimeHomeFeed(
        hero: subject,
        recent: const [],
        recommended: const [],
        index: const [],
        categories: const [],
        tags: const [],
      ),
      offlineTasks: domain.snapshot.tasks,
    );
  }

  @override
  Future<DownloadLocation?> downloadLocation() => domain.downloadLocation();
  @override
  Future<void> revealDownload(String path) => domain.revealDownload(path);
  @override
  Future<DownloadLocationPlan> planDownloadLocation(String? parent) =>
      domain.planDownloadLocation(parent);
  @override
  Future<DownloadLocationResult> changeDownloadLocation(
    DownloadLocationPlan plan, {
    required bool migrate,
    required void Function(int done, int total) onProgress,
  }) => domain.changeDownloadLocation(
    plan,
    migrate: migrate,
    onProgress: onProgress,
  );
  @override
  Future<DownloadStorageSnapshot> downloadStorageSnapshot() async =>
      throw const DownloadLocationError('无存储统计');
}

Future<_Backend> _show(
  WidgetTester tester, {
  bool empty = false,
  bool mobile = false,
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = mobile
      ? const Size(350, 840)
      : const Size(1366, 860);
  addTearDown(tester.view.reset);
  final backend = _Backend(mobile);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        animeControllerProvider.overrideWith(() => _Controller(backend, empty)),
      ],
      child: MaterialApp(
        theme: AnimeTheme.dark().copyWith(
          platform: mobile ? TargetPlatform.android : TargetPlatform.windows,
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const DownloadManagementPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return backend;
}

void main() {
  testWidgets('Windows exposes both current and actual paths, copy and open', (
    tester,
  ) async {
    final backend = await _show(tester);
    expect(find.text(_selected), findsOneWidget);
    await tester.tap(find.byTooltip('打开下载文件夹'));
    await tester.pumpAndSettle();
    expect(backend.revealed, _selected);
    await tester.tap(find.textContaining('文件位置 · '));
    await tester.pumpAndSettle();
    expect(find.text(_previous), findsOneWidget);
    expect(find.text('复制路径'), findsOneWidget);
    expect(find.textContaining('整个 .hls'), findsOneWidget);
    await tester.tap(find.text('打开文件夹'));
    await tester.pumpAndSettle();
    expect(backend.revealed, _previous);
  });
  for (final move in [true, false]) {
    testWidgets(
      'confirmation defaults to migrate, cancel is inert, choose move=$move',
      (tester) async {
        final backend = await _show(tester);
        await tester.tap(find.text('恢复默认'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
          true,
        );
        expect(find.text(_original), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(backend.calls, 0);
        await tester.tap(find.text('恢复默认'));
        await tester.pumpAndSettle();
        if (!move) {
          await tester.tap(find.text('迁移已下载内容'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(move ? '确认迁移' : '确认更改'));
        await tester.pump(const Duration(milliseconds: 10));
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        await tester.pumpAndSettle();
        expect(backend.calls, 1);
        expect(backend.moved, move ? 1 : 0);
        expect(find.text(_original), findsOneWidget);
        expect(
          find.textContaining(move ? '文件位置 · $_original' : '文件位置 · $_previous'),
          findsOneWidget,
        );
      },
    );
  }
  testWidgets(
    'Android narrow and enlarged text support storage selection and recoverable error',
    (tester) async {
      final backend = await _show(tester, mobile: true, scale: 1.45);
      backend.fail = true;
      await tester.tap(find.text('更改位置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('设备存储'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认迁移'));
      await tester.pumpAndSettle();
      expect(find.text('空间不足'), findsOneWidget);
      expect(backend.path, _selected);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('folder control remains available with no offline tasks', (
    tester,
  ) async {
    await _show(tester, empty: true);
    expect(find.text('下载保存位置'), findsOneWidget);
    expect(find.text('还没有下载任务'), findsOneWidget);
    await tester.tap(find.text('恢复默认'));
    await tester.pumpAndSettle();
    expect(find.text('迁移已下载内容'), findsNothing);
    expect(find.text('确认更改'), findsOneWidget);
  });
}
