import 'dart:io';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/download_locations.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Store implements EnumerableStore, BatchStore {
  final data = <String, Object?>{};
  bool fail = false;
  @override
  Object? get(String key) => data[key];
  @override
  Iterable<String> get keys => data.keys;
  @override
  Future<void> put(String key, Object? value) async => data[key] = value;
  @override
  Future<void> putAll(Map<String, Object?> values) async {
    if (fail) throw const FileSystemException('busy');
    data.addAll(values);
  }
}

MediaDownloadTask _task(int ep, String path, int bytes, {bool paused = false}) {
  final subject = AnimeSubject.fromJson({
    'id': 3,
    'title': '测试',
    'source': 'bangumi',
  });
  final now = DateTime.utc(2026, 12, 30);
  return MediaDownloadTask(
    id: 'test-$ep',
    subject: subject,
    episode: AnimeEpisode(
      id: ep,
      subjectId: 3,
      number: ep,
      title: '',
      airdate: null,
      duration: '23:00',
      description: '',
    ),
    createdAt: now,
    updatedAt: now,
    status: paused
        ? MediaDownloadTaskStatus.paused
        : MediaDownloadTaskStatus.completed,
    localPath: paused ? null : path,
    temporaryPath: paused ? path : null,
    downloadedBytes: bytes,
    totalBytes: bytes,
  ).withScopedId();
}

