import 'dart:async';
import 'dart:io';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/data/media_download_backend.dart';
import 'package:anime/src/data/media_download_line_selector.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

void main() {
  if (const bool.fromEnvironment('ZELUNA_RESTORE_BENCH')) {
    test(
      'benchmark restores against Hive and real HLS package files',
      _benchmarkRestore,
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }
  if (const bool.fromEnvironment('ZELUNA_DOWNLOAD_BENCH')) {
    test(
      'benchmark durable download enqueue with Hive',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'zeluna-queue-',
        );
        Hive.init(directory.path);
        addTearDown(() async {
          await Hive.close();
          await directory.delete(recursive: true);
        });
        final episodes = List.generate(
          200,
          (i) => AnimeEpisode(
            id: i + 1,
            subjectId: _subject.id,
            number: i + 1,
            title: '',
            airdate: null,
            duration: '',
            description: '',
          ),
        );
        Future<int> measure(bool batch) async {
          final box = await Hive.openBox<dynamic>('enqueue');
          final service = MediaDownloadService(
            backend: _ControlledDownloadBackend(),
          );
          final gate = Completer<List<PlaybackLine>>();
          final controller = DownloadController(
            storage: HiveDownloadStorage(box),
            service: service,
            resolveLines: (_, _) => gate.future,
            publishSnapshot: (_) {},
          );
          try {
            await controller.loadForAccount(accountId: null, contextVersion: 1);
            final watch = Stopwatch()..start();
            if (batch) {
              await controller.queueOfflineBatch(_subject, episodes);
            } else {
              for (final episode in episodes) {
                await controller.queueOffline(_subject, episode);
              }
            }
            await controller.settleWrites();
            await box.flush();
            watch.stop();
            expect(
              (box.get('offlineTasks') as List),
              hasLength(episodes.length),
            );
            return watch.elapsedMicroseconds;
          } finally {
            controller.dispose();
            gate.complete([]);
            service.dispose();
            await box.deleteFromDisk();
          }
        }

        final single = <int>[];
        final batch = <int>[];
        for (var round = 0; round < 6; round++) {
          for (final useBatch in [round.isEven, round.isOdd]) {
            final elapsed = await measure(useBatch);
            if (round != 0) (useBatch ? batch : single).add(elapsed);
          }
        }
        single.sort();
        batch.sort();
        // ignore: avoid_print
        print(
          'download enqueue, 200 episodes, Hive, microseconds: single=$single batch=$batch median speedup=${single[2] / batch[2]}',
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
  DownloadController makeController(
    _MemoryDownloadStorage storage,
    _ControlledDownloadBackend backend, {
    int slots = 2,
    DownloadSnapshotPublisher? publish,
  }) {
    final service = MediaDownloadService(backend: backend);
    final controller = DownloadController(
      storage: storage,
      service: service,
      maxConcurrentDownloads: slots,
      resolveLines: (_, episode) async => [_lineFor(episode)],
      publishSnapshot: publish ?? (_) {},
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    addTearDown(service.dispose);
    addTearDown(controller.dispose);
    return controller;
  }

  test(
    'a batch is stored once, deduplicated, and starts within the slot cap',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend, slots: 1);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final count = await controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
        _episode,
      ]);
      expect(count, 2);
      expect(await controller.queueOfflineBatch(_subject, [_episode]), 0);
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(backend.calls, hasLength(1));
      expect(storage.tasksFor('account-a'), hasLength(2));
      expect(
        storage.tasksFor('account-a').first['episode']['id'],
        _episode2.id,
      );
      backend.calls.first.completeSuccess('one.mp4');
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.last.completeSuccess('two.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => t.isPlayable),
      );
    },
  );

  test(
    'an anime batch rejects caption ads and another episode before preferring single files',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, episode) async => [
          _lineFor(_episode2),
          _lineFor(episode, captionAdRisk: true),
          _lineFor(episode, hls: true),
        ],
        publishSnapshot: (_) {},
      );
      addTearDown(service.dispose);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(backend.calls.single.request.format, 'HLS');
      backend.calls.single.completeSuccess('correct.hls');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    },
  );

  test(
    'a batch cannot start after its account is replaced mid-commit',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      storage.blockNextWrite();
      final pending = controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
      ]);
      await _waitUntil(() => storage.blockedWriteKey != null);
      final replacement = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      storage.releaseBlockedWrite();
      await expectLater(pending, throwsA(isA<AccountException>()));
      await replacement;
      expect(backend.calls, isEmpty);
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), hasLength(2));
      expect(storage.tasksFor('account-b'), isEmpty);
    },
  );

  test(
    '200 new episodes need one durable enqueue, even if the resolver hangs',
    () async {
      final storage = _MemoryDownloadStorage();
      final service = MediaDownloadService(
        backend: _ControlledDownloadBackend(),
      );
      final gate = Completer<List<PlaybackLine>>();
      var calls = 0;
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) {
          calls++;
          return gate.future;
        },
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        gate.complete([]);
        service.dispose();
      });
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final episodes = List.generate(
        200,
        (i) => AnimeEpisode(
          id: i + 1,
          subjectId: _subject.id,
          number: i + 1,
          title: '',
          airdate: null,
          duration: '',
          description: '',
        ),
      );
      expect(await controller.queueOfflineBatch(_subject, episodes), 200);
      await _flushAsync();
      expect(calls, 2);
      expect(storage.writeKeys, hasLength(1));
      expect(storage.tasksFor('account-a'), hasLength(200));
    },
  );

  test(
    'cleanup accounts for whole HLS packages and all local owners',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      storage.seed('account-a', [
        _task(
          'active',
          MediaDownloadTaskStatus.completed,
          localPath: r'E:\media\show.hls\index.m3u8',
          totalBytes: 1024,
        ),
      ]);
      storage.seed('account-b', [
        _task(
          'other',
          MediaDownloadTaskStatus.paused,
          temporaryPath: 'other.hls.part',
          localPath: 'other.hls/index.m3u8',
        ).copyWith(legacyLocalPaths: ['legacy.mp4']),
      ]);
      storage.values['offlineTasks'] = [
        _task(
          'guest',
          MediaDownloadTaskStatus.completed,
          localPath: 'guest.mp4',
        ).toJson(),
      ];
      backend.existingPaths.add(r'E:\media\show.hls\index.m3u8');
      for (final path in [
        r'E:\media\show.hls',
        'other.hls.part',
        'other.hls',
        'legacy.mp4',
        'guest.mp4',
        'old.part',
        'unowned.mp4',
      ]) {
        backend.storageEntries.add(
          MediaDownloadStorageEntry(
            path: path,
            bytes: 1024,
            modifiedAt: DateTime.utc(2000),
          ),
        );
      }
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final report = await controller.storageSnapshot();
      expect(report.accountBytes, 1024);
      expect(report.byWorkBytes[_subject.identityKey], 1024);
      expect(report.orphanedPaths, ['old.part', 'unowned.mp4']);
      expect(report.expiredTemporaryPaths, ['old.part']);
      expect(backend.deletedPaths, isEmpty);
    },
  );

  test(
    'cleanup rechecks ownership and managed entries after confirmation',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      for (final path in ['taken.mp4', 'old.part', 'not-selected.mp4']) {
        backend.storageEntries.add(
          MediaDownloadStorageEntry(
            path: path,
            bytes: 20,
            modifiedAt: DateTime.utc(2000),
          ),
        );
      }
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final reviewed = (await controller.storageSnapshot()).orphanedPaths.take(
        2,
      );
      storage.seed('account-b', [
        _task(
          'claimed',
          MediaDownloadTaskStatus.completed,
          localPath: 'taken.mp4',
        ),
      ]);
      await controller.deleteConfirmedStorageEntries([
        ...reviewed,
        'unknown.mp4',
      ]);
      expect(backend.deletedPaths, ['old.part']);
    },
  );

  test(
    'fresh controllers never reuse another account’s default output id',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      for (final account in ['account-a', 'account-b']) {
        final controller = makeController(storage, backend);
        await controller.loadForAccount(accountId: account, contextVersion: 1);
        await controller.queueOffline(_subject, _episode);
        await _waitUntil(
          () => backend.calls.length == (account == 'account-a' ? 1 : 2),
        );
        backend.calls.last.completeSuccess('$account.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        controller.dispose();
      }
      expect(
        backend.calls.first.request.taskId,
        isNot(backend.calls.last.request.taskId),
      );
    },
  );

  test(
    'removing and requeueing the same episode ignores the old run',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(_MemoryDownloadStorage(), backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.removeDownload(controller.snapshot.tasks.single.id);
      await controller.queueOffline(_subject, _episode);
      backend.calls.first.completeSuccess('retired.mp4');
      await _flushAsync();
      expect(backend.deletedPaths, contains('retired.mp4'));
      expect(backend.calls, hasLength(2));
      backend.calls.last.completeSuccess('replacement.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      expect(controller.snapshot.tasks.single.localPath, 'replacement.mp4');
    },
  );

  for (final mode in ['replacement', 'resume', 'cancel', 'missing']) {
    test('shared file stays with the other account on $mode', () async {
      const target = r'E:\media\shared.hls\index.m3u8';
      const part = r'E:\media\shared.hls.part';
      final storage = _MemoryDownloadStorage()
        ..seed('a', [
          _task(
            'local',
            mode == 'missing'
                ? MediaDownloadTaskStatus.missing
                : MediaDownloadTaskStatus.paused,
            temporaryPath: part,
            localPath: target,
          ).copyWith(lineId: mode == 'replacement' ? 'old' : _line.id),
        ])
        ..seed('b', [
          _task(
            'done',
            MediaDownloadTaskStatus.completed,
            localPath: 'e:/MEDIA/SHARED.hls/index.m3u8',
          ),
          _task(
            'pending',
            MediaDownloadTaskStatus.paused,
            temporaryPath: 'e:/MEDIA/SHARED.hls.part',
          ),
        ]);
      final backend = _ControlledDownloadBackend(existingPaths: {part, target});
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      if (mode == 'cancel') {
        await controller.cancelDownload('local');
      } else {
        await controller.resumeDownload('local');
        await _waitUntil(() => backend.calls.isNotEmpty);
        final call = backend.calls.single;
        call.completeSuccess('new.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        expect(call.request.temporaryPath, isNull);
        expect(call.request.targetPath, isNull);
      }
      expect(backend.deletedPaths, isEmpty);
      expect(backend.existingPaths, containsAll([part, target]));
      expect(
        storage.tasksFor('b').first['localPath'],
        'e:/MEDIA/SHARED.hls/index.m3u8',
      );
    });
  }

  test('a late paused result cannot erase a shared final path', () async {
    final storage = _MemoryDownloadStorage()
      ..seed('b', [
        _task(
          'done',
          MediaDownloadTaskStatus.completed,
          localPath: 'shared.mp4',
        ),
      ]);
    final backend = _ControlledDownloadBackend();
    final controller = makeController(storage, backend);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.isNotEmpty);
    await controller.pauseDownload(controller.snapshot.tasks.single.id);
    backend.calls.single.completeSuccess('shared.mp4');
    await _flushAsync();
    expect(backend.deletedPaths, isEmpty);
    expect(backend.existingPaths, contains('shared.mp4'));
  });

  test(
    'removing a duplicate task preserves the other account’s HLS package',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      const manifest = r'E:\media\shared.hls\index.m3u8';
      backend.existingPaths.add(manifest);
      storage.seed('account-a', [
        _task('one', MediaDownloadTaskStatus.completed, localPath: manifest),
      ]);
      storage.seed('account-b', [
        _task(
          'two',
          MediaDownloadTaskStatus.completed,
          localPath: 'e:/media/SHARED.hls/index.m3u8',
        ),
      ]);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.removeDownload(controller.snapshot.tasks.single.id);
      expect(controller.snapshot.tasks, isEmpty);
      expect(backend.deletedPaths, isEmpty);
    },
  );

  test(
    'the same stable episode with a changed numeric id queues only once',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(_MemoryDownloadStorage(), backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.queueOffline(
        _subject,
        AnimeEpisode.fromJson({
          ..._episode.toJson(subjectKey: _subject.identityKey),
          'id': 999,
        }),
      );
      backend.calls.first.completeSuccess('only.mp4');
      await _flushAsync();
      expect(controller.snapshot.tasks, hasLength(1));
    },
  );

  test(
    'a paused slot waiter can resume before the current transfer ends',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(
        _MemoryDownloadStorage(),
        backend,
        slots: 1,
      );
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.queueOffline(_subject, _episode2);
      final waiting = controller.snapshot.tasks.first.id;
      await controller.pauseDownload(waiting);
      var resumed = false;
      final resume = controller
          .resumeDownload(waiting)
          .then((_) => resumed = true);
      await _flushAsync();
      expect(resumed, isTrue);
      expect(backend.calls, hasLength(1));
      backend.calls.first.completeSuccess('one.mp4');
      await resume;
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.last.completeSuccess('two.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((task) => task.isPlayable),
      );
    },
  );

  test(
    'late old-account result cannot control, publish, or persist over the same task in a new account',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final published = <DownloadSnapshot>[];
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: published.add,
        progressPersistInterval: Duration.zero,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final oldCall = backend.calls.single;

      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 2);
      final newCall = backend.calls.last;

      expect(oldCall.request.taskId, isNot(newCall.request.taskId));
      controller.cancelOwnedDownload('account-a', taskId);
      expect(oldCall.control.reason, MediaDownloadStopReason.cancel);
      expect(newCall.control.reason, isNull);

      oldCall.completeSuccess('old-account-final.mp4');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _waitUntil(
        () => backend.deletedPaths.contains('old-account-final.mp4'),
      );
      expect(controller.accountId, 'account-b');
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.downloading,
      );

      newCall.completeSuccess('new-account-final.mp4');
      await _waitUntil(
        () =>
            controller.snapshot.tasks.single.status ==
            MediaDownloadTaskStatus.completed,
      );
      expect(
        controller.snapshot.tasks.single.localPath,
        'new-account-final.mp4',
      );

      final accountA = storage.tasksFor('account-a');
      final accountB = storage.tasksFor('account-b');
      expect(accountA.single['status'], isNot('completed'));
      expect(accountB.single['localPath'], 'new-account-final.mp4');
      expect(
        published.where(
          (snapshot) => snapshot.tasks.any(
            (task) => task.localPath == 'old-account-final.mp4',
          ),
        ),
        isEmpty,
      );
    },
  );

  test(
    'removing while resolving stays removed after the resolver returns',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final resolver = Completer<List<PlaybackLine>>();
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) => resolver.future,
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        if (!resolver.isCompleted) resolver.complete(const []);
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      final taskId = controller.snapshot.tasks.single.id;
      await controller.removeDownload(taskId);
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), isEmpty);

      resolver.complete(const [_line]);
      await _flushAsync();
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), isEmpty);
      expect(backend.calls, isEmpty);
    },
  );

  test(
    'late completion after pause remains paused and removes orphan output',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final call = backend.calls.single;

      await controller.pauseDownload(taskId);
      expect(call.control.reason, MediaDownloadStopReason.pause);
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );

      call.completeSuccess('late-paused-final.mp4');
      await _waitUntil(
        () => backend.deletedPaths.contains('late-paused-final.mp4'),
      );
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );
      expect(controller.snapshot.tasks.single.localPath, isNull);
    },
  );

  test(
    'late completion after cancel remains cancelled and is cleaned up',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final call = backend.calls.single;

      await controller.cancelDownload(taskId);
      expect(call.control.reason, MediaDownloadStopReason.cancel);
      call.completeSuccess('late-cancelled-final.mp4');
      await _waitUntil(
        () => backend.deletedPaths.contains('late-cancelled-final.mp4'),
      );
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.cancelled,
      );
      expect(controller.snapshot.tasks.single.localPath, isNull);
    },
  );

  test(
    'an in-flight progress write remains bound to its original account',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
        progressPersistInterval: Duration.zero,
      );
      addTearDown(() {
        storage.releaseBlockedWrite();
        for (final call in backend.calls) {
          if (!call.result.isCompleted) {
            call.result.complete(
              const MediaDownloadResult(
                outcome: MediaDownloadOutcome.cancelled,
                message: 'test teardown',
              ),
            );
          }
        }
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      storage.blockNextWrite();
      backend.calls.single.onProgress(
        const MediaDownloadProgress(
          downloadedBytes: 256,
          totalBytes: 1024,
          temporaryPath: 'account-a.part',
          targetPath: '',
        ),
      );
      await _waitUntil(() => storage.blockedWriteKey != null);
      expect(storage.blockedWriteKey, 'account.account-a.offlineTasks');

      final switchFuture = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      await _flushAsync();
      storage.releaseBlockedWrite();
      await switchFuture;

      expect(storage.tasksFor('account-a').single['downloadedBytes'], 256);
      expect(storage.tasksFor('account-b'), isEmpty);
      expect(controller.accountId, 'account-b');
      expect(controller.snapshot.tasks, isEmpty);
      backend.calls.single.completeFailure();
      await _flushAsync();
      expect(backend.deletedPaths, isNot(contains('account-a.part')));
    },
  );

  test(
    'startup recovery normalizes interrupted and missing-file tasks in the account scope',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend(existingPaths: {'partial-ok'});
      final service = MediaDownloadService(backend: backend);
      final now = DateTime.utc(2026, 8, 2, 12);
      storage.seed('account-a', [
        _task('active', MediaDownloadTaskStatus.downloading),
        _task(
          'missing-complete',
          MediaDownloadTaskStatus.completed,
          localPath: 'missing-final.mp4',
        ),
        _task(
          'partial',
          MediaDownloadTaskStatus.paused,
          temporaryPath: 'partial-ok',
          downloadedBytes: 128,
          totalBytes: 1024,
        ),
      ]);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
        now: () => now,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      final snapshot = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 7,
      );
      final byId = {for (final task in snapshot.tasks) task.id: task};
      expect(byId['active']!.status, MediaDownloadTaskStatus.paused);
      expect(byId['active']!.message, contains('上次下载已中断'));
      expect(byId['missing-complete']!.status, MediaDownloadTaskStatus.missing);
      expect(byId['missing-complete']!.localPath, 'missing-final.mp4');
      expect(byId['partial']!.status, MediaDownloadTaskStatus.paused);
      expect(byId['partial']!.temporaryPath, 'partial-ok');
      expect(byId['partial']!.downloadedBytes, 128);
      expect(storage.writeKeys, everyElement('account.account-a.offlineTasks'));
    },
  );

  group('deferred restore', () {
    MediaDownloadTask complete(String path) => _task(
      path,
      MediaDownloadTaskStatus.completed,
      localPath: path,
      downloadedBytes: 123,
      totalBytes: 123,
    );

    Future<DownloadSnapshot> restore(DownloadController controller) =>
        controller.loadForAccount(
          accountId: 'account-a',
          contextVersion: 1,
          deferVerification: true,
        );

    test(
      'reads no files before publication and never requeues pending media',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [
            complete('ready'),
            _task(
              'partial',
              MediaDownloadTaskStatus.downloading,
              temporaryPath: 'episode.part',
              downloadedBytes: 30,
              totalBytes: 123,
            ),
          ]);
        final backend = _ControlledDownloadBackend(existingPaths: {'ready'});
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        final pending = snapshot.tasks.first;
        expect(pending.statusLabel, '待校验');
        expect(pending.isPlayable, isFalse);
        expect(pending.localPlaybackLine, isNull);
        expect(pending.isActive, isFalse);
        expect(snapshot.tasks.last.status, MediaDownloadTaskStatus.paused);
        expect(storage.tasksFor('account-a').first, complete('ready').toJson());
        expect(
          await controller.queueOffline(_subject, _episode),
          contains('校验'),
        );
        await controller.resumeDownload('ready');
        expect(backend.verified, isEmpty);
        expect(backend.existsChecks, isEmpty);
        expect(backend.calls, isEmpty);
        expect(backend.deletedPaths, isEmpty);
        await controller.verifyRestoredDownloads();
        expect(backend.verified, ['ready']);
        expect(backend.existsChecks, ['episode.part']);
        expect(controller.snapshot.tasks.first.localPlaybackLine, isNotNull);
        expect(controller.snapshot.tasks.last.downloadedBytes, 0);
        expect(controller.snapshot.tasks.last.message, contains('临时文件已不存在'));
      },
    );

    for (final cancel in [false, true]) {
      test(
        'partial resume waits for its own check and honors cancellation=$cancel',
        () async {
          final storage = _MemoryDownloadStorage()
            ..seed('account-a', [
              _task(
                'part',
                MediaDownloadTaskStatus.paused,
                temporaryPath: 'saved.part',
                downloadedBytes: 11,
                totalBytes: 77,
              ).copyWith(etag: '"v1"'),
            ]);
          final exists = Completer<bool>();
          final backend = _ControlledDownloadBackend()
            ..exists = (_) => exists.future;
          final controller = makeController(storage, backend);
          await restore(controller);
          final sweep = controller.verifyRestoredDownloads();
          final userIntent = controller.resumeDownload('part');
          await _waitUntil(() => backend.existsChecks.isNotEmpty);
          expect(backend.calls, isEmpty);
          if (cancel) await controller.cancelDownload('part');
          exists.complete(true);
          await Future.wait([sweep, userIntent]);
          expect(backend.existsChecks, ['saved.part']);
          if (cancel) {
            expect(
              controller.snapshot.tasks.single.status,
              MediaDownloadTaskStatus.cancelled,
            );
            expect(backend.calls, isEmpty);
          } else {
            await _waitUntil(() => backend.calls.isNotEmpty);
            expect(backend.calls.single.request.temporaryPath, 'saved.part');
            expect(backend.calls.single.request.etag, '"v1"');
            expect(backend.deletedPaths, isEmpty);
            backend.calls.single.completeSuccess('episode.mp4');
            await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
          }
        },
      );
    }

    test(
      'foreground playback skips the queue and shares in-flight checks',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [
            complete('one'),
            complete('two'),
            complete('three'),
          ]);
        final gate = Completer<MediaDownloadVerification>();
        const valid = MediaDownloadVerification(
          status: MediaDownloadFileStatus.valid,
        );
        final backend = _ControlledDownloadBackend()
          ..verify = (path) =>
              path == 'one' ? gate.future : Future.value(valid);
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        expect(await controller.queueOfflineBatch(_subject, [_episode]), 0);
        final first = controller.verifyRestoredDownloads();
        final another = controller.verifyRestoredDownloads();
        await _waitUntil(() => backend.verified.isNotEmpty);
        expect(backend.verified, ['one']);
        final clicks = await Future.wait([
          controller.verifyForPlayback(snapshot.tasks.last),
          controller.verifyForPlayback(snapshot.tasks.last),
        ]).timeout(const Duration(seconds: 2));
        expect(clicks.first, same(clicks.last));
        expect(clicks.first?.localPlaybackLine, isNotNull);
        expect(backend.verified, ['one', 'three']);
        final playing = controller.verifyForPlayback(snapshot.tasks.first);
        gate.complete(valid);
        expect((await playing)?.isPlayable, isTrue);
        await Future.wait([first, another]);
        expect(backend.verified, ['one', 'three', 'two']);
        expect(storage.writeKeys, isEmpty);
        expect(backend.calls, isEmpty);
      },
    );

    test(
      'a click just before repaint reuses the exact result but never a new generation',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('one')]);
        final backend = _ControlledDownloadBackend(existingPaths: {'one'});
        final controller = makeController(storage, backend);
        final oldTile = (await restore(controller)).tasks.single;
        await controller.verifyRestoredDownloads();
        expect(
          await controller.verifyForPlayback(oldTile),
          same(controller.snapshot.tasks.single),
        );
        expect(backend.verified, ['one']);
        await restore(controller);
        await controller.verifyRestoredDownloads();
        expect(await controller.verifyForPlayback(oldTile), isNull);
        expect(backend.verified, ['one', 'one']);
      },
    );

    test(
      'a failed status write cannot expose missing files or trigger automatic downloads',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('gone')]);
        final backend = _ControlledDownloadBackend();
        final controller = makeController(storage, backend);
        await restore(controller);
        storage.failNextWrite = true;
        await controller.verifyRestoredDownloads();
        expect(
          controller.snapshot.tasks.single.status,
          MediaDownloadTaskStatus.missing,
        );
        expect(storage.tasksFor('account-a').single['status'], 'completed');
        expect((await restore(controller)).tasks.single.isPlayable, isFalse);
        await controller.verifyRestoredDownloads();
        expect(storage.tasksFor('account-a').single['status'], 'missing');
        expect(backend.calls, isEmpty);
      },
    );

    test('batches status updates and persists only durable changes', () async {
      final storage = _MemoryDownloadStorage()
        ..seed('account-a', [
          complete('missing'),
          complete('corrupt'),
          for (var n = 0; n < 100; n++) complete('healthy-$n'),
        ]);
      final backend = _ControlledDownloadBackend()
        ..verify = (path) async => MediaDownloadVerification(
          status: switch (path) {
            'missing' => MediaDownloadFileStatus.missing,
            'corrupt' => MediaDownloadFileStatus.corrupt,
            _ => MediaDownloadFileStatus.valid,
          },
        );
      final updates = <DownloadSnapshot>[];
      final controller = makeController(storage, backend, publish: updates.add);
      await restore(controller);
      expect(updates, isEmpty);
      await controller.verifyRestoredDownloads();
      expect(updates.length, inInclusiveRange(1, 10));
      expect(storage.writeKeys, ['account.account-a.offlineTasks']);
      final tasks = controller.snapshot.tasks;
      expect(tasks.first.status, MediaDownloadTaskStatus.missing);
      expect(tasks[1].status, MediaDownloadTaskStatus.corrupt);
      expect(tasks.first.downloadedBytes, 0);
      expect(tasks[1].totalBytes, 0);
      expect(tasks.where((task) => task.isPlayable), hasLength(100));
      final restarted = await restore(controller);
      expect(restarted.tasks.first.status, MediaDownloadTaskStatus.missing);
      expect(restarted.tasks[1].status, MediaDownloadTaskStatus.corrupt);
      expect(restarted.tasks.last.statusLabel, '待校验');
    });

    for (final action in ['remove', 'reload', 'switch', 'dispose']) {
      test(
        'ignores delayed results after $action even with reused ids',
        () async {
          final storage = _MemoryDownloadStorage()
            ..seed('account-a', [complete('same')])
            ..seed('account-b', [complete('same')]);
          final gate = Completer<MediaDownloadVerification>();
          final backend = _ControlledDownloadBackend()
            ..verify = (_) => gate.future;
          final updates = <DownloadSnapshot>[];
          final controller = makeController(
            storage,
            backend,
            publish: updates.add,
          );
          final pending = (await restore(controller)).tasks.single;
          final sweep = controller.verifyRestoredDownloads();
          final click = controller.verifyForPlayback(pending);
          await _waitUntil(() => backend.verified.isNotEmpty);
          switch (action) {
            case 'remove':
              await controller.removeDownload(pending.id);
            case 'reload':
              await restore(controller);
            case 'switch':
              await controller.loadForAccount(
                accountId: 'account-b',
                contextVersion: 2,
                deferVerification: true,
              );
            case 'dispose':
              controller.dispose();
          }
          final current = controller.snapshot;
          final writes = storage.writeKeys.length;
          final publications = updates.length;
          gate.complete(
            const MediaDownloadVerification(
              status: MediaDownloadFileStatus.corrupt,
            ),
          );
          await sweep;
          expect(await click, isNull);
          expect(controller.snapshot, same(current));
          expect(storage.writeKeys, hasLength(writes));
          expect(updates, hasLength(publications));
          expect(backend.verified, ['same']);
        },
      );
    }

    test(
      'transient I/O failures preserve files, allow retry and do not stop later checks',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('busy'), complete('ok')]);
        const valid = MediaDownloadVerification(
          status: MediaDownloadFileStatus.valid,
        );
        final backend = _ControlledDownloadBackend()
          ..verify = (path) async {
            if (path == 'busy') throw const FileSystemException('busy');
            return valid;
          };
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        await controller.verifyRestoredDownloads();
        expect(controller.snapshot.tasks.first.isPlayable, isFalse);
        expect(controller.snapshot.tasks.last.isPlayable, isTrue);
        backend.verify = (_) async => valid;
        expect(
          (await controller.verifyForPlayback(
            snapshot.tasks.first,
          ))?.isPlayable,
          isTrue,
        );
        expect(backend.verified, ['busy', 'ok', 'busy']);
        expect(storage.writeKeys, isEmpty);
        expect(backend.deletedPaths, isEmpty);
      },
    );
  });

  test(
    'limits concurrent downloads and releases the slot after verification',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, episode) async => [_lineFor(episode)],
        publishSnapshot: (_) {},
        maxConcurrentDownloads: 1,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await controller.queueOffline(_subject, _episode2);
      await _waitUntil(() => backend.calls.length == 1);
      backend.calls.first.completeSuccess('first.mp4');
      await _waitUntil(() => backend.calls.length == 2);
      expect(backend.calls[1].request.url, _line.url);
      backend.calls[1].completeSuccess('second.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every(
          (task) => task.status == MediaDownloadTaskStatus.completed,
        ),
      );
    },
  );

  for (final segmented in [false, true]) {
    test(
      'same-line retry preserves a verifiable checkpoint HLS=$segmented',
      () async {
        final backend = _ControlledDownloadBackend();
        final service = MediaDownloadService(backend: backend);
        final controller = DownloadController(
          storage: _MemoryDownloadStorage(),
          service: service,
          resolveLines: (_, episode) async => [
            _lineFor(episode, hls: segmented),
          ],
          publishSnapshot: (_) {},
          retryBaseDelay: const Duration(milliseconds: 1),
        );
        addTearDown(service.dispose);
        addTearDown(controller.dispose);
        await controller.loadForAccount(
          accountId: 'account-a',
          contextVersion: 1,
        );
        await controller.queueOffline(_subject, _episode);
        await _waitUntil(() => backend.calls.length == 1);
        final etag = segmented ? null : '"verified"';
        backend.calls.single.result.complete(
          MediaDownloadResult(
            outcome: MediaDownloadOutcome.failed,
            message: 'interrupted',
            bytes: 20,
            totalBytes: 100,
            temporaryPath: 'verified.part',
            etag: etag,
            completedUnits: segmented ? 1 : 0,
            totalUnits: segmented ? 5 : 0,
          ),
        );
        await _waitUntil(() => backend.calls.length == 2);
        final retry = backend.calls.last;
        expect(retry.request.temporaryPath, 'verified.part');
        expect(retry.request.etag, etag);
        expect(backend.deletedPaths, isEmpty);
        retry.completeSuccess('retried.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      },
    );
  }

  test('TV keeps legal fallbacks below clean lines and honors ad reports', () {
    final ranker = LocalRouteRanker.instance;
    addTearDown(ranker.resetForTesting);
    final tv = _subject.copyWith(source: 'tmdb:series:1');
    final hls = _lineFor(_episode, hls: true);
    final fallback = _lineFor(_episode, captionAdRisk: true);
    List<PlaybackLine> candidates(List<PlaybackLine> lines) =>
        automaticDownloadCandidates(
          lines,
          subject: tv,
          episode: _episode,
          now: DateTime.utc(2026),
        );
    expect(candidates([fallback, hls]), [hls, fallback]);
    expect(candidates([hls, _line]), [_line, hls]);
    ranker.markLineAsAd(fallback);
    expect(candidates([fallback]), isEmpty);
  });

  test('a new user ad report revokes automatic retries', () async {
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final backend = _ControlledDownloadBackend();
    final controller = makeController(_MemoryDownloadStorage(), backend);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    LocalRouteRanker.instance.markLineAsAd(_line);
    backend.calls.single.completeFailure();
    await _waitUntil(
      () =>
          controller.snapshot.tasks.single.status ==
          MediaDownloadTaskStatus.failed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(backend.calls, hasLength(1));
  });

  test(
    'a request header change cannot attach old bytes to a new representation',
    () async {
      final headers = {'Accept-Language': 'en'};
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        resolveLines: (_, episode) async => [
          _lineFor(episode, headers: headers),
        ],
        publishSnapshot: (_) {},
        retryBaseDelay: const Duration(milliseconds: 1),
      );
      addTearDown(service.dispose);
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      headers['Accept-Language'] = 'zh';
      backend.calls.single.result.complete(
        const MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: 'interrupted',
          bytes: 20,
          totalBytes: 100,
          temporaryPath: 'en.part',
          etag: '"revision1"',
        ),
      );
      await _waitUntil(() => backend.calls.length == 2);
      expect(backend.calls.first.request.headers['Accept-Language'], 'en');
      final retry = backend.calls.last;
      expect(retry.request.headers['Accept-Language'], 'zh');
      expect(retry.request.temporaryPath, isNull);
      expect(retry.request.etag, isNull);
      expect(backend.deletedPaths, contains('en.part'));
      retry.completeSuccess('zh.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    },
  );

  test('retry cannot restore discarded paths and validators', () async {
    final backend = _ControlledDownloadBackend();
    final controller = makeController(_MemoryDownloadStorage(), backend);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    backend.calls.single.onProgress(
      const MediaDownloadProgress(
        downloadedBytes: 20,
        totalBytes: 100,
        temporaryPath: 'old.part',
        targetPath: 'old.mp4',
        etag: 'old',
      ),
    );
    backend.calls.single.result.complete(
      const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: 'retry',
        bytes: 20,
        totalBytes: 100,
        temporaryPath: 'old.part',
        etag: 'old',
      ),
    );
    await _waitUntil(() => backend.calls.length == 2);
    final retry = backend.calls.last;
    expect(backend.deletedPaths, contains('old.part'));
    expect(retry.request.temporaryPath, isNull);
    expect(retry.request.targetPath, isNull);
    expect(retry.request.etag, isNull);
    expect(controller.snapshot.tasks.single.downloadedBytes, 0);
    retry.completeSuccess('fresh.mp4');
    await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
  });

  test('retries a failed line with bounded exponential backoff', () async {
    final storage = _MemoryDownloadStorage();
    final backend = _ControlledDownloadBackend();
    final service = MediaDownloadService(backend: backend);
    final controller = DownloadController(
      storage: storage,
      service: service,
      resolveLines: (_, _) async => const [_line],
      publishSnapshot: (_) {},
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    addTearDown(() {
      controller.dispose();
      service.dispose();
    });

    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    backend.calls.first.completeFailure();
    await _waitUntil(() => backend.calls.length == 2);
    backend.calls[1].completeSuccess('retried.mp4');
    await _waitUntil(
      () =>
          controller.snapshot.tasks.single.status ==
          MediaDownloadTaskStatus.completed,
    );
  });

  test(
    'reports account/work usage and leaves orphan deletion explicit',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend(existingPaths: {'owned.mp4'});
      backend.storageEntries.addAll([
        MediaDownloadStorageEntry(
          path: 'owned.mp4',
          bytes: 4,
          modifiedAt: DateTime.utc(2000, 1, 1),
        ),
        MediaDownloadStorageEntry(
          path: 'orphan.part',
          bytes: 3,
          modifiedAt: DateTime.utc(2000, 1, 1),
        ),
      ]);
      storage.seed('account-a', [
        _task(
          'owned',
          MediaDownloadTaskStatus.completed,
          localPath: 'owned.mp4',
          downloadedBytes: 4,
          totalBytes: 4,
        ),
      ]);
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final report = await controller.storageSnapshot();
      expect(report.totalBytes, 7);
      expect(report.accountBytes, 4);
      expect(report.byWorkBytes[_subject.identityKey], 4);
      expect(report.orphanedPaths, ['orphan.part']);
      expect(report.failedPaths, isEmpty);
      expect(report.expiredTemporaryPaths, ['orphan.part']);
      expect(backend.deletedPaths, isEmpty);
    },
  );
}

/// This measures the download domain with the Hive box open. The fixtures
/// exercise the real filesystem verifier, not decoding or network playback.
Future<void> _benchmarkRestore() async {
  const episodes = 100;
  const segments = 300;
  final directory = await Directory.systemTemp.createTemp('zeluna-restore-');
  Hive.init(directory.path);
  addTearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });
  final rows = <Map<String, dynamic>>[];
  final playlist = [
    '#EXTM3U',
    for (var i = 0; i < segments; i++) '#EXTINF:5,\n$i.ts',
    '#EXT-X-ENDLIST',
  ].join('\n');
  final segment = List<int>.filled(188, 0)..first = 0x47;
  for (var n = 0; n < episodes; n++) {
    final package = Directory('${directory.path}/$n.hls')..createSync();
    final manifest = File('${package.path}/index.m3u8')
      ..writeAsStringSync(playlist);
    for (var i = 0; i < segments; i++) {
      File('${package.path}/$i.ts').writeAsBytesSync(segment);
    }
    final size = manifest.lengthSync() + segments * segment.length;
    final task =
        _task(
          'episode-$n',
          MediaDownloadTaskStatus.completed,
          localPath: manifest.path,
          downloadedBytes: size,
          totalBytes: size,
        ).copyWith(
          episode: AnimeEpisode(
            id: n + 1,
            subjectId: _subject.id,
            number: n + 1,
            title: '',
            airdate: null,
            duration: '',
            description: '',
          ),
        );
    rows.add(task.toJson());
  }
  final seed = await Hive.openBox<dynamic>('restore');
  await seed.put('offlineTasks', rows);
  await seed.close();
  final box = await Hive.openBox<dynamic>('restore');
  final service = MediaDownloadService(
    backend: IoMediaDownloadBackend(directoryProvider: () async => directory),
  );
  addTearDown(service.dispose);
  const modes = ['eager', 'on-demand', 'background+priority'];
  final starts = {for (final mode in modes) mode: <int>[]};
  final clicks = {for (final mode in modes) mode: <int>[]};
  final total = {for (final mode in modes) mode: <int>[]};
  final publishes = {for (final mode in modes) mode: <int>[]};
  for (var round = 0; round <= 5; round++) {
    for (var i = 0; i < modes.length; i++) {
      final mode = modes[(round + i) % modes.length];
      var publications = 0;
      final controller = DownloadController(
        storage: HiveDownloadStorage(box),
        service: service,
        resolveLines: (_, _) => throw StateError('Unexpected download'),
        publishSnapshot: (_) => publications++,
      );
      try {
        final watch = Stopwatch()..start();
        final snapshot = await controller.loadForAccount(
          accountId: null,
          contextVersion: 1,
          deferVerification: mode != 'eager',
        );
        final start = watch.elapsedMicroseconds;
        final scan = mode == 'background+priority'
            ? controller.verifyRestoredDownloads()
            : null;
        final target = await controller.verifyForPlayback(snapshot.tasks.last);
        final click = watch.elapsedMicroseconds;
        await scan;
        watch.stop();
        expect(target?.isPlayable, isTrue);
        expect(
          controller.snapshot.tasks.where((task) => task.isPlayable),
          hasLength(mode == 'on-demand' ? 1 : episodes),
        );
        if (round == 0) continue;
        starts[mode]!.add(start);
        clicks[mode]!.add(click);
        total[mode]!.add(watch.elapsedMicroseconds);
        publishes[mode]!.add(publications);
      } finally {
        controller.dispose();
      }
    }
  }
  for (final mode in modes) {
    // ignore: avoid_print
    print(
      'download restore Hive ${episodes}x$segments mode=$mode '
      'startUs=${starts[mode]!..sort()} lastEpisodeReadyUs=${clicks[mode]!..sort()} '
      'doneUs=${total[mode]!..sort()} publishes=${publishes[mode]!..sort()}',
    );
  }
}

