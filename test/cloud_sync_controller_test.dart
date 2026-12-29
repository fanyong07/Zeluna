import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:anime/src/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

void main() {
  test(
    'zero-progress follow in a mixed batch stays in place on acknowledgement',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('a')] = _state(migrated: true);
      final local = _LocalLibraryStore();
      final transport = _FakeSyncTransport();
      late LibraryController library;
      final owner = _controller(
        storage: storage,
        transport: transport,
        applyLibraryRecords: (rows) => library.applyRemoteRecords(rows),
      );
      library = owner.createLibrary(storage: local, publishSnapshot: (_) {});
      addTearDown(owner.dispose);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      _load(owner, 'a', 1);
      await owner.settle();
      await library.importWatching([
        for (var id = 1; id <= 3; id++)
          (
            AnimeSubject.fromJson({'id': id, 'title': 'Work $id'}),
            id == 2 ? 0 : 1,
          ),
      ], 1);
      await owner.settle();
      expect(library.snapshot.following.map((e) => e.subject.id), [3, 2, 1]);
      expect(local.writes, 1);
    },
  );

  test(
    'offline lower reimport recovers accepted count without replacing mutation',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('a')] = _state(migrated: true);
      final local = _LocalLibraryStore()..failures = 2;
      final offline = _FakeSyncTransport()..unavailable = true;
      Future<(SyncController, LibraryController)> boot() async {
        final owner = _controller(storage: storage, transport: offline);
        final library = owner.createLibrary(
          storage: local,
          publishSnapshot: (_) {},
        );
        addTearDown(owner.dispose);
        addTearDown(library.dispose);
        await library.loadForAccount(accountId: 'a', contextVersion: 1);
        _load(owner, 'a', 1);
        await owner.settle();
        return (owner, library);
      }

      final (first, library) = await boot();
      await expectLater(
        library.importWatching([(_entry.subject, 8)], 1),
        throwsA(isA<AccountException>()),
      );
      await first.settle();
      first.dispose();
      library.dispose();
      final pending = jsonEncode(_queue(storage, 'a'));
      final (next, restarted) = await boot();
      await restarted.importWatching([(_entry.subject, 3)], 1);
      await next.settle();
      expect(restarted.snapshot.following.single.episode?.number, 8);
      expect(jsonEncode(_queue(storage, 'a')), pending);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 1);
      expect(restarted.snapshot.following.single.episode?.number, 8);
    },
  );

  for (final clear in [true, false]) {
    test(
      'Hive reopens the accepted journal when the library is closed (clear=$clear)',
      () async {
        final root = await Directory.systemTemp.createTemp('zeluna-journal-');
        Hive.init(root.path);
        addTearDown(() async {
          await Hive.close();
          if (await root.exists()) await root.delete(recursive: true);
        });
        final transport = _FakeSyncTransport()..unavailable = true;
        Future<(SyncController, LibraryController)> start() async {
          final settings = await Hive.openBox<dynamic>('settings');
          final data = await Hive.openBox<dynamic>('library');
          if (settings.isEmpty) {
            await settings.put(_stateKey('a'), _state(migrated: true));
            for (final account in ['a', 'b']) {
              await data.put('account.$account.history', [
                _entry.copyWith(updatedAt: DateTime.utc(2020)).toJson(),
              ]);
            }
          }
          late LibraryController library;
          final sync = SyncController(
            storage: HiveStore(settings),
            cloudTransport: transport,
            isContextCurrent: (v) => v == 1,
            readLocalSnapshot: () => const SyncLocalSnapshot(),
            applyRecord: (_) async {},
            applyLibraryRecords: (records) =>
                library.applyRemoteRecords(records),
          );
          library = sync.createLibrary(
            storage: HiveStore(data),
            publishSnapshot: (_) {},
          );
          addTearDown(sync.dispose);
          addTearDown(library.dispose);
          await library.loadForAccount(accountId: 'a', contextVersion: 1);
          _load(sync, 'a', 1);
          await sync.settle();
          return (sync, library);
        }

        List pending() =>
            Hive.box<dynamic>('settings').get(_stateKey('a'))['queue'] as List;

        final (owner, library) = await start();
        await Hive.box<dynamic>('library').close();
        final operation = clear
            ? library.clear('history')
            : library.importWatching([(_entry.subject, 1)], 1);
        await expectLater(
          operation,
          throwsA(
            isA<AccountException>().having(
              (e) => e.message,
              'queued',
              contains('已加入同步队列'),
            ),
          ),
        );
        await owner.settle();
        final ids = [for (final row in pending()) row['mutationId']];
        expect(ids, hasLength(clear ? 1 : 2));
        owner.dispose();
        library.dispose();
        await Hive.close();

        transport.unavailable = false;
        final (restored, reopened) = await start();
        expect(pending(), isEmpty);
        expect(transport.pushed.expand((m) => m).map((m) => m.mutationId), ids);
        if (clear) {
          expect(reopened.snapshot.history, isEmpty);
        } else {
          expect(reopened.snapshot.following.single.episode?.number, 1);
          expect(reopened.snapshot.history.single.positionSeconds, 0);
          expect(
            reopened.snapshot.history.single.updatedAt,
            DateTime.utc(2020),
          );
        }
        restored.dispose();
        reopened.dispose();
        await Hive.close();

        final data = await Hive.openBox<dynamic>('library');
        final rows = data.get('account.a.history') as List;
        expect(rows, hasLength(clear ? 0 : 1));
        if (!clear) {
          final entry = LibraryEntry.fromJson(
            (rows.single as Map).cast<String, dynamic>(),
          );
          expect(entry.positionSeconds, 0);
          expect(entry.watchStage, EpisodeWatchStage.completed);
        }
        expect(data.get('account.b.history').single['positionSeconds'], 120);
        expect(data.get('account.b.following'), isNull);
      },
    );
  }
  for (final clearing in [true, false]) {
    test(
      'journal accepted before both local writes fail, replay after restart (clear=$clearing)',
      () async {
        final storage = _MemorySyncStorage()
          ..values[_stateKey('a')] = _state(migrated: true);
        final local = _LocalLibraryStore()
          ..values['account.a.history'] = [
            _entry.copyWith(updatedAt: DateTime.utc(2020)).toJson(),
          ];
        final transport = _FakeSyncTransport()..unavailable = true;
        final owner = _controller(storage: storage, transport: transport);
        final library = owner.createLibrary(
          storage: local,
          publishSnapshot: (_) {},
        );
        addTearDown(owner.dispose);
        addTearDown(library.dispose);
        await library.loadForAccount(accountId: 'a', contextVersion: 1);
        _load(owner, 'a', 1);
        await owner.settle();
        local.failures = 2;
        final task = clearing
            ? library.clear('history')
            : library.importWatching([(_entry.subject, 4)], 1);
        await expectLater(
          task,
          throwsA(
            isA<AccountException>().having(
              (e) => e.message,
              'status',
              contains('已加入同步队列'),
            ),
          ),
        );
        await owner.settle();
        expect(local.writes, 2);
        expect(library.snapshot.history, hasLength(1));
        expect(library.snapshot.following, isEmpty);
        final pending = _queue(storage, 'a').single;
        expect(pending['deleted'], clearing);
        expect(pending['type'], clearing ? 'history' : 'following');
        owner.dispose();
        library.dispose();

        final online = _FakeSyncTransport();
        late LibraryController restored;
        final next = _controller(
          storage: storage,
          transport: online,
          applyLibraryRecords: (records) =>
              restored.applyRemoteRecords(records),
        );
        restored = next.createLibrary(storage: local, publishSnapshot: (_) {});
        addTearDown(next.dispose);
        addTearDown(restored.dispose);
        await restored.loadForAccount(accountId: 'a', contextVersion: 1);
        _load(next, 'a', 1);
        await next.settle();
        expect(_queue(storage, 'a'), isEmpty);
        expect(online.pushed.single.single.mutationId, pending['mutationId']);
        await restored.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(restored.snapshot.history, hasLength(clearing ? 0 : 1));
        if (!clearing) {
          expect(restored.snapshot.following.single.episode?.number, 4);
        }
      },
    );
  }

  test(
    'switching during a pending clear never sends the old operation to the new owner',
    () async {
      final storage = _PositionStorage(0)
        ..values[_stateKey('a')] = _state(migrated: true)
        ..values[_stateKey('b')] = _state(migrated: true);
      final local = _LocalLibraryStore();
      for (final id in ['a', 'b']) {
        local.values['account.$id.history'] = [_entry.toJson()];
      }
      var version = 1;
      final offline = _FakeSyncTransport()..unavailable = true;
      final sync = _controller(
        storage: storage,
        transport: offline,
        activeVersion: () => version,
      );
      final library = sync.createLibrary(
        storage: local,
        publishSnapshot: (_) {},
      );
      addTearDown(sync.dispose);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      _load(sync, 'a', 1);
      await sync.settle();
      late Future<LibrarySnapshot> switching;
      storage.onWrite = () {
        storage.onWrite = null;
        switching = library.loadForAccount(
          accountId: 'b',
          contextVersion: ++version,
        );
        _load(sync, 'b', version);
      };
      await expectLater(
        library.clear('history'),
        throwsA(isA<AccountException>()),
      );
      await switching;
      await sync.settle();
      expect(library.snapshot.history, hasLength(1));
      expect(_queue(storage, 'b'), isEmpty);
      expect(_queue(storage, 'a').single['deleted'], isTrue);
      expect(local.writes, 0);
    },
  );

  test(
    'offline import journals one batch, isolates a switch and replays only follows after restart',
    () async {
      final storage = _PositionStorage(0)
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final local = _LocalLibraryStore();
      final offline = _FakeSyncTransport()..unavailable = true;
      var version = 1;
      final sync = _controller(
        storage: storage,
        transport: offline,
        activeVersion: () => version,
      );
      final library = sync.createLibrary(
        storage: local,
        publishSnapshot: (_) {},
      );
      addTearDown(sync.dispose);
      addTearDown(library.dispose);
      final rows = [
        for (var i = 1; i <= 160; i++)
          (AnimeSubject.fromJson({'id': i, 'title': 'Item $i'}), 5),
      ];
      await library.loadForAccount(accountId: 'account-a', contextVersion: 1);
      _load(sync, 'account-a', 1);
      await sync.settle();
      expect(await library.importWatching(rows, 1), (160, 160));
      await sync.settle();
      expect(storage.attempts, hasLength(1));
      expect(_queue(storage, 'account-a'), hasLength(160));
      expect(local.values.keys, ['account.account-a.following']);
      await library.loadForAccount(
        accountId: 'account-b',
        contextVersion: ++version,
      );
      _load(sync, 'account-b', version);
      await sync.settle();
      await expectLater(
        library.importWatching(rows, 1),
        throwsA(isA<AccountException>()),
      );
      expect(library.snapshot.following, isEmpty);
      expect(local.values.containsKey('account.account-b.following'), isFalse);
      sync.dispose();
      library.dispose();

      final online = _FakeSyncTransport();
      late LibraryController restored;
      final next = _controller(
        storage: storage,
        transport: online,
        applyLibraryRecords: (records) => restored.applyRemoteRecords(records),
      );
      restored = next.createLibrary(storage: local, publishSnapshot: (_) {});
      addTearDown(next.dispose);
      addTearDown(restored.dispose);
      await restored.loadForAccount(accountId: 'account-a', contextVersion: 1);
      _load(next, 'account-a', 1);
      await next.settle();
      expect(_queue(storage, 'account-a'), isEmpty);
      final uploaded = online.pushed.expand((m) => m).toList();
      expect(uploaded, hasLength(160));
      expect(
        uploaded.every(
          (m) =>
              m.type == CloudSyncRecordType.following &&
              m.episodeContext == null,
        ),
        isTrue,
      );
      expect(restored.snapshot.history, isEmpty);
      expect(
        restored.snapshot.following.every(
          (e) =>
              e.episode?.number == 5 &&
              e.watchStage == EpisodeWatchStage.imported,
        ),
        isTrue,
      );
      expect(await restored.importWatching(rows, 1), (0, 0));
      expect(
        local.writes,
        1,
        reason: 'an exact echo and a repeated import perform no local write',
      );
    },
  );

  test(
    'a failed signed-in journal cannot silently accept an import or a clear',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('a')] = _state(migrated: true);
      final local = _LocalLibraryStore()
        ..values['account.a.history'] = [_entry.toJson()];
      final sync = _controller(
        storage: storage,
        transport: _FakeSyncTransport()..unavailable = true,
      );
      final library = sync.createLibrary(
        storage: local,
        publishSnapshot: (_) {},
      );
      addTearDown(sync.dispose);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      _load(sync, 'a', 1);
      await sync.settle();
      storage.failWrites = true;
      await expectLater(
        library.clear('history'),
        throwsA(isA<AccountException>()),
      );
      await expectLater(
        library.importWatching([(_entry.subject, 2)], 1),
        throwsA(isA<AccountException>()),
      );
      expect(library.snapshot.following, isEmpty);
      expect(library.snapshot.history, hasLength(1));
      expect(_queue(storage, 'a'), isEmpty);
      storage.failWrites = false;
      local.failures = 1;
      expect(await library.importWatching([(_entry.subject, 2)], 1), (1, 1));
      expect(local.writes, 2);
      final first = library.snapshot.history;
      await library.addHistory(_entry.subject, _entry.episode);
      await expectLater(
        library.clear('history', expectedHistory: first),
        throwsA(isA<AccountException>()),
      );
      expect(library.snapshot.history, hasLength(1));
      await library.clear('history', expectedHistory: library.snapshot.history);
      expect(library.snapshot.history, isEmpty);
      expect(library.snapshot.following, hasLength(1));
      final queue = _queue(storage, 'a');
      expect(queue.map((m) => m['type']), ['following', 'history']);
      expect(queue.map((m) => m['deleted']), [false, true]);
    },
  );

  test(
    'receipts for two qualified seasons sharing one wire id are both applied',
    () async {
      final queue = [
        for (final season in [1, 2])
          CloudSyncMutation.playbackPosition(
            mutationId: 'sync:v1:$_deviceId:00000000000$season',
            entry: _entry.copyWith(
              episode: _entry.episode!.withSeasonMetadata(
                season: season,
                local: 1,
              ),
              positionSeconds: 30 * season,
            ),
          ),
      ];
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          counter: 2,
          queue: queue,
        );
      final transport = _FakeSyncTransport()
        ..pushResults.add(
          CloudSyncPushResult(
            acknowledged: [
              for (final (index, item) in queue.indexed)
                CloudSyncRecord.fromJson({
                  'type': item.type.wireName,
                  'record_id': item.recordId,
                  'payload': {...item.payload, 'positionSeconds': 100 + index},
                  'deleted': false,
                  'client_mutation_id': item.mutationId,
                  'episode_context': item.episodeContext,
                  'server_revision': index + 1,
                }),
            ],
            nextRevision: 2,
          ),
        );
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (record) async => applied.add(record),
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(_queue(storage, 'account-a'), isEmpty);
      expect(applied.map((record) => record.payload['positionSeconds']), [
        100,
        101,
      ]);
    },
  );

  for (final (saved, faults) in [(false, 1), (true, 1), (true, 2)]) {
    test(
      'position journal is bounded after local save=$saved, failures=$faults',
      () async {
        final storage = _PositionStorage(faults)
          ..values[_stateKey('account-a')] = _state(migrated: true);
        final transport = _FakeSyncTransport();
        final controller = _controller(storage: storage, transport: transport);
        addTearDown(controller.dispose);
        _load(controller, 'account-a', 1);
        await controller.settle();
        final writing = controller.enqueuePlaybackPosition(
          accountId: 'account-a',
          contextVersion: 1,
          entry: _entry,
          locallySaved: saved,
        );
        if (!saved || faults == 2) {
          await expectLater(writing, throwsStateError);
          expect(
            controller.status.phase,
            saved ? SyncPhase.error : SyncPhase.synced,
          );
          expect(controller.status.pendingMutations, 0);
          expect(_queue(storage, 'account-a'), isEmpty);
          await controller.synchronize();
          expect(transport.pushed, isEmpty);
        } else {
          expect(await writing, isTrue);
          await controller.settle();
          expect(
            transport.pushed.single.single.mutationId,
            (storage.attempts.first['queue'] as List).single['mutationId'],
          );
          expect(_stateJson(storage, 'account-a')['counter'], 1);
          expect(_queue(storage, 'account-a'), isEmpty);
        }
        expect(storage.attempts, hasLength(saved ? 2 : 1));
        expect(
          identical(storage.attempts.first, storage.attempts.last),
          isTrue,
        );
        expect(storage.serialized.toSet(), hasLength(1));
        if (saved) {
          expect(
            () => storage.attempts.first['counter'] = 42,
            throwsUnsupportedError,
          );
        }
      },
    );
  }

  test(
    'a retired account cannot retry its first failed local position journal',
    () async {
      final storage = _PositionStorage(1)
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final transport = _FakeSyncTransport();
      var version = 1;
      final controller = _controller(
        storage: storage,
        transport: transport,
        activeVersion: () => version,
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      storage.onWrite = () =>
          controller.loadForAccount(accountId: null, contextVersion: ++version);
      await expectLater(
        controller.enqueuePlaybackPosition(
          accountId: 'account-a',
          contextVersion: 1,
          entry: _entry,
          locallySaved: true,
        ),
        throwsStateError,
      );
      await controller.settle();
      expect(storage.attempts, hasLength(1));
      expect(controller.status.phase, SyncPhase.localOnly);
      expect(transport.pushed, isEmpty);
      expect(_queue(storage, 'account-a'), isEmpty);
    },
  );

  test(
    'a failed local enqueue cannot hide a durable page from the cursor',
    () async {
      final storage = _GatedSyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final records = _remoteFavorites(2);
      final transport = _FakeSyncTransport()..remoteRecords.addAll(records);
      final reached = Completer<void>();
      final release = Completer<void>();
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyLibraryRecords: (page) async {
          if (!reached.isCompleted) reached.complete();
          await release.future;
          applied.addAll(page);
        },
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await reached.future;
      storage.failNext = true;
      final deleting = controller.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.favorite,
        entry: LibraryEntry.fromJson(records.first.payload),
        deleted: true,
      );
      await storage.started.future;
      release.complete();
      await Future<void>.delayed(Duration.zero);
      storage.release.complete();
      await expectLater(deleting, throwsStateError);
      await controller.settle();
      await controller.synchronize();
      expect(_stateJson(storage, 'account-a')['cursor'], 2);
      expect(_queue(storage, 'account-a'), isEmpty);
      expect(applied, records);
    },
  );

  for (final scenario in ['failed', 'saved', 'queued']) {
    final succeeds = scenario != 'failed';
    test('a local settings write wins only once durable ($scenario)', () async {
      final storage = _GatedSyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true)
        ..succeedInstead = succeeds;
      final first = _remoteFavorites(1).single;
      final settings = _recordFromMutation(
        CloudSyncMutation.playbackSettings(
          mutationId: 'sync:v1:other-device:settings',
          settings: const PlaybackSettings(speed: 1.5),
        ),
        2,
      );
      final transport = _FakeSyncTransport()
        ..remoteRecords.addAll([first, settings]);
      final reached = Completer<void>();
      final release = Completer<void>();
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (record) async {
          if (!reached.isCompleted) reached.complete();
          await release.future;
          applied.add(record);
        },
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await reached.future;
      storage.failNext = true;
      Future<bool> save() => controller.enqueuePlaybackSettings(
        accountId: 'account-a',
        contextVersion: 1,
        settings: const PlaybackSettings(speed: 2),
      );
      final blocker = scenario == 'queued'
          ? controller.enqueueAppearance(
              accountId: 'account-a',
              contextVersion: 1,
              settings: const AppearanceSettings(compactMode: true),
            )
          : null;
      final early = blocker == null ? save() : null;
      await storage.started.future;
      release.complete();
      await Future<void>.delayed(Duration.zero);
      final saving = early ?? save();
      storage.release.complete();
      if (blocker != null) expect(await blocker, isTrue);
      if (succeeds) {
        expect(await saving, isTrue);
      } else {
        await expectLater(saving, throwsStateError);
      }
      await controller.settle();
      expect(applied.contains(settings), !succeeds);
      expect(_stateJson(storage, 'account-a')['cursor'], 2);
    });
  }

  test(
    'receipt retention stays bounded and invalid v1 receipts cannot be overwritten',
    () async {
      final storage = _MemorySyncStorage();
      final state = _state(migrated: true);
      storage.values[_stateKey('account-a')] = state;
      state['receipts'] = [
        {'mutationId': 'bad', 'serverRevision': 4},
      ];
      final offline = _FakeSyncTransport()..unavailable = true;
      final controller = _controller(storage: storage, transport: offline);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.error);
      expect(storage.values[_stateKey('account-a')], same(state));
      state['receipts'] = [
        for (var i = 1; i <= 201; i++)
          {'mutationId': 'sync:v1:receipt:$i', 'serverRevision': i},
      ];
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(
        await controller.enqueuePlaybackPosition(
          accountId: 'account-a',
          contextVersion: 1,
          entry: _entry,
        ),
        isTrue,
      );
      await controller.settle();
      final persisted = _stateJson(storage, 'account-a');
      final receipts = persisted['receipts'] as List;
      expect(receipts, hasLength(200));
      expect(receipts.first['serverRevision'], 2);
      expect(receipts.last['serverRevision'], 201);
      expect(() => receipts.clear(), throwsUnsupportedError);
      final queued = (persisted['queue'] as List).single;
      expect(() => queued['mutationId'] = 'different', throwsUnsupportedError);
    },
  );

  test(
    'mixed progress and appearance survive restart on the strict v1 wire',
    () {
      final batch = [
        CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:fixture:000000000001',
          entry: _entry.copyWith(
            episode: _entry.episode!.withSeasonMetadata(season: 2, local: 1),
            watchStage: EpisodeWatchStage.watching,
          ),
        ),
        CloudSyncMutation.appearance(
          mutationId: 'sync:v1:fixture:000000000002',
          settings: const AppearanceSettings(
            pureBlackOled: true,
            tintedSurfaces: true,
          ),
        ),
        CloudSyncMutation.playbackSettings(
          mutationId: 'sync:v1:fixture:000000000003',
          settings: const PlaybackSettings(
            autoSkipOp: true,
            superResolutionMode: 'b',
          ),
        ),
      ];
      final rows = batch
          .map((op) => CloudSyncMutation.fromJson(op.toJson()))
          .toList();
      final wire = rows.map((op) => op.toWireJson()).toList();
      expect(wire, batch.map((op) => op.toWireJson()));
      expect(wire[0], isNot(contains('episodeContext')));
      expect(wire[1]['payload'], hasLength(4));
      expect(wire[2]['payload'], hasLength(23));
      final context = {rows.first.mutationId: rows.first.episodeContext};
      expect(context.values.single?['seasonNumber'], 2);
      if (const bool.fromEnvironment('ZELUNA_SYNC_FIXTURE')) {
        // Synthetic values only, for the independent Python contract test.
        final fixture = jsonEncode({
          'mutations': wire,
          'episodeContexts': context,
        });
        // ignore: avoid_print
        print('SYNC_FIXTURE $fixture');
      }
    },
  );

  test(
    'an older partial appearance response changes only supplied public fields',
    () {
      const local = AppearanceSettings(
        pureBlackOled: true,
        tintedSurfaces: true,
        compactMode: true,
        accentMode: ThemeAccentMode.custom,
        accentColorValue: 0xFF112233,
      );
      final record = _settingsRecord(
        type: CloudSyncRecordType.appearanceSettings,
        revision: 3,
        payload: {
          'reduceMotion': true,
          'newKey': 'ignored',
          'accentMode': ['unknown-future-format'],
        },
      );
      expect(
        record.appearanceSettingsOver(local),
        local.copyWith(reduceMotion: true),
      );
    },
  );

  test(
    'appearance wire payload is v1 compatible while the durable outbox is lossless',
    () {
      const settings = AppearanceSettings(
        pureBlackOled: true,
        tintedSurfaces: true,
      );
      final op = CloudSyncMutation.appearance(
        mutationId: 'sync:v1:appearance:000000000001',
        settings: settings,
      );
      final retry = CloudSyncMutation.fromJson(op.toJson());
      expect(retry.payload, settings.toJson());
      expect(retry.toWireJson()['payload'], {
        'followSystem': false,
        'darkMode': true,
        'compactMode': false,
        'reduceMotion': false,
      });
    },
  );

  test(
    'offline compaction keeps one latest point per season even with the same v1 key',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final offline = _FakeSyncTransport()..unavailable = true;
      final controller = _controller(storage: storage, transport: offline);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      for (final (season, offset) in [(1, 30), (2, 80), (1, 60)]) {
        await controller.enqueuePlaybackPosition(
          accountId: 'account-a',
          contextVersion: 1,
          entry: _entry.copyWith(
            episode: AnimeEpisode.fromJson({
              ..._entry.episode!.toJson(),
              'seasonNumber': season,
              'seasonEpisodeNumber': 1,
            }),
            positionSeconds: offset,
          ),
        );
      }
      await controller.settle();
      final queue = _queue(storage, 'account-a');
      expect(queue, hasLength(2));
      expect(queue[0]['recordId'], queue[1]['recordId']);
      expect(queue.map((row) => row['episodeContext']['seasonNumber']), [2, 1]);
      expect(queue.map((row) => row['payload']['positionSeconds']), [80, 60]);
    },
  );

  test(
    'offline rewatch preserves an unacknowledged history clear before the new episode',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final offline = _FakeSyncTransport()..unavailable = true;
      final controller = _controller(storage: storage, transport: offline);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      await controller.enqueueHistoryClear(
        accountId: 'account-a',
        contextVersion: 1,
        entries: [_entry],
      );
      await controller.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.history,
        entry: _entry.copyWith(updatedAt: DateTime.utc(2027)),
      );
      await controller.settle();
      expect(_queue(storage, 'account-a').map((row) => row['deleted']), [
        true,
        false,
      ]);
    },
  );

  test(
    'a local delete queued ahead of a remote page wins at commit time',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final records = _remoteFavorites(2);
      final transport = _FakeSyncTransport()..remoteRecords.addAll(records);
      final gate = Completer<void>();
      final committed = <CloudSyncRecord>[];
      var batches = 0;
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (_) async => fail('Library records must be batched'),
        applyLibraryRecords: (page) async {
          batches++;
          await gate.future;
          committed.addAll(page);
        },
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        controller.dispose();
      });
      _load(controller, 'account-a', 1);
      await _waitUntil(() => batches == 1);
      await controller.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.favorite,
        entry: LibraryEntry.fromJson(records.first.payload),
        deleted: true,
      );
      gate.complete();
      await controller.settle();
      expect(batches, 2);
      expect(committed.where((item) => !item.deleted), [records.last]);
      expect(committed.last.deleted, isTrue);
      expect(committed.last.recordId, records.first.recordId);
      expect(controller.status.phase, SyncPhase.synced);
    },
  );

  test(
    'a burst during a slow push schedules one trailing sync, not one per edit',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final gate = Completer<void>();
      final transport = _FakeSyncTransport()..pushGate = gate;
      final controller = _controller(storage: storage, transport: transport);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        controller.dispose();
      });
      _load(controller, 'account-a', 1);
      await controller.settle();
      for (var index = 0; index < 40; index++) {
        await controller.enqueuePlaybackPosition(
          accountId: 'account-a',
          contextVersion: 1,
          entry: _entry.copyWith(positionSeconds: 100 + index),
        );
        if (index == 0) await _waitUntil(() => transport.pushCalls == 1);
      }
      gate.complete();
      await controller.settle();
      expect(transport.pushed.last.single.payload['positionSeconds'], 139);
      expect(transport.pullCalls, lessThanOrEqualTo(3));
      expect(controller.status.phase, SyncPhase.synced);
    },
  );

  test(
    'an oversized acknowledgement is retried with the same operation IDs',
    () async {
      final queue = List.generate(
        4,
        (i) => CloudSyncMutation.library(
          mutationId: 'sync:v1:test-device:00000$i',
          type: CloudSyncRecordType.favorite,
          entry: _entry.copyWith(
            subject: _entry.subject.copyWith(stableKey: 'bangumi:$i'),
          ),
        ),
      );
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true, queue: queue);
      final transport = _FakeSyncTransport()..maxBatch = 2;
      final controller = _controller(storage: storage, transport: transport);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.synced);
      expect(transport.pushCalls, 3);
      expect(
        transport.pushed.expand((batch) => batch).map((m) => m.mutationId),
        queue.map((m) => m.mutationId),
      );
      expect(_queue(storage, 'account-a'), isEmpty);
    },
  );

  test('failed checkpoint write cannot advance the in-memory cursor', () async {
    final storage = _MemorySyncStorage()
      ..values[_stateKey('account-a')] = _state(migrated: true)
      ..values['sync.device.v1'] = _deviceId;
    final transport = _FakeSyncTransport()
      ..remoteRecords.addAll(_remoteFavorites(1));
    final controller = _controller(storage: storage, transport: transport);
    addTearDown(controller.dispose);
    storage.failWrites = true;
    _load(controller, 'account-a', 1);
    await controller.settle();
    expect(controller.status.phase, SyncPhase.error);
    storage.failWrites = false;
    await controller.synchronize();
    await controller.settle();
    expect(transport.afterRevisions, [0, 0]);
    expect(controller.status.phase, SyncPhase.synced);
  });

  test(
    'explicit clear retires older pending positions and restores its cutoff per account',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final offline = _FakeSyncTransport()..unavailable = true;
      final first = _controller(storage: storage, transport: offline);
      _load(first, 'account-a', 1);
      await first.settle();
      await first.enqueuePlaybackPosition(
        accountId: 'account-a',
        contextVersion: 1,
        entry: _entry,
      );
      await first.enqueueHistoryClear(
        accountId: 'account-a',
        contextVersion: 1,
        entries: [_entry],
      );
      await first.settle();
      final pending = _queue(storage, 'account-a');
      expect(pending.single['deleted'], true);
      expect(pending.single['type'], 'history');
      first.dispose();
      final cutoff = DateTime.parse(
        _stateJson(storage, 'account-a')['historyClearedAt'] as String,
      );
      final before = _recordFromMutation(
        CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:remote-device:before',
          entry: _entry.copyWith(
            updatedAt: cutoff.subtract(const Duration(seconds: 1)),
          ),
        ),
        2,
      );
      final after = _recordFromMutation(
        CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:remote-device:after',
          entry: _entry.copyWith(
            updatedAt: cutoff.add(const Duration(seconds: 1)),
          ),
        ),
        3,
      );
      final online = _FakeSyncTransport()
        ..remoteRecords.addAll([before, after]);
      final seen = <CloudSyncRecord>[];
      final restarted = _controller(
        storage: storage,
        transport: online,
        applyRecord: (r) async => seen.add(r),
      );
      addTearDown(restarted.dispose);
      _load(restarted, 'account-a', 1);
      await restarted.settle();
      expect(seen.where((r) => !r.deleted), [after]);
      seen.clear();
      storage.values[_stateKey('account-b')] = _state(migrated: true);
      _load(restarted, 'account-b', 1);
      await restarted.settle();
      expect(seen, [before, after]);
    },
  );

  test(
    'a compact server page with has_more continues past the short page',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final records = _remoteFavorites(2);
      final transport = _FakeSyncTransport()
        ..pullResults.add(
          CloudSyncPullResult(
            records: [records.first],
            nextRevision: 1,
            hasMore: true,
          ),
        )
        ..pullResults.add(
          CloudSyncPullResult(
            records: [records.last],
            nextRevision: 2,
            hasMore: false,
          ),
        );
      final controller = _controller(storage: storage, transport: transport);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(transport.afterRevisions, [0, 1]);
      expect(_stateJson(storage, 'account-a')['cursor'], 2);
    },
  );

  test('playback v1 admits public keys and the tier alias only', () {
    const settings = PlaybackSettings(
      autoSkipOp: true,
      skipIntroSeconds: 70,
      superResolutionMode: 'b',
    );
    final op = CloudSyncMutation.playbackSettings(
      mutationId: 'sync:v1:fixture:000000000003',
      settings: settings,
    );
    final restored = CloudSyncMutation.fromJson(op.toJson());
    expect(restored.payload.keys.toSet(), settings.toJson().keys.toSet());
    expect(restored.toWireJson()['payload'].keys.toSet(), {
      'volumeBoost',
      'superResolution',
      'superResolutionProfile',
      'superResolutionCustomShaders',
      'videoScale',
      'speed',
      'defaultSpeed',
      'holdSpeed',
      'edgeDoubleTap',
      'rewindSeconds',
      'forwardSeconds',
      'compatibilityMode',
      'autoNext',
      'autoSwitchLine',
      'autoFullscreen',
      'rememberLine',
      'keyboardShortcutsEnabled',
      'shortcutPlayPause',
      'shortcutSeek',
      'shortcutVolume',
      'shortcutFullscreen',
      'shortcutMute',
      'shortcutReload',
    });
    final record = _settingsRecord(
      type: CloudSyncRecordType.playbackSettings,
      revision: 2,
      payload: {
        'speed': 1.75,
        'superResolutionTier': 'balance',
        'autoSkipOp': false,
        'skipIntroSeconds': 20,
        'superResolutionMode': 'a',
        'subjectSkipTimings': {
          'foreign': {'introEnd': 10},
        },
      },
    );
    expect(record.payload.keys.toSet(), {'speed', 'superResolutionTier'});
    final merged = record.playbackSettingsOver(settings);
    expect(merged.speed, 1.75);
    expect(merged.superResolutionTier, 'balance');
    expect(merged.autoSkipOp, isTrue);
    expect(merged.skipIntroSeconds, 70);
    expect(merged.superResolutionMode, 'b');
    expect(merged.subjectSkipTimings, isEmpty);
  });

  test('v1 settings update preserves absent local-only options', () {
    final record = _settingsRecord(
      type: CloudSyncRecordType.playbackSettings,
      revision: 1,
      payload: {'speed': 1.5, 'superResolutionProfile': 'balance'},
    );
    final updated = record.playbackSettingsOver(
      const PlaybackSettings(
        autoSkipOp: true,
        skipIntroSeconds: 70,
        superResolutionMode: 'b',
      ),
    );
    expect(updated.speed, 1.5);
    expect(updated.superResolutionTier, 'balance');
    expect(updated.autoSkipOp, isTrue);
    expect(updated.skipIntroSeconds, 70);
    expect(updated.superResolutionMode, 'b');
  });

  for (final count in [3999, 4000, 4001]) {
    test(
      'first sync consumes $count remote keys once, including full pages',
      () async {
        final storage = _MemorySyncStorage();
        final transport = _FakeSyncTransport()
          ..remoteRecords.addAll(_remoteFavorites(count));
        var applied = 0;
        final controller = _controller(
          storage: storage,
          transport: transport,
          applyRecord: (record) async {
            if (record.type == CloudSyncRecordType.favorite) applied++;
          },
        );
        addTearDown(controller.dispose);
        _load(controller, 'account-a', 1);
        await controller.settle();
        expect(controller.status.phase, SyncPhase.synced);
        expect(applied, count);
        expect(_stateJson(storage, 'account-a')['cursor'], count);
        expect(transport.afterRevisions.where((v) => v == 0), hasLength(1));
      },
    );
  }

  test(
    'first sync resumes at last durable page without echoing seen keys',
    () async {
      final storage = _MemorySyncStorage();
      final transport = _FakeSyncTransport()
        ..remoteRecords.addAll(_remoteFavorites(201));
      final first = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (record) async {
          if (record.serverRevision == 201) throw StateError('interrupted');
        },
      );
      _load(first, 'account-a', 1);
      await first.settle();
      expect(first.status.phase, SyncPhase.error);
      first.dispose();
      final restarted = _controller(
        storage: storage,
        transport: transport,
        readSnapshot: () => SyncLocalSnapshot(
          favorites: [
            LibraryEntry.fromJson(transport.remoteRecords.first.payload),
          ],
        ),
      );
      addTearDown(restarted.dispose);
      _load(restarted, 'account-a', 1);
      await restarted.settle();
      expect(transport.afterRevisions.take(3), [0, 200, 200]);
      expect(
        transport.pushed
            .expand((batch) => batch)
            .any((m) => m.type == CloudSyncRecordType.favorite),
        isFalse,
      );
      expect(restarted.status.phase, SyncPhase.synced);
    },
  );

  test(
    'nonempty stalled cursor page is rejected before publishing a row',
    () async {
      final storage = _MemorySyncStorage()
        ..values[_stateKey('account-a')] = _state(migrated: true, cursor: 1);
      final transport = _FakeSyncTransport()
        ..pullResults.add(
          CloudSyncPullResult(records: _remoteFavorites(1), nextRevision: 1),
        );
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (r) async => applied.add(r),
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.error);
      expect(applied, isEmpty);
    },
  );

  test(
    'cloud initialization pulls even when no local changes are pending',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final transport = _FakeSyncTransport();
      final controller = _controller(storage: storage, transport: transport);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.synced);
      expect(transport.pullCalls, 1);
    },
  );

  test(
    'bootstrap keeps unknown duration history without sending invalid positions',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId;
      final transport = _FakeSyncTransport();
      final controller = _controller(
        storage: storage,
        transport: transport,
        readSnapshot: () =>
            SyncLocalSnapshot(history: [_entry.copyWith(durationSeconds: 0)]),
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.synced);
      final types = transport.pushed
          .expand((batch) => batch)
          .map((e) => e.type);
      expect(types, contains(CloudSyncRecordType.history));
      expect(types, isNot(contains(CloudSyncRecordType.playbackPosition)));
    },
  );

  for (final duplicate in [true, false]) {
    test(
      'rejects an invalid acknowledgement batch before applying any record (duplicate=$duplicate)',
      () async {
        final a = CloudSyncMutation.library(
          mutationId: 'sync:v1:$_deviceId:000000000001',
          type: CloudSyncRecordType.favorite,
          entry: _entry,
        );
        final b = CloudSyncMutation.library(
          mutationId: 'sync:v1:$_deviceId:000000000002',
          type: CloudSyncRecordType.following,
          entry: _entry,
        );
        final storage = _MemorySyncStorage()
          ..values['sync.device.v1'] = _deviceId
          ..values[_stateKey('account-a')] = _state(
            migrated: true,
            counter: 2,
            queue: [a, b],
          );
        final wrong = CloudSyncMutation.library(
          mutationId: b.mutationId,
          type: a.type,
          entry: _entry,
        );
        final transport = _FakeSyncTransport()
          ..pushResults.add(
            CloudSyncPushResult(
              acknowledged: [
                _recordFromMutation(a, 1),
                _recordFromMutation(duplicate ? a : wrong, 2),
              ],
              nextRevision: 2,
            ),
          );
        final applied = <CloudSyncRecord>[];
        final controller = _controller(
          storage: storage,
          transport: transport,
          applyRecord: (record) async => applied.add(record),
        );
        addTearDown(controller.dispose);
        _load(controller, 'account-a', 1);
        await controller.settle();
        expect(applied, isEmpty);
        expect(_queue(storage, 'account-a'), hasLength(2));
        expect(_stateJson(storage, 'account-a')['receipts'], isEmpty);
        expect(controller.status.phase, SyncPhase.error);
      },
    );
  }

  test('late push cannot replay a superseded local edit', () async {
    final storage = _MemorySyncStorage()
      ..values['sync.device.v1'] = _deviceId
      ..values[_stateKey('account-a')] = _state(migrated: true);
    final gate = Completer<void>();
    final transport = _FakeSyncTransport()..pushGate = gate;
    final applied = <CloudSyncRecord>[];
    final controller = _controller(
      storage: storage,
      transport: transport,
      applyRecord: (record) async => applied.add(record),
    );
    addTearDown(controller.dispose);
    _load(controller, 'account-a', 1);
    await controller.settle();
    for (final deleted in [false, true]) {
      await controller.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.favorite,
        entry: _entry,
        deleted: deleted,
      );
      if (!deleted) await _waitUntil(() => transport.pushCalls == 1);
    }
    gate.complete();
    await controller.settle();
    expect(applied.map((record) => record.deleted), [true]);
    expect(_queue(storage, 'account-a'), isEmpty);
    expect(_stateJson(storage, 'account-a')['receipts'], hasLength(2));
  });

  test(
    'unknown playback duration cannot poison a durable offline queue',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final first = _controller(
        storage: storage,
        transport: _FakeSyncTransport()..unavailable = true,
      );
      addTearDown(first.dispose);
      _load(first, 'account-a', 1);
      await first.settle();
      await first.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      await first.enqueuePlaybackPosition(
        accountId: 'account-a',
        contextVersion: 1,
        entry: _entry.copyWith(durationSeconds: 0),
      );
      await first.settle();
      first.dispose();
      final transport = _FakeSyncTransport();
      final restarted = _controller(storage: storage, transport: transport);
      addTearDown(restarted.dispose);
      _load(restarted, 'account-a', 1);
      await restarted.settle();
      expect(restarted.status.phase, SyncPhase.synced);
      expect(transport.pushed.single.single.type, CloudSyncRecordType.favorite);
    },
  );

  for (final savedLocally in [true, false]) {
    test(
      'legacy unknown-duration position is retired only with a local copy (saved=$savedLocally)',
      () async {
        final position = CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:$_deviceId:000000000001',
          entry: _entry,
        );
        final favorite = CloudSyncMutation.library(
          mutationId: 'sync:v1:$_deviceId:000000000002',
          type: CloudSyncRecordType.favorite,
          entry: _entry,
        );
        final state = _state(
          migrated: true,
          counter: 2,
          queue: [position, favorite],
        );
        (state['queue'] as List).first['payload'] = {
          ...position.payload,
          'durationSeconds': 0,
        };
        final storage = _MemorySyncStorage()
          ..values['sync.device.v1'] = _deviceId
          ..values[_stateKey('account-a')] = state;
        final transport = _FakeSyncTransport();
        final controller = _controller(
          storage: storage,
          transport: transport,
          readSnapshot: () => SyncLocalSnapshot(
            history: [if (savedLocally) _entry.copyWith(durationSeconds: 0)],
          ),
        );
        addTearDown(controller.dispose);
        _load(controller, 'account-a', 1);
        await controller.settle();
        if (savedLocally) {
          expect(controller.status.phase, SyncPhase.synced);
          expect(
            transport.pushed.single.single.mutationId,
            favorite.mutationId,
          );
          expect(_queue(storage, 'account-a'), isEmpty);
        } else {
          expect(controller.status.phase, SyncPhase.error);
          expect(transport.pushed, isEmpty);
          expect(_queue(storage, 'account-a'), hasLength(2));
        }
      },
    );
  }

  final remoteCases = <String, CloudSyncRecord>{
    for (final deleted in [false, true])
      deleted ? 'tombstone' : 'favorite': _recordFromMutation(
        CloudSyncMutation.library(
          mutationId: 'sync:v1:remote-device:000000000011',
          type: CloudSyncRecordType.favorite,
          entry: _entry,
          deleted: deleted,
        ),
        11,
      ),
    'appearance setting': _settingsRecord(
      type: CloudSyncRecordType.appearanceSettings,
      revision: 11,
      payload: const AppearanceSettings(reduceMotion: true).toJson(),
    ),
    'playback setting': _settingsRecord(
      type: CloudSyncRecordType.playbackSettings,
      revision: 11,
      payload: const PlaybackSettings(speed: 1.5).toJson(),
    ),
  };
  for (final scenario in remoteCases.entries) {
    test(
      'push acknowledgement does not skip an unseen remote ${scenario.key}',
      () async {
        final mutation = CloudSyncMutation.library(
          mutationId: 'sync:v1:$_deviceId:000000000001',
          type: CloudSyncRecordType.history,
          entry: _entry,
        );
        final remote = scenario.value;
        final ownRecord = _recordFromMutation(mutation, 12);
        final storage = _MemorySyncStorage()
          ..values['sync.device.v1'] = _deviceId
          ..values[_stateKey('account-a')] = _state(
            migrated: true,
            cursor: 10,
            counter: 1,
            queue: [mutation],
          );
        final transport = _FakeSyncTransport()
          ..remoteRecords.addAll([remote, ownRecord])
          ..pushResults.add(
            CloudSyncPushResult(acknowledged: [ownRecord], nextRevision: 12),
          );
        final applied = <CloudSyncRecord>[];
        final controller = _controller(
          storage: storage,
          transport: transport,
          applyRecord: (record) async => applied.add(record),
        );
        addTearDown(controller.dispose);

        _load(controller, 'account-a', 1);
        await controller.settle();

        expect(transport.afterRevisions, [10]);
        expect(applied.where((record) => record.serverRevision == 11), [
          remote,
        ]);
        expect(_stateJson(storage, 'account-a')['cursor'], 12);
        expect(_queue(storage, 'account-a'), isEmpty);
        expect(transport.pushed, hasLength(1), reason: 'pull must not echo');
        expect(controller.status.phase, SyncPhase.synced);
      },
    );
  }

  test(
    'push success and pull timeout preserve cursor across restart',
    () async {
      final mutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final ownRecord = _recordFromMutation(mutation, 12);
      final remote = remoteCases['appearance setting']!;
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          cursor: 10,
          counter: 1,
          queue: [mutation],
        );
      final transport = _FakeSyncTransport()
        ..pushResults.add(
          CloudSyncPushResult(acknowledged: [ownRecord], nextRevision: 12),
        )
        ..pullFailure = TimeoutException('synthetic pull timeout');
      final first = _controller(storage: storage, transport: transport);
      addTearDown(first.dispose);
      _load(first, 'account-a', 1);
      await first.settle();

      expect(first.status.phase, SyncPhase.offline);
      expect(_queue(storage, 'account-a'), isEmpty);
      expect(_stateJson(storage, 'account-a')['cursor'], 10);
      expect(_stateJson(storage, 'account-a')['receipts'], [
        {'mutationId': mutation.mutationId, 'serverRevision': 12},
      ]);
      first.dispose();

      final online = _FakeSyncTransport()
        ..remoteRecords.addAll([remote, ownRecord]);
      final applied = <CloudSyncRecord>[];
      final restarted = _controller(
        storage: storage,
        transport: online,
        applyRecord: (record) async => applied.add(record),
      );
      addTearDown(restarted.dispose);
      _load(restarted, 'account-a', 1);
      await restarted.settle();

      expect(
        online.pushCalls,
        0,
        reason: 'successful receipt survives restart',
      );
      expect(online.afterRevisions, [10]);
      expect(applied, [remote, ownRecord]);
      expect(_stateJson(storage, 'account-a')['cursor'], 12);
      expect(restarted.status.phase, SyncPhase.synced);
    },
  );

  test('only fully applied pull pages persist a cursor', () async {
    final records = List.generate(
      201,
      (index) => _recordFromMutation(
        CloudSyncMutation.library(
          mutationId: 'sync:v1:remote-device:page-$index',
          type: CloudSyncRecordType.favorite,
          entry: LibraryEntry(
            subject: _entry.subject.copyWith(
              stableKey: 'bangumi:${index + 100}',
            ),
            updatedAt: _entry.updatedAt,
          ),
        ),
        index + 11,
      ),
    );
    final storage = _MemorySyncStorage()
      ..values['sync.device.v1'] = _deviceId
      ..values[_stateKey('account-a')] = _state(migrated: true, cursor: 10);
    final transport = _FakeSyncTransport()..remoteRecords.addAll(records);
    var failApply = true;
    final applied = <CloudSyncRecord>[];
    final controller = _controller(
      storage: storage,
      transport: transport,
      applyRecord: (record) async {
        if (failApply && record.serverRevision == 211) {
          throw StateError('synthetic local write failure');
        }
        applied.add(record);
      },
    );
    addTearDown(controller.dispose);
    _load(controller, 'account-a', 1);
    await controller.settle();

    expect(transport.afterRevisions, [10, 210]);
    expect(applied, records.take(200));
    expect(_stateJson(storage, 'account-a')['cursor'], 210);
    expect(controller.status.phase, SyncPhase.error);

    failApply = false;
    await controller.synchronize();
    await controller.settle();
    expect(transport.afterRevisions, [10, 210, 210]);
    expect(applied, records);
    expect(_stateJson(storage, 'account-a')['cursor'], 211);
    expect(transport.pushCalls, 0);
    expect(controller.status.phase, SyncPhase.synced);
  });

  for (final missing in [false, true]) {
    test('strict ack validation retains queue for missing=$missing', () async {
      final pending = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final unrelated = CloudSyncMutation.library(
        mutationId: 'sync:v1:remote-device:000000000099',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          cursor: 10,
          counter: 1,
          queue: [pending],
        );
      final transport = _FakeSyncTransport()
        ..pushResults.add(
          CloudSyncPushResult(
            acknowledged: missing ? [] : [_recordFromMutation(unrelated, 12)],
            nextRevision: 12,
          ),
        );
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (record) async => applied.add(record),
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();

      expect(controller.status.phase, SyncPhase.error);
      expect(
        _queue(storage, 'account-a').single['mutationId'],
        pending.mutationId,
      );
      expect(_stateJson(storage, 'account-a')['receipts'], isEmpty);
      expect(_stateJson(storage, 'account-a')['cursor'], 10);
      expect(transport.pullCalls, 0);
      expect(applied, isEmpty);
    });
  }

  for (final lostResponse in [true, false]) {
    test(
      'strict sync accepts current-record ack (lost response=$lostResponse)',
      () async {
        CloudSyncMutation mutationFor(String id, LibraryEntry entry) =>
            lostResponse
            ? CloudSyncMutation.library(
                mutationId: id,
                type: CloudSyncRecordType.history,
                entry: entry,
              )
            : CloudSyncMutation.playbackPosition(mutationId: id, entry: entry);
        final submitted = mutationFor(
          'sync:v1:$_deviceId:000000000001',
          _entry,
        );
        final current = mutationFor(
          'sync:v1:remote-device:000000000012',
          _entry.copyWith(
            positionSeconds: 360,
            updatedAt: DateTime.utc(2026, 8, 8, 1),
          ),
        );
        final storage = _MemorySyncStorage()
          ..values['sync.device.v1'] = _deviceId
          ..values[_stateKey('account-a')] = _state(
            migrated: true,
            cursor: 10,
            counter: 1,
            queue: [submitted],
          );
        if (lostResponse) {
          final lost = _FakeSyncTransport()
            ..loseNextPushResponse = true
            ..pushResults.add(
              CloudSyncPushResult(
                acknowledged: [_recordFromMutation(submitted, 11)],
                nextRevision: 11,
              ),
            );
          final first = _controller(storage: storage, transport: lost);
          addTearDown(first.dispose);
          _load(first, 'account-a', 1);
          await first.settle();
          expect(first.status.phase, SyncPhase.offline);
          expect(lost.pushed.single.single.mutationId, submitted.mutationId);
          expect(
            _queue(storage, 'account-a').single['mutationId'],
            submitted.mutationId,
          );
          expect(_stateJson(storage, 'account-a')['cursor'], 10);
          expect(_stateJson(storage, 'account-a')['receipts'], isEmpty);
          first.dispose();
        }
        // Same wire contract exercised by server/tests/test_sync_api.py:
        // ack ID is A, payload/revision remain B; pull still identifies B.
        final transport = _FakeSyncTransport()
          ..pushResults.add(
            CloudSyncPushResult.fromJson({
              'acknowledged': [
                {
                  'type': current.type.wireName,
                  'record_id': current.recordId,
                  'payload': current.payload,
                  'deleted': false,
                  'client_mutation_id': submitted.mutationId,
                  'server_revision': 12,
                },
              ],
              'next_revision': 12,
            }),
          )
          ..remoteRecords.add(_recordFromMutation(current, 12));
        final applied = <CloudSyncRecord>[];
        final restarted = _controller(
          storage: storage,
          transport: transport,
          applyRecord: (record) async => applied.add(record),
        );
        addTearDown(restarted.dispose);
        _load(restarted, 'account-a', 1);
        await restarted.settle();

        expect(transport.pushed.single.single.toJson(), submitted.toJson());
        expect(transport.afterRevisions, [10]);
        expect(applied.map((record) => record.clientMutationId), [
          submitted.mutationId,
          current.mutationId,
        ]);
        expect(applied.map((record) => record.payload['positionSeconds']), [
          360,
          360,
        ]);
        expect(_queue(storage, 'account-a'), isEmpty);
        expect(_stateJson(storage, 'account-a')['receipts'], [
          {'mutationId': submitted.mutationId, 'serverRevision': 12},
        ]);
        expect(_stateJson(storage, 'account-a')['cursor'], 12);
        expect(restarted.status.phase, SyncPhase.synced);
      },
    );
  }

  test('guest scope stays local and never creates sync persistence', () async {
    final storage = _MemorySyncStorage();
    final transport = _FakeSyncTransport();
    final controller = _controller(storage: storage, transport: transport);
    addTearDown(controller.dispose);

    controller.loadForAccount(accountId: null, contextVersion: 1);
    await controller.settle();

    expect(controller.status.phase, SyncPhase.localOnly);
    expect(storage.values, isEmpty);
    expect(transport.pushCalls, 0);
    expect(transport.pullCalls, 0);
  });

  test(
    'sync storage failure is surfaced without breaking local startup',
    () async {
      final storage = _MemorySyncStorage()..failWrites = true;
      final controller = _controller(
        storage: storage,
        transport: _FakeSyncTransport(),
      );
      addTearDown(controller.dispose);

      _load(controller, 'account-a', 1);
      await controller.settle();

      expect(controller.status.phase, SyncPhase.error);
    },
  );

  test('offline mutation survives restart with the same mutation id', () async {
    final storage = _MemorySyncStorage()
      ..values['sync.device.v1'] = _deviceId
      ..values[_stateKey('account-a')] = _state(migrated: true);
    final offline = _FakeSyncTransport()..unavailable = true;
    final first = _controller(storage: storage, transport: offline);
    addTearDown(first.dispose);
    _load(first, 'account-a', 1);
    await first.settle();

    expect(
      await first.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      ),
      isTrue,
    );
    await first.settle();
    final pendingBefore = _queue(storage, 'account-a').single;
    expect(first.status.phase, SyncPhase.offline);

    first.dispose();
    final online = _FakeSyncTransport()
      ..remoteRecords.add(
        _recordFromMutation(CloudSyncMutation.fromJson(pendingBefore), 1),
      );
    final restarted = _controller(storage: storage, transport: online);
    addTearDown(restarted.dispose);
    _load(restarted, 'account-a', 1);
    await restarted.settle();

    expect(online.pushed.single.single.mutationId, pendingBefore['mutationId']);
    expect(_queue(storage, 'account-a'), isEmpty);
    expect(restarted.status.phase, SyncPhase.synced);
    expect(_stateJson(storage, 'account-a')['cursor'], greaterThan(0));
    expect(_stateJson(storage, 'account-a')['receipts'], isNotEmpty);
  });

  test(
    'counter remains monotonic while unsent records are compacted',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final transport = _FakeSyncTransport()..unavailable = true;
      final controller = _controller(storage: storage, transport: transport);
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();

      await controller.enqueueAppearance(
        accountId: 'account-a',
        contextVersion: 1,
        settings: const AppearanceSettings(compactMode: true),
      );
      await controller.enqueueAppearance(
        accountId: 'account-a',
        contextVersion: 1,
        settings: const AppearanceSettings(reduceMotion: true),
      );
      await controller.settle();

      final state = _stateJson(storage, 'account-a');
      final queue = (state['queue'] as List).cast<Map>();
      expect(queue, hasLength(1));
      expect(state['counter'], 2);
      expect(queue.single['mutationId'], endsWith('000000000002'));
      expect((queue.single['payload'] as Map)['reduceMotion'], isTrue);
    },
  );

  test(
    'initial migration pulls remote settings before creating baseline',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId;
      var snapshot = const SyncLocalSnapshot(
        appearance: AppearanceSettings(compactMode: true),
        playback: PlaybackSettings(speed: 1.5),
      );
      final transport = _FakeSyncTransport()
        ..pullResults.add(
          CloudSyncPullResult(
            records: [
              _settingsRecord(
                type: CloudSyncRecordType.appearanceSettings,
                revision: 4,
                payload: const AppearanceSettings(reduceMotion: true).toJson(),
              ),
              _settingsRecord(
                type: CloudSyncRecordType.playbackSettings,
                revision: 5,
                payload: const PlaybackSettings(speed: 2).toJson(),
              ),
            ],
            nextRevision: 5,
          ),
        );
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        readSnapshot: () => snapshot,
        applyRecord: (record) async {
          applied.add(record);
          if (record.type == CloudSyncRecordType.appearanceSettings) {
            snapshot = SyncLocalSnapshot(
              appearance: AppearanceSettings.fromJson(record.payload),
              playback: snapshot.playback,
            );
          } else if (record.type == CloudSyncRecordType.playbackSettings) {
            snapshot = SyncLocalSnapshot(
              appearance: snapshot.appearance,
              playback: PlaybackSettings.fromJson(record.payload),
            );
          }
        },
      );
      addTearDown(controller.dispose);

      _load(controller, 'account-a', 1);
      await controller.settle();

      expect(applied, hasLength(2));
      expect(snapshot.appearance.reduceMotion, isTrue);
      expect(snapshot.playback.speed, 2);
      expect(
        transport.pushed,
        isEmpty,
        reason: 'remote settings must win bootstrap',
      );
      expect(_stateJson(storage, 'account-a')['migrated'], isTrue);
      expect(controller.status.phase, SyncPhase.synced);
    },
  );

  test(
    'late old-account acknowledgement cannot clear or apply its queue',
    () async {
      final oldMutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          counter: 1,
          queue: [oldMutation],
        )
        ..values[_stateKey('account-b')] = _state(migrated: true);
      final gate = Completer<void>();
      final transport = _FakeSyncTransport()..pushGate = gate;
      final applied = <CloudSyncRecord>[];
      var activeVersion = 1;
      final controller = _controller(
        storage: storage,
        transport: transport,
        activeVersion: () => activeVersion,
        applyRecord: (record) async => applied.add(record),
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
        controller.dispose();
      });

      _load(controller, 'account-a', 1);
      await _waitUntil(() => transport.pushCalls == 1);
      activeVersion = 2;
      _load(controller, 'account-b', 2);
      gate.complete();
      await controller.settle();

      expect(_queue(storage, 'account-a'), hasLength(1));
      expect(_queue(storage, 'account-b'), isEmpty);
      expect(applied, isEmpty);
      expect(controller.accountId, 'account-b');
    },
  );

  test(
    'expired authentication retains the queue and performs no retry',
    () async {
      final mutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          counter: 1,
          queue: [mutation],
        );
      final transport = _FakeSyncTransport()..expired = true;
      final controller = _controller(
        storage: storage,
        transport: transport,
        retryDelay: const Duration(milliseconds: 10),
      );
      addTearDown(controller.dispose);

      _load(controller, 'account-a', 1);
      await controller.settle();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(controller.status.phase, SyncPhase.expired);
      expect(_queue(storage, 'account-a'), hasLength(1));
      expect(transport.pushCalls, 1);
    },
  );

  test(
    'transient failure retries after reconnect and acknowledges once',
    () async {
      final mutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.favorite,
        entry: _entry,
      );
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(
          migrated: true,
          counter: 1,
          queue: [mutation],
        );
      final transport = _FakeSyncTransport()..unavailable = true;
      final controller = _controller(
        storage: storage,
        transport: transport,
        retryDelay: const Duration(milliseconds: 20),
      );
      addTearDown(controller.dispose);

      _load(controller, 'account-a', 1);
      await controller.settle();
      expect(controller.status.phase, SyncPhase.offline);
      transport.unavailable = false;
      await _waitUntil(() => transport.pushCalls >= 2);
      await controller.settle();

      expect(_queue(storage, 'account-a'), isEmpty);
      expect(controller.status.phase, SyncPhase.synced);
    },
  );

  test(
    'two-device merged acknowledgement replaces the local pending value',
    () async {
      final storage = _MemorySyncStorage()
        ..values['sync.device.v1'] = _deviceId
        ..values[_stateKey('account-a')] = _state(migrated: true);
      final mergedEntry = _entry.copyWith(
        positionSeconds: 360,
        durationSeconds: 1440,
        updatedAt: DateTime.utc(2026, 8, 8, 1),
      );
      final mergedMutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:$_deviceId:000000000001',
        type: CloudSyncRecordType.history,
        entry: mergedEntry,
      );
      final transport = _FakeSyncTransport()
        ..pushResults.add(
          CloudSyncPushResult(
            acknowledged: [_recordFromMutation(mergedMutation, 9)],
            nextRevision: 9,
          ),
        )
        ..remoteRecords.add(_recordFromMutation(mergedMutation, 9));
      final applied = <CloudSyncRecord>[];
      final controller = _controller(
        storage: storage,
        transport: transport,
        applyRecord: (record) async => applied.add(record),
      );
      addTearDown(controller.dispose);
      _load(controller, 'account-a', 1);
      await controller.settle();

      await controller.enqueueLibrary(
        accountId: 'account-a',
        contextVersion: 1,
        type: CloudSyncRecordType.history,
        entry: _entry,
      );
      await controller.settle();

      expect(applied, hasLength(2), reason: 'ack then idempotent pull');
      expect(applied.map((record) => record.payload['positionSeconds']), [
        360,
        360,
      ]);
      expect(_queue(storage, 'account-a'), isEmpty);
      expect(_stateJson(storage, 'account-a')['cursor'], 9);
    },
  );
}

