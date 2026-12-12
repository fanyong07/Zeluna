import 'dart:async';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'numeric id changes preserve resume while distinct stable keys stay separate',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final reindexed = AnimeEpisode.fromJson({
        ..._episode.toJson(subjectKey: _subject.identityKey),
        'id': 999,
      });
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        reindexed,
        position: const Duration(seconds: 120),
        duration: const Duration(seconds: 600),
      );
      await controller.addHistory(_subject, reindexed);
      expect(controller.snapshot.history.single.positionSeconds, 120);
      expect(
        controller.snapshot.history.single.resumePositionFor(_episode),
        const Duration(seconds: 120),
      );
      final other = AnimeEpisode.fromJson({
        ...reindexed.toJson(),
        'stableKey': 'other-episode',
      });
      expect(
        controller.snapshot.history.single.resumePositionFor(other),
        Duration.zero,
      );
      await controller.addHistory(_subject, other);
      expect(controller.snapshot.history.single.positionSeconds, 0);
    },
  );

  test(
    'remote progress keeps a single latest episode and never rewinds on replay',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.addHistory(_subject, _episode);
      final episode2 = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'id': 102,
        'stableKey': 'episode:2',
        'number': 2,
      });
      final latest = _entry.copyWith(
        episode: episode2,
        positionSeconds: 180,
        durationSeconds: 1200,
        updatedAt: DateTime.utc(2026, 8, 3),
      );
      await controller.applyRemoteRecord(
        _remote(CloudSyncRecordType.playbackPosition, latest),
      );
      expect(controller.snapshot.history, hasLength(1));
      await controller.applyRemoteRecord(
        _remote(
          CloudSyncRecordType.playbackPosition,
          _entry.copyWith(
            episode: _episode,
            positionSeconds: 90,
            durationSeconds: 1200,
          ),
        ),
      );
      await controller.applyRemoteRecord(
        _remote(
          CloudSyncRecordType.history,
          _entry.copyWith(episode: _episode),
        ),
      );
      expect(controller.snapshot.history.single.episode?.number, 2);
      expect(controller.snapshot.history.single.positionSeconds, 180);
      expect(
        storage.entriesFor('account-a', 'history').single['positionSeconds'],
        180,
      );
    },
  );

  for (final type in [
    CloudSyncRecordType.favorite,
    CloudSyncRecordType.following,
  ]) {
    test(
      'remote $type does not truncate a collection at the history limit',
      () async {
        final storage = _MemoryLibraryStorage();
        final key = type == CloudSyncRecordType.favorite
            ? 'favorites'
            : 'following';
        storage.values[AccountController.libraryKeyFor('account-a', key)] = [
          for (var i = 0; i < 81; i++)
            _entry
                .copyWith(subject: _subject.copyWith(stableKey: 'distinct:$i'))
                .toJson(),
        ];
        final controller = _controller(storage);
        addTearDown(controller.dispose);
        await controller.loadForAccount(
          accountId: 'account-a',
          contextVersion: 1,
        );
        await controller.applyRemoteRecord(_remote(type, _entry));
        expect(storage.entriesFor('account-a', key), hasLength(82));
      },
    );
  }

  test('first nullable history persists a detail-only entry', () async {
    final storage = _MemoryLibraryStorage();
    final journal = <LibraryEntry>[];
    final controller = LibraryController(
      storage: storage,
      publishSnapshot: (_) {},
      syncHistory: (_, _, episode) async {
        expect(episode, isNull);
        expect(storage.entriesFor('account-a', 'history'), hasLength(1));
      },
      writeCloudMutation: (context, type, entry, {required deleted}) async {
        expect(context.accountId, 'account-a');
        expect(type, CloudSyncRecordType.history);
        expect(deleted, isFalse);
        expect(
          storage.entriesFor('account-a', 'history'),
          isEmpty,
          reason: 'journal precedes local snapshot persistence',
        );
        journal.add(entry);
        return true;
      },
      now: () => DateTime.utc(2026, 8, 2, 12),
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);

    expect(await controller.addHistory(_subject, null), isTrue);

    final entry = controller.snapshot.history.single;
    expect(entry.episode, isNull);
    expect(entry.positionSeconds, 0);
    expect(entry.durationSeconds, 0);
    expect(entry.note, '打开详情');
    expect(journal.single.toJson(), entry.toJson());
    expect(storage.entriesFor('account-a', 'history').single, entry.toJson());
  });

  test(
    'repeated nullable history stays isolated from guest and other accounts',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: null, contextVersion: 1);
      expect(await controller.addHistory(_subject, null), isTrue);
      expect(await controller.addHistory(_subject, null), isTrue);
      expect(controller.snapshot.history, hasLength(1));
      final guestHistory = List<Object?>.from(
        storage.values['history']! as List,
      );

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 2,
      );
      expect(controller.snapshot.history, isEmpty);
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 120),
        duration: const Duration(seconds: 600),
      );
      await controller.addHistory(_subject, null);
      await controller.addHistory(_subject, null);
      final detail = controller.snapshot.history.single;
      expect(detail.episode, isNull);
      expect(
        detail.positionSeconds,
        0,
        reason: 'a different episode must not inherit progress',
      );
      expect(detail.durationSeconds, 0);
      expect(storage.values['history'], guestHistory);
      expect(
        storage.entriesFor('account-a', 'history').single,
        detail.toJson(),
      );

      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 3,
      );
      expect(controller.snapshot.history, isEmpty);
      expect(storage.entriesFor('account-b', 'history'), isEmpty);
      await controller.loadForAccount(accountId: null, contextVersion: 4);
      expect(controller.snapshot.history.single.episode, isNull);
      expect(controller.snapshot.history.single.toJson(), guestHistory.single);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 5,
      );
      expect(controller.snapshot.history.single.toJson(), detail.toJson());
    },
  );

  test(
    'non-null history preserves same-episode resume and resets another episode',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 120),
        duration: const Duration(seconds: 600),
      );
      await controller.addHistory(_subject, _episode);
      final resumed = controller.snapshot.history.single;
      expect(resumed.episode?.id, _episode.id);
      expect(resumed.positionSeconds, 120);
      expect(resumed.durationSeconds, 600);
      expect(
        storage.entriesFor('account-a', 'history').single,
        resumed.toJson(),
      );

      const otherEpisode = AnimeEpisode(
        id: 102,
        subjectId: 1,
        number: 2,
        title: '第二集',
        airdate: '2026-01-08',
        duration: '24:00',
        description: '',
      );
      await controller.addHistory(_subject, otherEpisode);
      final changed = controller.snapshot.history.single;
      expect(changed.episode?.id, 102);
      expect(changed.positionSeconds, 0);
      expect(changed.durationSeconds, 0);
      expect(
        storage.entriesFor('account-a', 'history').single,
        changed.toJson(),
      );
    },
  );

  test(
    'concurrent mutations serialize and remain isolated by account',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final added = controller.toggleFavorite(_subject);
      final removed = controller.toggleFavorite(_subject);
      expect(await added, isTrue);
      expect(await removed, isFalse);
      expect(controller.snapshot.favorites, isEmpty);

      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      expect(controller.snapshot.favorites, isEmpty);
      expect(await controller.toggleFavorite(_subject), isTrue);
      expect(storage.entriesFor('account-a', 'favorites'), isEmpty);
      expect(storage.entriesFor('account-b', 'favorites'), hasLength(1));
    },
  );

  test(
    'an in-flight write keeps its captured scope during account loading',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(() {
        storage.releaseWrite();
        controller.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      storage.blockNextWrite();
      final mutation = controller.toggleFollowing(_subject);
      await _waitUntil(() => storage.blockedKey != null);
      expect(storage.blockedKey, 'account.account-a.following');

      final load = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      await _flushAsync();
      storage.releaseWrite();

      await expectLater(mutation, throwsA(isA<AccountException>()));
      await load;
      expect(storage.entriesFor('account-a', 'following'), hasLength(1));
      expect(storage.entriesFor('account-b', 'following'), isEmpty);
      expect(controller.snapshot.following, isEmpty);
    },
  );

  test(
    'history progress persists and near-complete playback resets to zero',
    () async {
      final storage = _MemoryLibraryStorage();
      final syncContexts = <LibraryMutationContext>[];
      final controller = LibraryController(
        storage: storage,
        publishSnapshot: (_) {},
        syncHistory: (context, _, _) async => syncContexts.add(context),
        now: () => DateTime.utc(2026, 8, 2, 12),
      );
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 7,
      );
      expect(await controller.addHistory(_subject, _episode), isTrue);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 120),
        duration: const Duration(seconds: 600),
      );
      expect(controller.snapshot.history.single.positionSeconds, 120);

      expect(await controller.addHistory(_subject, _episode), isTrue);
      expect(
        controller.snapshot.history.single.positionSeconds,
        120,
        reason: '同一集首帧刷新历史时不应清空已保存的续播位置',
      );

      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 590),
        duration: const Duration(seconds: 600),
      );
      expect(controller.snapshot.history.single.positionSeconds, 0);
      expect(syncContexts, hasLength(2));
      expect(
        syncContexts.every((item) => item.accountId == 'account-a'),
        isTrue,
      );
      expect(syncContexts.every((item) => item.contextVersion == 7), isTrue);
      expect(
        LibraryEntry.fromJson(
          storage.entriesFor('account-a', 'history').single,
        ).positionSeconds,
        0,
      );
    },
  );

  test(
    'startup skips malformed rows without rewriting persisted data',
    () async {
      final storage = _MemoryLibraryStorage();
      final key = AccountController.libraryKeyFor('account-a', 'favorites');
      final malformed = <String, Object?>{'unexpected': true};
      storage.values[key] = [malformed, _entry.toJson()];
      final controller = _controller(storage);
      addTearDown(controller.dispose);

      final snapshot = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      expect(snapshot.favorites, hasLength(1));
      expect(snapshot.favorites.single.subject.title, _subject.title);
      expect(storage.writeKeys, isEmpty);
      expect((storage.values[key] as List).first, malformed);
    },
  );

  test(
    'cloud journal precedes local write and remote merge creates no echo',
    () async {
      final storage = _MemoryLibraryStorage();
      final mutations = <CloudSyncMutation>[];
      var counter = 0;
      final controller = LibraryController(
        storage: storage,
        publishSnapshot: (_) {},
        syncHistory: (_, _, _) async {},
        writeCloudMutation: (context, type, entry, {required deleted}) async {
          expect(
            storage.entriesFor('account-a', 'favorites'),
            mutations.isEmpty ? isEmpty : hasLength(1),
          );
          final mutation = CloudSyncMutation.library(
            mutationId: 'sync:v1:test-device:${++counter}'.padRight(24, '0'),
            type: type,
            entry: entry,
            deleted: deleted,
          );
          mutations.add(mutation);
          return true;
        },
        now: () => DateTime.utc(2026, 8, 2, 12),
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );

      await controller.toggleFavorite(_subject);
      expect(mutations, hasLength(1));
      expect(storage.entriesFor('account-a', 'favorites'), hasLength(1));

      final remoteEntry = LibraryEntry(
        subject: _subject.copyWith(status: '完结'),
        updatedAt: DateTime.utc(2026, 8, 3),
      );
      final remoteMutation = CloudSyncMutation.library(
        mutationId: 'sync:v1:remote-device:00000001',
        type: CloudSyncRecordType.favorite,
        entry: remoteEntry,
      );
      await controller.applyRemoteRecord(
        CloudSyncRecord.fromJson({
          'type': remoteMutation.type.wireName,
          'record_id': remoteMutation.recordId,
          'payload': remoteMutation.payload,
          'deleted': false,
          'client_mutation_id': remoteMutation.mutationId,
          'server_revision': 7,
        }),
      );

      expect(mutations, hasLength(1), reason: 'pull merge must not echo');
      expect(controller.snapshot.favorites.single.subject.status, '完结');
      expect(
        LibraryEntry.fromJson(
          storage.entriesFor('account-a', 'favorites').single,
        ).subject.status,
        '完结',
      );

      expect(await controller.toggleFavorite(_subject), isFalse);
      expect(mutations, hasLength(2));
      expect(mutations.last.deleted, isTrue);
      expect(storage.entriesFor('account-a', 'favorites'), isEmpty);
    },
  );
}