void main() {
  late Directory root, original, destination;
  late File mp4, master, partial, segment;
  late MediaDownloadService service;
  late DownloadController controller;
  late _Store store;
  late IoMediaDownloadBackend backend;
  late int space;
  void Function(DownloadSnapshot)? onPublish;

  Future<void> load() async {
    backend = IoMediaDownloadBackend(
      directoryProvider: () async => original,
      availableBytesProvider: (_) async => space,
      clientFactory: () => MockClient(
        (_) async => http.Response.bytes(
          [1, 2, 3, 4],
          200,
          headers: {'content-type': 'video/mp4'},
        ),
      ),
    );
    service = MediaDownloadService(backend: backend);
    controller = DownloadController(
      storage: store,
      service: service,
      resolveLines: (_, _) async => [],
      publishSnapshot: (snapshot) => onPublish?.call(snapshot),
    );
    await controller.loadForAccount(accountId: 'one', contextVersion: 1);
  }

  setUp(() async {
    onPublish = null;
    store = _Store();
    space = 1024 * 1024 * 1024;
    root = await Directory.systemTemp.createTemp('zeluna-folder-');
    original = await Directory.fromUri(root.uri.resolve('old')).create();
    destination = await Directory.fromUri(
      root.uri.resolve(Uri.encodeComponent('本地 视频 #1')),
    ).create();
    mp4 = await File.fromUri(
      original.uri.resolve('one.mp4'),
    ).writeAsBytes([1, 2, 3, 4]);
    partial = await File.fromUri(
      original.uri.resolve('next.part'),
    ).writeAsBytes([6, 7]);
    master = File.fromUri(original.uri.resolve('第二 集.hls/index.m3u8'));
    segment = File.fromUri(
      master.uri.resolve('video/segments/segment_000000.ts'),
    );
    await segment.parent.create(recursive: true);
    await segment.writeAsBytes([7, 8, 9]);
    await master.writeAsString('video/index.m3u8\n');
    final track = await File.fromUri(
      master.uri.resolve('video/index.m3u8'),
    ).writeAsString('segments/segment_000000.ts\n');
    await store.put(AccountController.libraryKeyFor('one', 'offlineTasks'), [
      _task(1, mp4.path, 4).toJson(),
      _task(
        2,
        master.path,
        await track.length() + await master.length() + 3,
      ).toJson(),
      _task(3, partial.path, 2, paused: true).toJson(),
    ]);
    await load();
  });
  tearDown(() async {
    controller.dispose();
    service.dispose();
    await root.delete(recursive: true);
  });

  Future<DownloadLocationResult> change(
    DownloadLocationPlan plan, {
    bool move = true,
  }) => controller.changeDownloadLocation(
    plan,
    migrate: move,
    onProgress: (_, _) {},
  );

  test(
    'legacy HLS root with duplicate separators resolves to the same file',
    () async {
      controller.dispose();
      service.dispose();
      final alias = master.path.replaceFirst(
        original.path,
        '${original.path}${Platform.pathSeparator}',
      );
      await store.put(AccountController.libraryKeyFor('one', 'offlineTasks'), [
        _task(2, alias, 0).toJson(),
      ]);
      await load();
      expect(
        (await change(
          await controller.planDownloadLocation(destination.path),
        )).moved,
        1,
      );
      expect(
        await File(controller.snapshot.tasks.single.localPath!).exists(),
        isTrue,
      );
    },
  );

  test(
    'copy and verify both formats, preserve partial, reload and restore default',
    () async {
      final plan = await controller.planDownloadLocation(destination.path);
      expect(plan.count, 2);
      expect(
        await Directory(plan.target).exists(),
        isFalse,
        reason: 'planning must not write',
      );
      bool? sourceStillCounted;
      onPublish = (snapshot) {
        if (snapshot.tasks.first.localPath != mp4.path) {
          sourceStillCounted = mp4.existsSync() || master.parent.existsSync();
        }
      };
      final result = await change(plan);
      onPublish = null;
      expect(sourceStillCounted, isFalse);
      expect(result, (moved: 2, retained: 0));
      expect(await mp4.exists(), false);
      expect(await master.parent.exists(), false);
      expect(await partial.readAsBytes(), [6, 7]);
      expect(
        (await backend.locations.forTransfer(partial.path, null)).path,
        original.path,
      );
      expect(
        (await backend.locations.forTransfer(null, null)).path,
        plan.target,
      );
      final files = controller.snapshot.tasks;
      expect(files[2].temporaryPath, partial.path);
      expect(await File(files.first.localPath!).readAsBytes(), [1, 2, 3, 4]);
      final local = File(files[1].localPath!);
      expect(
        await File.fromUri(
          local.uri.resolve('video/segments/segment_000000.ts'),
        ).readAsBytes(),
        [7, 8, 9],
      );
      expect((await controller.storageSnapshot()).orphanedPaths, isEmpty);
      controller.dispose();
      service.dispose();
      await load();
      expect((await controller.downloadLocation())!.path, plan.target);
      expect(
        controller.snapshot.tasks.take(2).every((e) => e.isPlayable),
        isTrue,
      );
      await change(await controller.planDownloadLocation(null));
      expect((await controller.downloadLocation())!.path, original.path);
      expect(await segment.readAsBytes(), [7, 8, 9]);
      expect(await mp4.readAsBytes(), [1, 2, 3, 4]);
      expect(await local.parent.exists(), isFalse);
    },
  );

  test(
    'new-only keeps both roots playable, then moves old downloads on request',
    () async {
      final plan = await controller.planDownloadLocation(destination.path);
      expect((await change(plan, move: false)).moved, 0);
      expect(controller.snapshot.tasks.first.localPath, mp4.path);
      expect(await service.fileExists(mp4.path), true);
      final next = await service.download(
        taskId: 'new',
        url: 'https://example.org/new.mp4',
        title: 'next',
        headers: {},
        format: 'mp4',
      );
      expect(
        next.outcome,
        MediaDownloadOutcome.completed,
        reason: next.message,
      );
      expect(File(next.path!).parent.path, plan.target);
      await service.deleteFiles([next.path]);
      expect(await File(next.path!).exists(), isFalse);
      final again = await controller.planDownloadLocation(destination.path);
      expect(again.sameLocation, isTrue);
      expect((await change(again)).moved, 2);
      expect(await mp4.exists(), isFalse);
    },
  );

  test(
    'share ownership with a different account without deleting its copy',
    () async {
      await store.put(AccountController.libraryKeyFor('two', 'offlineTasks'), [
        _task(1, mp4.path, 4).toJson(),
      ]);
      final result = await change(
        await controller.planDownloadLocation(destination.path),
      );
      expect(result.retained, 1);
      expect(await mp4.exists(), true);
      expect(controller.snapshot.tasks.first.localPath, isNot(mp4.path));
      expect((await controller.storageSnapshot()).orphanedPaths, isEmpty);
    },
  );

  for (final issue in [
    'no space',
    'commit failed',
    'other files',
    'nested',
    'unexpected package file',
    'bad size',
    'account changed',
    'stale list',
    'interrupted',
  ]) {
    test('abort safely on $issue', () async {
      final plan = await controller.planDownloadLocation(destination.path);
      final other = File.fromUri(
        Directory(plan.target).uri.resolve('other.txt'),
      );
      switch (issue) {
        case 'no space':
          space = 1;
        case 'commit failed':
          store.fail = true;
        case 'other files':
          await other.parent.create();
          await other.writeAsString('mine');
        case 'nested':
          await expectLater(
            controller.planDownloadLocation(master.parent.path),
            throwsA(isA<DownloadLocationError>()),
          );
          return;
        case 'unexpected package file':
          await File.fromUri(
            master.uri.resolve('mine.txt'),
          ).writeAsString('mine');
        case 'bad size':
          await mp4.writeAsBytes([4, 5]);
        case 'account changed':
          await controller.loadForAccount(accountId: 'two', contextVersion: 2);
        case 'stale list':
          await controller.removeDownload(controller.snapshot.tasks.first.id);
      }
      await expectLater(
        controller.changeDownloadLocation(
          plan,
          migrate: true,
          onProgress: (done, total) {
            if (done > 0 && issue == 'interrupted') {
              throw const FileSystemException('interrupted');
            }
          },
        ),
        throwsA(anything),
      );
      expect((await controller.downloadLocation())!.path, original.path);
      if (issue != 'stale list') expect(await mp4.exists(), true);
      expect(await segment.readAsBytes(), [7, 8, 9]);
      if (issue == 'other files') expect(await other.readAsString(), 'mine');
      expect(
        await File.fromUri(
          Directory(plan.target).uri.resolve('one.mp4'),
        ).exists(),
        false,
      );
    });
  }
}