List<CloudSyncRecord> _remoteFavorites(int count) => List.generate(
  count,
  (i) => _recordFromMutation(
    CloudSyncMutation.library(
      mutationId: 'sync:v1:remote-device:favorite-$i',
      type: CloudSyncRecordType.favorite,
      entry: _entry.copyWith(
        subject: _entry.subject.copyWith(stableKey: 'bangumi:${100 + i}'),
      ),
    ),
    i + 1,
  ),
);

SyncController _controller({
  required _MemorySyncStorage storage,
  required _FakeSyncTransport transport,
  int Function()? activeVersion,
  SyncLocalSnapshot Function()? readSnapshot,
  Future<void> Function(CloudSyncRecord)? applyRecord,
  Future<void> Function(Iterable<CloudSyncRecord>)? applyLibraryRecords,
  Duration retryDelay = const Duration(days: 1),
}) => SyncController(
  isContextCurrent: (version) => version == (activeVersion?.call() ?? 1),
  cloudTransport: transport,
  storage: storage,
  readLocalSnapshot: readSnapshot ?? () => const SyncLocalSnapshot(),
  applyRecord: applyRecord ?? (_) async {},
  applyLibraryRecords: applyLibraryRecords,
  publishStatus: (_) {},
  operationTimeout: const Duration(seconds: 1),
  retryDelay: retryDelay,
);