CloudSyncRecord _remote(CloudSyncRecordType type, LibraryEntry entry) {
  const id = 'sync:v1:remote-device:00000001';
  final mutation = type == CloudSyncRecordType.playbackPosition
      ? CloudSyncMutation.playbackPosition(mutationId: id, entry: entry)
      : CloudSyncMutation.library(mutationId: id, type: type, entry: entry);
  return CloudSyncRecord.fromJson({
    'type': type.wireName,
    'record_id': mutation.recordId,
    'payload': mutation.payload,
    'deleted': false,
    'client_mutation_id': id,
    'server_revision': 1,
  });
}

LibraryController _controller(_MemoryLibraryStorage storage) =>
    LibraryController(
      storage: storage,
      publishSnapshot: (_) {},
      syncHistory: (_, _, _) async {},
      now: () => DateTime.utc(2026, 8, 2, 12),
    );

final class _MemoryLibraryStorage implements LibraryStorage {
  final Map<String, Object?> values = {};
  final List<String> writeKeys = [];
  Completer<void>? _nextGate;
  Completer<void>? _activeGate;
  String? blockedKey;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    writeKeys.add(key);
    final gate = _nextGate;
    if (gate != null) {
      _nextGate = null;
      _activeGate = gate;
      blockedKey = key;
      await gate.future;
      _activeGate = null;
      blockedKey = null;
    }
    values[key] = value;
  }

  void blockNextWrite() => _nextGate = Completer<void>();

  void releaseWrite() {
    final gate = _activeGate ?? _nextGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    _nextGate = null;
  }

  List<Map<String, dynamic>> entriesFor(String accountId, String kind) {
    final value = values[AccountController.libraryKeyFor(accountId, kind)];
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList(growable: false);
  }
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

final _entry = LibraryEntry(
  subject: _subject,
  updatedAt: DateTime.utc(2026, 8, 1),
);