final class _MemoryDownloadStorage implements DownloadStorage {
  final Map<String, Object?> values = {};
  @override
  Iterable<String> get taskKeys => values.keys.where(
    (key) => key == 'offlineTasks' || key.endsWith('.offlineTasks'),
  );
  final List<String> writeKeys = [];
  bool failNextWrite = false;
  Completer<void>? _nextWriteGate;
  Completer<void>? _blockedWriteGate;
  String? blockedWriteKey;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    writeKeys.add(key);
    if (failNextWrite) {
      failNextWrite = false;
      throw const FileSystemException('storage busy');
    }
    final gate = _nextWriteGate;
    if (gate != null) {
      _nextWriteGate = null;
      _blockedWriteGate = gate;
      blockedWriteKey = key;
      await gate.future;
      _blockedWriteGate = null;
      blockedWriteKey = null;
    }
    values[key] = value;
  }

  void blockNextWrite() {
    _nextWriteGate = Completer<void>();
  }

  void releaseBlockedWrite() {
    final gate = _blockedWriteGate ?? _nextWriteGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    _nextWriteGate = null;
  }

  void seed(String accountId, List<MediaDownloadTask> tasks) {
    values[AccountController.libraryKeyFor(accountId, 'offlineTasks')] = tasks
        .map((task) => task.toJson())
        .toList(growable: false);
  }

  List<Map<String, dynamic>> tasksFor(String accountId) {
    final value =
        values[AccountController.libraryKeyFor(accountId, 'offlineTasks')];
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList(growable: false);
  }
}