void _load(SyncController controller, String accountId, int contextVersion) {
  controller.loadForAccount(
    accountId: accountId,
    contextVersion: contextVersion,
  );
}

class _LocalLibraryStore implements BatchStore {
  final values = <String, Object?>{};
  int writes = 0;
  int failures = 0;
  @override
  Object? get(String key) => values[key];
  @override
  Future<void> putAll(Map<String, Object?> changes) async {
    writes++;
    if (failures > 0) {
      failures--;
      throw StateError('synthetic disk failure');
    }
    values.addAll(changes);
  }
}

class _MemorySyncStorage implements ValueStore {
  final values = <String, Object?>{};
  bool failWrites = false;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    if (failWrites) throw StateError('storage unavailable');
    values[key] = value;
  }
}

class _PositionStorage extends _MemorySyncStorage {
  _PositionStorage(this.faults);

  final int faults;
  final attempts = <Map>[];
  final serialized = <String>[];
  void Function()? onWrite;

  @override
  Future<void> put(String key, Object? value) async {
    if (value is Map && (value['queue'] as List).isNotEmpty) {
      attempts.add(value);
      serialized.add(jsonEncode(value));
      onWrite?.call();
      if (attempts.length <= faults) {
        throw StateError('interrupted position write');
      }
    }
    await super.put(key, value);
  }
}

class _GatedSyncStorage extends _MemorySyncStorage {
  final started = Completer<void>();
  final release = Completer<void>();
  bool failNext = false;
  bool succeedInstead = false;

  @override
  Future<void> put(String key, Object? value) async {
    if (failNext) {
      failNext = false;
      started.complete();
      await release.future;
      if (!succeedInstead) throw StateError('storage interrupted');
    }
    await super.put(key, value);
  }
}

class _FakeSyncTransport implements CloudSyncTransport {
  final pushed = <List<CloudSyncMutation>>[];
  final pullResults = <CloudSyncPullResult>[];
  final remoteRecords = <CloudSyncRecord>[];
  final afterRevisions = <int>[];
  Object? pullFailure;
  final pushResults = <CloudSyncPushResult>[];
  bool unavailable = false;
  bool loseNextPushResponse = false;
  bool expired = false;
  Completer<void>? pushGate;
  int pushCalls = 0;
  int maxBatch = 100;
  int pullCalls = 0;
  int _revision = 0;

  @override
  Future<CloudSyncPushResult> push(List<CloudSyncMutation> mutations) async {
    pushCalls++;
    if (mutations.length > maxBatch) throw const CloudSyncPageTooLarge();
    if (expired) throw const CloudSyncAuthenticationException();
    if (unavailable) throw const CloudSyncUnavailableException();
    final gate = pushGate;
    if (gate != null) await gate.future;
    pushed.add(List<CloudSyncMutation>.from(mutations));
    final CloudSyncPushResult result;
    if (pushResults.isNotEmpty) {
      result = pushResults.removeAt(0);
    } else {
      final records = mutations
          .map((item) => _recordFromMutation(item, ++_revision))
          .toList(growable: false);
      result = CloudSyncPushResult(
        acknowledged: records,
        nextRevision: records.last.serverRevision,
      );
    }
    if (loseNextPushResponse) {
      loseNextPushResponse = false;
      throw const CloudSyncUnavailableException();
    }
    return result;
  }