final class _ControlledDownloadBackend implements MediaDownloadBackend {
  _ControlledDownloadBackend({Set<String>? existingPaths})
    : existingPaths = existingPaths ?? <String>{};

  final Set<String> existingPaths;
  final verified = <String>[];
  final existsChecks = <String>[];
  Future<bool> Function(String)? exists;
  Future<MediaDownloadVerification> Function(String)? verify;
  final List<String> deletedPaths = [];
  final List<_DownloadCall> calls = [];
  final List<MediaDownloadStorageEntry> storageEntries = [];

  @override
  Future<MediaDownloadResult> download({
    required MediaDownloadRequest request,
    required MediaDownloadControl control,
    required void Function(MediaDownloadProgress progress) onProgress,
  }) {
    final call = _DownloadCall(this, request, control, onProgress);
    calls.add(call);
    return call.result.future;
  }

  @override
  Future<bool> fileExists(String path) async {
    existsChecks.add(path);
    if (exists != null) return exists!(path);
    return existingPaths.contains(path);
  }

  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    verified.add(path);
    if (verify != null) return verify!(path);
    return existingPaths.contains(path)
        ? MediaDownloadVerification(
            status: MediaDownloadFileStatus.valid,
            bytes: expectedBytes ?? 1024,
          )
        : const MediaDownloadVerification(
            status: MediaDownloadFileStatus.missing,
          );
  }

  @override
  Future<List<MediaDownloadStorageEntry>> listStorageEntries() async =>
      List.unmodifiable(storageEntries);

  @override
  Future<void> deleteFile(String path) async {
    deletedPaths.add(path);
    existingPaths.remove(path);
  }
}