  @override
  Future<CloudSyncPullResult> pull({
    required int afterRevision,
    int limit = 200,
  }) async {
    pullCalls++;
    afterRevisions.add(afterRevision);
    final failure = pullFailure;
    if (failure != null) throw failure;
    if (expired) throw const CloudSyncAuthenticationException();
    if (unavailable) throw const CloudSyncUnavailableException();
    if (pullResults.isNotEmpty) return pullResults.removeAt(0);
    final records =
        (remoteRecords
                .where((record) => record.serverRevision > afterRevision)
                .toList()
              ..sort((a, b) => a.serverRevision.compareTo(b.serverRevision)))
            .take(limit)
            .toList();
    return CloudSyncPullResult(
      records: records,
      nextRevision: records.isEmpty
          ? afterRevision
          : records.last.serverRevision,
    );
  }
}

CloudSyncRecord _recordFromMutation(CloudSyncMutation mutation, int revision) =>
    CloudSyncRecord.fromJson({
      'type': mutation.type.wireName,
      'record_id': mutation.recordId,
      'payload': mutation.payload,
      'deleted': mutation.deleted,
      'client_mutation_id': mutation.mutationId,
      'server_revision': revision,
    });

CloudSyncRecord _settingsRecord({
  required CloudSyncRecordType type,
  required int revision,
  required Map<String, dynamic> payload,
}) => CloudSyncRecord.fromJson({
  'type': type.wireName,
  'record_id': type == CloudSyncRecordType.appearanceSettings
      ? 'settings:appearance'
      : 'settings:playback',
  'payload': payload,
  'deleted': false,
  'client_mutation_id': 'sync:v1:remote-device:$revision',
  'server_revision': revision,
});

Map<String, dynamic> _state({
  required bool migrated,
  int counter = 0,
  int cursor = 0,
  List<CloudSyncMutation> queue = const [],
}) => {
  'schemaVersion': 1,
  'migrated': migrated,
  'cursor': cursor,
  'counter': counter,
  'queue': queue.map((item) => item.toJson()).toList(),
  'receipts': <Object?>[],
};

Map<String, dynamic> _stateJson(_MemorySyncStorage storage, String accountId) =>
    (storage.values[_stateKey(accountId)]! as Map).cast<String, dynamic>();

List<Map<String, dynamic>> _queue(
  _MemorySyncStorage storage,
  String accountId,
) => (_stateJson(storage, accountId)['queue'] as List)
    .map((item) => (item as Map).cast<String, dynamic>())
    .toList();

String _stateKey(String accountId) => 'account.$accountId.syncState.v1';

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for sync.');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

const _deviceId = '0123456789abcdef0123456789abcdef';

final _entry = LibraryEntry(
  subject: const AnimeSubject(
    id: 1,
    title: 'Test subject',
    originalTitle: 'Test subject',
    summary: '',
    coverUrl: null,
    bannerUrl: null,
    date: '2026-08-08',
    platform: 'TV',
    language: 'ja',
    region: 'JP',
    status: 'airing',
    categories: [],
    tags: [],
    totalEpisodes: 12,
    source: 'bangumi',
  ),
  episode: const AnimeEpisode(
    id: 101,
    subjectId: 1,
    number: 1,
    title: 'Episode 1',
    airdate: '2026-08-08',
    duration: '24:00',
    description: '',
  ),
  updatedAt: DateTime.utc(2026, 8, 8),
  positionSeconds: 120,
  durationSeconds: 1440,
);