final class _DownloadCall {
  _DownloadCall(this.backend, this.request, this.control, this.onProgress);

  final _ControlledDownloadBackend backend;
  final MediaDownloadRequest request;
  final MediaDownloadControl control;
  final void Function(MediaDownloadProgress progress) onProgress;
  final Completer<MediaDownloadResult> result =
      Completer<MediaDownloadResult>();

  void completeSuccess(String path) {
    backend.existingPaths.add(path);
    result.complete(
      MediaDownloadResult(
        outcome: MediaDownloadOutcome.completed,
        message: 'done',
        path: path,
        bytes: 1024,
        totalBytes: 1024,
      ),
    );
  }

  void completeFailure() {
    result.complete(
      const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: 'temporary failure',
      ),
    );
  }
}

MediaDownloadTask _task(
  String id,
  MediaDownloadTaskStatus status, {
  String? temporaryPath,
  String? localPath,
  int downloadedBytes = 0,
  int totalBytes = 0,
}) {
  final timestamp = DateTime.utc(2026, 8, 1);
  return MediaDownloadTask(
    id: id,
    subject: _subject,
    episode: _episode,
    createdAt: timestamp,
    updatedAt: timestamp,
    status: status,
    temporaryPath: temporaryPath,
    localPath: localPath,
    downloadedBytes: downloadedBytes,
    totalBytes: totalBytes,
  );
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition was not reached');
}

Future<void> _flushAsync() async {
  for (var attempt = 0; attempt < 10; attempt++) {
    await Future<void>.delayed(Duration.zero);
  }
}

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

const _episode2 = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '第二集',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '',
);

PlaybackLine _lineFor(
  AnimeEpisode episode, {
  bool hls = false,
  bool captionAdRisk = false,
  Map<String, String> headers = const {},
}) => PlaybackLine(
  id: _line.id,
  episodeId: episode.id,
  providerId: _line.providerId,
  providerName: _line.providerName,
  title: _line.title,
  quality: _line.quality,
  format: hls ? 'HLS' : _line.format,
  url: hls ? 'https://media.example/video.m3u8' : _line.url,
  available: true,
  captionAdRisk: captionAdRisk,
  headers: headers,
);

const _line = PlaybackLine(
  id: 'line-1',
  episodeId: 101,
  providerId: 'provider-1',
  providerName: 'Test Provider',
  title: 'Direct',
  quality: '1080p',
  format: 'MP4',
  url: 'https://media.example/video.mp4',
  available: true,
);
