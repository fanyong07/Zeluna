import 'dart:async';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/library/following_update_tracker.dart';
import 'package:anime/src/recommendations/recommendation_home_composer.dart';
import 'package:anime/src/recommendations/recommendation_models.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'old imported history and unknown-duration real resume belong to separate timelines',
    () async {
      final store = _MemoryLibraryStorage();
      final legacy = _entry.copyWith(
        episode: AnimeEpisode.fromJson({'id': -4, 'subjectId': 1, 'number': 4}),
        watchStage: EpisodeWatchStage.imported,
      );
      store.values['account.a.history'] = [legacy.toJson()];
      final library = _controller(store);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      expect(await library.importWatching([(_subject, 4)], 1), (1, 0));
      expect(library.snapshot.history.single.updatedAt, legacy.updatedAt);
      expect(library.snapshot.history.single.episode?.id, -4);
      await library.addHistory(_subject, _episode);
      await library.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 43),
        duration: Duration.zero,
      );
      await library.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(
        await library.importWatching([
          (_subject, 7),
          (_subject, 2),
          (_subject, 7),
        ], 2),
        (0, 1),
      );
      expect(library.snapshot.following.single.episode?.number, 7);
      expect(library.snapshot.history.single.positionSeconds, 43);
      expect(library.snapshot.history.single.episode?.id, _episode.id);
      await library.clear('history');
      await library.loadForAccount(accountId: 'a', contextVersion: 3);
      expect(library.snapshot.history, isEmpty);
      expect(await library.importWatching([(_subject, 7)], 3), (0, 0));
      expect(library.snapshot.history, isEmpty);
      expect(library.snapshot.following.single.episode?.number, 7);
    },
  );

  test(
    'same episode without duration never loses actual position on import',
    () async {
      final store = _MemoryLibraryStorage();
      final library = _controller(store);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      await library.addHistory(_subject, _episode);
      await library.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 42),
        duration: Duration.zero,
      );
      expect(await library.importWatching([(_subject, 1)], 1), (1, 1));
      expect(await library.importWatching([(_subject, 1)], 1), (0, 0));
      expect(library.snapshot.history.single.positionSeconds, 42);
    },
  );

  test(
    'follow status combines imported prefix with distinct aired checkpoints',
    () {
      final second = AnimeEpisode.fromJson({
        'id': 102,
        'subjectId': 1,
        'number': 2,
      });
      final fourth = AnimeEpisode.fromJson({
        'id': 104,
        'subjectId': 1,
        'number': 4,
      });
      final imported = _entry.copyWith(
        episode: second,
        watchStage: EpisodeWatchStage.imported,
      );
      final active = _entry.copyWith(
        episode: fourth,
        watchStage: EpisodeWatchStage.completed,
      );
      final history = active.copyWith(
        previousEpisodes: {active.checkpointKey(second): active.checkpoint},
      );
      final status = computeFollowingUpdateStatus(
        followingEntry: imported,
        historyEntry: history,
        airedKeys: {
          active.checkpointKey(_episode): 1,
          active.checkpointKey(second): 2,
          'gap': 3,
          active.checkpointKey(fourth): 4,
        },
        latestAiredEpisodeOverride: 4,
      );
      expect(status.watchedCount, 3);
      expect(status.unwatchedCount, 1);
    },
  );

  test(
    '160 real works retain their own resume, then oldest expires per account',
    () async {
      final store = _MemoryLibraryStorage();
      final library = _controller(store);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      Future<void> play(int id) async {
        final subject = AnimeSubject.fromJson({'title': 'Work $id', 'id': id});
        final episode = AnimeEpisode.fromJson({
          'subjectId': id,
          'id': id + 1000,
          'number': 1,
        });
        await library.addHistory(subject, episode);
        await library.updatePlaybackProgress(
          subject,
          episode,
          position: Duration(seconds: id + 5),
          duration: const Duration(minutes: 24),
        );
      }

      for (var i = 1; i <= 160; i++) {
        await play(i);
      }
      await library.loadForAccount(accountId: 'b', contextVersion: 2);
      expect(library.snapshot.history, isEmpty);
      await library.loadForAccount(accountId: 'a', contextVersion: 3);
      final rows = library.snapshot.history;
      expect(rows, hasLength(160));
      expect(rows.last.positionSeconds, 6);
      expect(rows.first.positionSeconds, 165);
      await play(161);
      expect(library.snapshot.history, hasLength(160));
      expect(library.snapshot.history.last.subject.id, 2);
      expect(library.snapshot.history.last.positionSeconds, 7);
    },
  );

  test(
    'a v1 following count survives a plain echo, old history and restart',
    () async {
      final store = _MemoryLibraryStorage();
      final library = _controller(store);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      await library.addHistory(_subject, _episode);
      final imported = _entry.copyWith(
        episode: AnimeEpisode.fromJson({'id': -6, 'number': 6, 'subjectId': 1}),
        watchStage: EpisodeWatchStage.imported,
      );
      await library.applyRemoteRecord(
        _remote(CloudSyncRecordType.following, imported),
      );
      await library.applyRemoteRecord(
        _remote(CloudSyncRecordType.following, _entry),
      );
      await library.loadForAccount(accountId: 'a', contextVersion: 2);
      final follow = library.snapshot.following.single;
      expect(follow.watchStage, EpisodeWatchStage.imported);
      expect(follow.episode?.number, 6);
      final status = computeFollowingUpdateStatus(
        followingEntry: follow,
        historyEntry: library.snapshot.history.single,
      );
      expect(status.watchedEpisode, 6);
      expect(status.unwatchedCount, 6);
      expect(library.snapshot.history.single.episode!.id, _episode.id);
      await library.applyRemoteRecord(
        _remote(CloudSyncRecordType.following, _entry, deleted: true),
      );
      expect(library.snapshot.following, isEmpty);
    },
  );

  test(
    '40 simulated hours, 100 episodes, 9600 v1 echoes, 200 full writes',
    () async {
      final store = _MemoryLibraryStorage();
      var elapsed = Duration.zero;
      final library = LibraryController(
        storage: store,
        publishSnapshot: (_) {},
        now: () => DateTime.utc(2026, 1, 1).add(elapsed),
      );
      addTearDown(library.dispose);
      var version = 1;
      await library.loadForAccount(accountId: 'a', contextVersion: version);
      final episodes = <AnimeEpisode>[];
      for (var i = 0; i < 100; i++) {
        final local = i % 10 + 1;
        final episode = AnimeEpisode.fromJson({
          'subjectId': _subject.id,
          'title': 'Fixture $i',
          'id': 100 + local,
          'number': local,
          'seasonNumber': i ~/ 10 + 1,
          'seasonEpisodeNumber': local,
        });
        episodes.add(episode);
        await library.addHistory(_subject, episode);
        for (var tick = 1; tick <= 96; tick++) {
          elapsed += const Duration(seconds: 15);
          await library.updatePlaybackProgress(
            _subject,
            episode,
            expectedContextVersion: version,
            position: Duration(seconds: tick * 15),
            duration: const Duration(minutes: 24),
          );
          final echo = _remote(
            CloudSyncRecordType.playbackPosition,
            library.snapshot.history.single,
          );
          await library.applyRemoteRecord(echo);
        }
        if (elapsed == const Duration(hours: 24)) {
          final oldVersion = version;
          await library.loadForAccount(
            accountId: 'b',
            contextVersion: ++version,
          );
          await library.updatePlaybackProgress(
            _subject,
            episode,
            expectedContextVersion: oldVersion,
            position: const Duration(seconds: 120),
            duration: const Duration(minutes: 24),
          );
          expect(library.snapshot.history, isEmpty);
          await library.loadForAccount(
            accountId: 'a',
            contextVersion: ++version,
          );
        }
      }
      await library.loadForAccount(accountId: 'a', contextVersion: ++version);
      final latest = library.snapshot.history.single;
      expect(latest.previousEpisodes, hasLength(99));
      for (final episode in episodes) {
        expect(
          latest.checkpointFor(episode)?.stage,
          EpisodeWatchStage.completed,
        );
      }
      final fullWrites = store.writeKeys
          .where((k) => k == 'account.a.history')
          .length;
      // First frame + completion only. No full rewrite for each acknowledgement.
      expect(fullWrites, 200);
      expect(store.values, hasLength(2));
    },
  );

  test(
    'local legacy playback cannot steal a qualified season resume point',
    () async {
      final library = _controller(_MemoryLibraryStorage());
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final qualified = _episode.withSeasonMetadata(season: 2, local: 1);
      await library.addHistory(_subject, qualified);
      await library.updatePlaybackProgress(
        _subject,
        qualified,
        position: const Duration(seconds: 76),
        duration: const Duration(minutes: 18),
      );
      final seasonOnly = _episode.withSeasonMetadata(season: 2);
      for (final (legacy, seconds) in [(_episode, 39), (seasonOnly, 21)]) {
        await library.addHistory(_subject, legacy);
        expect(library.snapshot.history.single.positionSeconds, 0);
        await library.updatePlaybackProgress(
          _subject,
          legacy,
          position: Duration(seconds: seconds),
          duration: const Duration(minutes: 18),
        );
        await library.loadForAccount(accountId: 'a', contextVersion: 2);
        final row = library.snapshot.history.single;
        expect(row.resumePositionFor(qualified).inSeconds, 76);
        expect(row.resumePositionFor(legacy).inSeconds, seconds);
        await library.addHistory(_subject, qualified);
        expect(library.snapshot.history.single.positionSeconds, 76);
      }
      final saved = library.snapshot.history.single;
      expect(saved.resumePositionFor(_episode).inSeconds, 39);
      expect(saved.resumePositionFor(seasonOnly).inSeconds, 21);
    },
  );

  test(
    'same season and shared id cannot absorb a tick with missing local number',
    () async {
      final library = _controller(_MemoryLibraryStorage());
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final qualified = _episode.withSeasonMetadata(season: 2, local: 1);
      final partial = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'seasonNumber': 2,
      });
      await library.addHistory(_subject, qualified);
      await library.updatePlaybackProgress(
        _subject,
        partial,
        position: const Duration(seconds: 71),
        duration: const Duration(minutes: 18),
      );
      expect(library.snapshot.history.single.positionSeconds, 0);
    },
  );

  test(
    'equivalent position echoes preserve the compact history checkpoint',
    () async {
      final store = _MemoryLibraryStorage();
      final library = _controller(store);
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      await library.addHistory(_subject, _episode);
      await library.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 60),
        duration: const Duration(minutes: 18),
      );
      final before = library.snapshot;
      store.writeKeys.clear();
      final echo = _remote(
        CloudSyncRecordType.playbackPosition,
        before.history.single,
      );
      await library.applyRemoteRecords([echo, echo]);
      expect(store.writeKeys, isEmpty);
      expect(library.snapshot, same(before));
      await library.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(library.snapshot.history.single.positionSeconds, 60);
    },
  );

  test(
    'unqualified and partial updates cannot replace the only precise season',
    () async {
      final library = _controller(_MemoryLibraryStorage());
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final exact = _episode.withSeasonMetadata(season: 2, local: 1);
      await library.addHistory(_subject, exact);
      await library.updatePlaybackProgress(
        _subject,
        exact,
        position: const Duration(seconds: 76),
        duration: const Duration(minutes: 18),
      );
      final incoming = _entry.copyWith(
        episode: _episode,
        positionSeconds: 39,
        durationSeconds: 1080,
        updatedAt: DateTime.utc(2027),
      );
      for (final coords in [
        null,
        {'seasonNumber': 2},
        {'seasonEpisodeNumber': 1},
      ]) {
        await library.applyRemoteRecord(
          _remote(
            CloudSyncRecordType.playbackPosition,
            incoming,
            coordinates: coords,
          ),
        );
        await library.loadForAccount(accountId: 'a', contextVersion: 2);
        final saved = library.snapshot.history.single;
        expect(saved.resumePositionFor(exact).inSeconds, 76);
        expect(saved.episode?.seasonNumber, 2);
        expect(saved.episode?.seasonEpisodeNumber, 1);
      }
      await library.applyRemoteRecord(
        _remote(
          CloudSyncRecordType.playbackPosition,
          incoming,
          coordinates: {'seasonNumber': 2, 'seasonEpisodeNumber': 1},
        ),
      );
      expect(
        library.snapshot.history.single.resumePositionFor(exact).inSeconds,
        39,
      );
    },
  );

  test(
    'missing season in a late legacy position cannot overwrite a known season',
    () async {
      final library = _controller(_MemoryLibraryStorage());
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final first = _episode.withSeasonMetadata(season: 1, local: 1);
      final second = _episode.withSeasonMetadata(season: 2, local: 1);
      Future<void> save(AnimeEpisode ep, int time) async {
        await library.addHistory(_subject, ep);
        await library.updatePlaybackProgress(
          _subject,
          ep,
          position: Duration(seconds: time),
          duration: const Duration(minutes: 18),
        );
      }

      await save(first, 12);
      await save(second, 42);
      await library.applyRemoteRecord(
        _remote(
          CloudSyncRecordType.playbackPosition,
          _entry.copyWith(
            episode: _episode,
            updatedAt: DateTime.utc(2027),
            positionSeconds: 104,
            durationSeconds: 600,
          ),
        ),
      );
      await library.loadForAccount(accountId: 'a', contextVersion: 2);
      final row = library.snapshot.history.single;
      expect(row.resumePositionFor(first).inSeconds, 12);
      expect(row.resumePositionFor(second).inSeconds, 42);
    },
  );

  for (final action in ['retry', 'clear', 'switch']) {
    test(
      'failed first-frame storage recovers only its own current episode ($action)',
      () async {
        final store = _MemoryLibraryStorage();
        final library = _controller(store);
        addTearDown(library.dispose);
        await library.loadForAccount(accountId: null, contextVersion: 1);
        store.failNextWrite = true;
        await expectLater(
          library.addHistory(_subject, _episode),
          throwsStateError,
        );
        if (action == 'clear') await library.clear('history');
        if (action == 'switch') {
          await library.addHistory(
            _subject,
            _episode.withSeasonMetadata(season: 2, local: 1),
          );
        }
        await library.updatePlaybackProgress(
          _subject,
          _episode,
          expectedContextVersion: 1,
          position: const Duration(seconds: 30),
          duration: const Duration(minutes: 18),
        );
        await library.loadForAccount(accountId: null, contextVersion: 2);
        if (action == 'clear') {
          expect(library.snapshot.history, isEmpty);
        } else {
          final row = library.snapshot.history.single;
          expect(row.positionSeconds, action == 'retry' ? 30 : 0);
          expect(row.episode?.seasonNumber, action == 'switch' ? 2 : null);
        }
      },
    );
  }

  test(
    'short durations use precise progress and true EOF even below one second',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 5),
        duration: const Duration(milliseconds: 5990),
      );
      final partial = controller.snapshot.history.single;
      expect(partial.positionSeconds, 5);
      expect(partial.watchStage, EpisodeWatchStage.watching);
      expect(
        inferHistoryRecommendationEventType(partial),
        RecommendationEventType.effectiveWatch,
      );
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(milliseconds: 950),
        duration: const Duration(milliseconds: 950),
      );
      final ended = controller.snapshot.history.single;
      expect(ended.watchStage, EpisodeWatchStage.completed);
      expect(ended.positionSeconds, 0);
      expect(
        CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:short-episode:00000002',
          entry: ended,
        ).payload['completed'],
        isTrue,
      );
    },
  );

  test(
    'failed local changes keep the published library and remain retryable',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      storage.failNextWrite = true;
      await expectLater(
        controller.addHistory(_subject, _episode),
        throwsStateError,
      );
      expect(controller.snapshot.history, isEmpty);
      await controller.addHistory(_subject, _episode);
      storage.failNextWrite = true;
      await expectLater(controller.clear('history'), throwsStateError);
      expect(controller.snapshot.history.single.episode, _episode);
      await controller.clear('history');
      expect(controller.snapshot.history, isEmpty);
      storage.failNextWrite = true;
      await expectLater(
        controller.addImageFavorite(_subject),
        throwsStateError,
      );
      expect(controller.snapshot.imageFavorites, isEmpty);
      storage.failNextWrite = true;
      await expectLater(
        controller.submitFeedback(title: 'alpha', content: 'sample'),
        throwsStateError,
      );
      expect(controller.snapshot.feedbacks, isEmpty);
    },
  );

  test(
    'one cloud page commits all collections together and can retry after failure',
    () async {
      final storage = _MemoryLibraryStorage();
      var publications = 0;
      final controller = LibraryController(
        storage: storage,
        publishSnapshot: (_) => publications++,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final records = [
        for (final type in [
          CloudSyncRecordType.favorite,
          CloudSyncRecordType.following,
          CloudSyncRecordType.history,
        ])
          _remote(type, _entry),
      ];
      storage.failNextWrite = true;
      await expectLater(
        controller.applyRemoteRecords(records),
        throwsStateError,
      );
      expect(publications, 0);
      expect(storage.values, isEmpty);
      final before = storage.commits;
      await controller.applyRemoteRecords(records);
      expect(storage.commits - before, 1);
      expect(storage.writeKeys.toSet(), {
        'account.a.favorites',
        'account.a.following',
        'account.a.history',
      });
      expect(publications, 1);
    },
  );

  test(
    'a failed resume write is retried even for the same paused position',
    () async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      Future<void> save() => controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 36),
        duration: const Duration(seconds: 120),
      );
      storage.failNextWrite = true;
      await expectLater(save(), throwsStateError);
      await save();
      final restarted = _controller(storage);
      addTearDown(restarted.dispose);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(restarted.snapshot.history.single.positionSeconds, 36);
    },
  );

  test(
    'a short programme is not completed by the last fifteen seconds alone',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 45),
        duration: const Duration(seconds: 60),
      );
      final row = controller.snapshot.history.single;
      expect(row.positionSeconds, 45);
      expect(row.watchStage, EpisodeWatchStage.watching);
      expect(
        CloudSyncMutation.playbackPosition(
          mutationId: 'sync:v1:short-episode:00000001',
          entry: row,
        ).payload['completed'],
        false,
      );
    },
  );

  test(
    'recycled numbers keep distinct works and their progress on restart',
    () async {
      final library = _controller(_MemoryLibraryStorage());
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final first = _subject.copyWith(stableKey: 'work:first');
      final other = _subject.copyWith(stableKey: 'work:other');
      for (final (work, seconds) in [(first, 76), (other, 39)]) {
        expect(await library.toggleFollowing(work), isTrue);
        await library.addHistory(work, _episode);
        await library.updatePlaybackProgress(
          work,
          _episode,
          position: Duration(seconds: seconds),
          duration: const Duration(minutes: 18),
        );
      }
      await library.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(
        {
          for (final row in library.snapshot.history)
            row.subject.identityKey: row.positionSeconds,
        },
        {'work:first': 76, 'work:other': 39},
      );
      expect(await library.toggleFollowing(other), isFalse);
      expect(
        library.snapshot.following.single.subject.identityKey,
        'work:first',
      );
    },
  );

  test(
    'same numerical IDs across catalogues retain separate follows and resumes',
    () async {
      final storage = _MemoryLibraryStorage();
      final removals = <String>[];
      final library = LibraryController(
        storage: storage,
        publishSnapshot: (_) {},
        writeCloudMutation: (_, type, row, {required deleted}) async {
          if (deleted) removals.add(row.subject.identityKey);
          return true;
        },
      );
      addTearDown(library.dispose);
      await library.loadForAccount(accountId: 'a', contextVersion: 1);
      final series = _subject.copyWith(source: 'tmdb:series:1');
      final film = _subject.copyWith(source: 'tmdb:movie:1');
      final legacy = _subject.copyWith(source: 'jikan');
      for (final (subject, seconds) in [
        (_subject, 50),
        (legacy, 60),
        (series, 80),
        (film, 90),
      ]) {
        expect(await library.toggleFollowing(subject), isTrue);
        await library.addHistory(subject, null);
        await library.addHistory(subject, _episode);
        await library.updatePlaybackProgress(
          subject,
          _episode,
          position: Duration(seconds: seconds),
          duration: const Duration(minutes: 20),
        );
      }
      await library.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 110),
        duration: const Duration(minutes: 20),
      );
      expect(library.snapshot.following, hasLength(4));
      expect(await library.toggleFollowing(series), isFalse);
      expect(removals, ['tmdb:tv:1']);
      final restored = _controller(storage);
      addTearDown(restored.dispose);
      await restored.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(
        restored.snapshot.following.map((e) => e.subject.identityKey),
        unorderedEquals(['bangumi:1', legacy.identityKey, 'tmdb:movie:1']),
      );
      expect(restored.snapshot.history, hasLength(4));
      expect(
        {
          for (final row in restored.snapshot.history)
            row.subject.identityKey: row.resumePositionFor(_episode).inSeconds,
        },
        {
          'bangumi:1': 110,
          legacy.identityKey: 60,
          'tmdb:tv:1': 80,
          'tmdb:movie:1': 90,
        },
      );
    },
  );

  test(
    '96 position saves do not reserialize 80 works, including after restart',
    () async {
      final store = _MemoryLibraryStorage();
      final initial = [
        for (var id = 2; id <= 80; ++id)
          _entry
              .copyWith(
                subject: AnimeSubject.fromJson({
                  ..._subject.toJson(),
                  'id': id,
                  'stableKey': 'bangumi:$id',
                  'title': 'Work $id',
                }),
              )
              .toJson(),
      ];
      store.values['account.a.history'] = initial;
      final controller = _controller(store);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      expect(controller.snapshot.history, hasLength(80));
      final first = controller.snapshot;
      final base = store.values['account.a.history'];
      store.writeKeys.clear();
      for (var i = 1; i <= 96; i++) {
        await controller.updatePlaybackProgress(
          _subject,
          _episode,
          position: Duration(seconds: i * 15),
          duration: const Duration(minutes: 30),
        );
      }
      expect(store.values['account.a.history'], same(base));
      expect(store.writeKeys.toSet(), {'account.a.historyCheckpoint.v1'});
      expect(controller.snapshot.favorites, same(first.favorites));
      expect(controller.snapshot.history.last, same(first.history.last));
      final restarted = _controller(store);
      addTearDown(restarted.dispose);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 3);
      expect(restarted.snapshot.history.first.positionSeconds, 1440);
      await restarted.loadForAccount(accountId: 'b', contextVersion: 4);
      expect(restarted.snapshot.history, isEmpty);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 5);
      await restarted.clear('history');
      expect(store.values['account.a.historyCheckpoint.v1'], isNull);
      await restarted.addHistory(_subject, _episode);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 6);
      expect(restarted.snapshot.history.single.positionSeconds, 0);
    },
  );

  test(
    'switch during guest publication cannot overwrite a signed-in checkpoint',
    () async {
      final store = _MemoryLibraryStorage();
      final owner = _controller(store);
      addTearDown(owner.dispose);
      await owner.loadForAccount(accountId: 'b', contextVersion: 1);
      await owner.addHistory(_subject, _episode);
      await owner.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 321),
        duration: const Duration(minutes: 24),
      );
      final saved = store.values['account.b.historyCheckpoint.v1'];
      expect(saved, isNotNull);
      late final LibraryController guest;
      Future<LibrarySnapshot>? switched;
      guest = LibraryController(
        storage: store,
        publishSnapshot: (snapshot) {
          if (snapshot.history.firstOrNull?.positionSeconds == 82) {
            switched ??= guest.loadForAccount(
              accountId: 'b',
              contextVersion: 3,
            );
          }
        },
      );
      addTearDown(guest.dispose);
      await guest.loadForAccount(accountId: null, contextVersion: 2);
      await guest.addHistory(_subject, _episode);
      store.writeKeys.clear();
      await expectLater(
        guest.updatePlaybackProgress(
          _subject,
          _episode,
          position: const Duration(seconds: 82),
          duration: const Duration(minutes: 24),
        ),
        throwsA(isA<AccountException>()),
      );
      await switched!;
      expect(
        store.writeKeys,
        isNot(contains('account.b.historyCheckpoint.v1')),
      );
      expect(store.values['account.b.historyCheckpoint.v1'], same(saved));
      expect(guest.snapshot.history.single.positionSeconds, 321);
    },
  );

  test(
    'detached progress cannot override another season or a newer legacy save',
    () async {
      final store = _MemoryLibraryStorage();
      final controller = _controller(store);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(minutes: 2),
        duration: const Duration(minutes: 30),
      );
      expect(store.values['account.a.historyCheckpoint.v1'], isNotNull);
      final old = store.entriesFor('a', 'history').first;
      final ep = _episode.toJson(subjectKey: _subject.identityKey);
      for (final changed in [
        {
          ...old,
          'episode': {...ep, 'seasonNumber': 7, 'seasonEpisodeNumber': 1},
        },
        {...old, 'updatedAt': '2026-09-01T00:00:00Z', 'positionSeconds': 80},
      ]) {
        store.values['account.a.history'] = [changed];
        await controller.loadForAccount(accountId: 'a', contextVersion: 3);
        expect(
          controller.snapshot.history.single.positionSeconds,
          changed['positionSeconds'] ?? 0,
        );
      }
    },
  );

  test(
    'cross-device season checkpoints survive one shared v1 episode key and a restart',
    () async {
      final store = _MemoryLibraryStorage();
      final controller = _controller(store);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      AnimeEpisode season(int number) => AnimeEpisode.fromJson({
        ..._episode.toJson(subjectKey: _subject.identityKey),
        'seasonNumber': number,
        'seasonEpisodeNumber': 1,
        'id': number * 100 + 1,
      });
      final two = season(2);
      const mid = 'sync:v1:device-two:000000000058';
      final point = CloudSyncMutation.playbackPosition(
        mutationId: mid,
        entry: _entry.copyWith(
          episode: two,
          positionSeconds: 120,
          durationSeconds: 600,
        ),
      );
      final response = CloudSyncRecord.fromJson({
        'record_id': point.recordId,
        'type': 'playback_position',
        'payload': point.toWireJson()['payload'],
        'client_mutation_id': mid,
        'server_revision': 58,
        'episode_context': {
          'seasonNumber': 2,
          'seasonEpisodeNumber': 1,
          'watchStage': 'watching',
          'previous': [
            {
              'seasonNumber': 1,
              'seasonEpisodeNumber': 1,
              'positionSeconds': 110,
              'durationSeconds': 600,
              'watchStage': 'watching',
              'updatedAt': '2026-04-01T00:00:00.123456Z',
            },
          ],
        },
      });
      await controller.applyRemoteRecord(response);
      final restarted = _controller(store);
      addTearDown(restarted.dispose);
      await restarted.loadForAccount(accountId: 'a', contextVersion: 1);
      final saved = restarted.snapshot.history.single;
      store.writeKeys.clear();
      await restarted.applyRemoteRecord(response);
      expect(store.writeKeys, isEmpty);
      expect(saved.episode?.seasonNumber, 2);
      expect(saved.watchStage, EpisodeWatchStage.watching);
      expect(saved.resumePositionFor(season(1)), const Duration(seconds: 110));
      expect(
        saved.checkpointFor(season(1))!.time.toUtc(),
        DateTime.utc(2026, 4, 1, 0, 0, 0, 123, 456),
      );
      expect(saved.resumePositionFor(two), const Duration(seconds: 120));
      expect(saved.resumePositionFor(season(3)), Duration.zero);
      // A v1 writer can still change the common position, without selecting
      // either season. Qualified lookups must keep using their own points.
      final legacy = CloudSyncRecord.fromJson({
        'record_id': point.recordId,
        'type': 'playback_position',
        'payload': {
          ...point.payload,
          'positionSeconds': 60,
          'updatedAt': saved.updatedAt
              .add(const Duration(minutes: 1))
              .toIso8601String(),
        },
        'client_mutation_id': 'sync:v1:device-old:000000000059',
        'server_revision': 59,
        'episode_context': {
          'previous': [
            for (final n in [1, 2])
              {
                'seasonNumber': n,
                'seasonEpisodeNumber': 1,
                // The older second-season archive cannot replace a newer
                // point on this device, even with a later common position.
                'positionSeconds': n == 1 ? 110 : 20,
                'durationSeconds': 600,
                'watchStage': 'watching',
                'updatedAt': saved.updatedAt
                    .subtract(const Duration(minutes: 1))
                    .toIso8601String(),
              },
          ],
        },
      });
      await restarted.applyRemoteRecord(legacy);
      final unqualified = restarted.snapshot.history.single;
      expect(unqualified.episode?.seasonNumber, isNull);
      expect(unqualified.positionSeconds, 60);
      expect(
        unqualified.resumePositionFor(season(1)),
        const Duration(seconds: 110),
      );
      expect(unqualified.resumePositionFor(two), const Duration(seconds: 120));
      expect(unqualified.resumePositionFor(season(3)), Duration.zero);
    },
  );

  test('v1 bounded text never truncates an emoji into a lone surrogate', () {
    final entry = _entry.copyWith(note: '${'a' * 1999}🍕');
    final mutation = CloudSyncMutation.library(
      mutationId: 'sync:v1:device-old:000000000060',
      type: CloudSyncRecordType.history,
      entry: entry,
      deleted: false,
    );
    expect(mutation.payload['note'], 'a' * 1999);
  });

  test(
    'device removals carry the time of removal, including the v1 clear fallback',
    () async {
      var now = DateTime.utc(2026, 1, 2);
      final deletions = <DateTime>[];
      final controller = LibraryController(
        storage: _MemoryLibraryStorage(),
        publishSnapshot: (_) {},
        writeCloudMutation: (_, _, entry, {required deleted}) async {
          if (deleted) deletions.add(entry.updatedAt);
          return true;
        },
        now: () => now,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.toggleFavorite(_subject);
      await controller.toggleFollowing(_subject);
      await controller.addHistory(_subject, _episode);
      now = DateTime.utc(2026, 3, 4);
      await controller.toggleFavorite(_subject);
      await controller.toggleFollowing(_subject);
      await controller.clear('history');
      expect(deletions, [now, now, now]);
    },
  );

  test(
    'a history tombstone retires only pre-clear points and preserves a newer rewatch',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final next = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'number': 2,
        'id': 102,
        'stableKey': 'e2',
      });
      final before = _entry.copyWith(
        episode: _episode,
        updatedAt: DateTime.utc(2026, 3),
        positionSeconds: 40,
        durationSeconds: 100,
      );
      final after = before.copyWith(
        episode: next,
        updatedAt: DateTime.utc(2026, 5),
        positionSeconds: 60,
      );
      final clear = before.copyWith(updatedAt: DateTime.utc(2026, 4));
      await controller.applyRemoteRecords([
        _remote(CloudSyncRecordType.playbackPosition, before),
        _remote(CloudSyncRecordType.playbackPosition, after),
        _remote(CloudSyncRecordType.history, clear, deleted: true),
      ]);
      final saved = controller.snapshot.history.single;
      expect(saved.episode?.id, next.id);
      expect(saved.resumePositionFor(next), const Duration(seconds: 60));
      expect(saved.checkpointFor(_episode), isNull);
    },
  );

  test(
    'a late cloud point can fill an empty first frame but cannot rewind a real checkpoint',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      final firstSeen = controller.snapshot.history.single.updatedAt;
      final previous = _entry.copyWith(
        episode: _episode,
        positionSeconds: 40,
        durationSeconds: 100,
      );
      await controller.applyRemoteRecord(
        _remote(CloudSyncRecordType.playbackPosition, previous),
      );
      expect(controller.snapshot.history.single.positionSeconds, 40);
      expect(controller.snapshot.history.single.updatedAt, firstSeen);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 20),
        duration: const Duration(seconds: 100),
      );
      await controller.applyRemoteRecord(
        _remote(CloudSyncRecordType.playbackPosition, previous),
      );
      expect(controller.snapshot.history.single.positionSeconds, 20);
    },
  );

  test('benchmark: a 200-row page is equivalent to individual replay', () async {
    final page = List.generate(
      200,
      (i) => _remote(
        CloudSyncRecordType.favorite,
        _entry.copyWith(subject: _subject.copyWith(stableKey: 'bangumi:$i')),
      ),
    );
    Future<({int micros, int writes, int rows, List<String> keys})> replay(
      bool batch,
    ) async {
      final storage = _MemoryLibraryStorage();
      final controller = _controller(storage);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final watch = Stopwatch()..start();
      if (batch) {
        await controller.applyRemoteRecords(page);
      } else {
        for (final row in page) {
          await controller.applyRemoteRecord(row);
        }
      }
      watch.stop();
      final keys = controller.snapshot.favorites
          .map((entry) => entry.subject.identityKey)
          .toList();
      controller.dispose();
      return (
        micros: watch.elapsedMicroseconds,
        writes: storage.writeKeys.length,
        rows: storage.rowsWritten,
        keys: keys,
      );
    }

    await replay(true);
    await replay(false);
    final one = <int>[], many = <int>[];
    for (var i = 0; i < 5; i++) {
      final first = await replay(i.isEven);
      final second = await replay(i.isOdd);
      final batch = i.isEven ? first : second;
      final row = i.isEven ? second : first;
      expect(batch.keys, row.keys);
      expect(
        (row.writes, batch.writes, row.rows, batch.rows),
        (200, 1, 20100, 200),
      );
      one.add(batch.micros);
      many.add(row.micros);
    }
    one.sort();
    many.sort();
    // ignore: avoid_print
    print(
      'library-page synthetic memory median_us individual=${many[2]} batch=${one[2]} writes=200/1 rows=20100/200',
    );
  });

  test(
    'same absolute number cannot cross seasons even without explicit IDs',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      AnimeEpisode season(int n) => AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'id': 100 + n,
        'stableKey': null,
        'seasonNumber': n,
        'seasonEpisodeNumber': 1,
      });
      await controller.addHistory(_subject, season(1));
      await controller.updatePlaybackProgress(
        _subject,
        season(1),
        position: const Duration(seconds: 38),
        duration: const Duration(seconds: 100),
      );
      expect(
        controller.snapshot.history.single.matchesEpisode(season(2)),
        isFalse,
      );
      await controller.addHistory(_subject, season(2));
      expect(controller.snapshot.history.single.positionSeconds, 0);
      await controller.updatePlaybackProgress(
        _subject,
        season(2),
        position: const Duration(seconds: 70),
        duration: const Duration(seconds: 100),
      );
      await controller.loadForAccount(accountId: 'a', contextVersion: 2);
      final latest = controller.snapshot.history.single;
      expect(latest.resumePositionFor(season(1)), const Duration(seconds: 38));
      expect(latest.resumePositionFor(season(2)), const Duration(seconds: 70));
    },
  );

  test(
    'one cloud page publishes and persists one snapshot per changed collection',
    () async {
      final storage = _MemoryLibraryStorage();
      var publications = 0;
      final controller = LibraryController(
        storage: storage,
        publishSnapshot: (_) => publications++,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final records = List.generate(
        200,
        (i) => _remote(
          CloudSyncRecordType.favorite,
          _entry.copyWith(subject: _subject.copyWith(stableKey: 'bangumi:$i')),
        ),
      );
      await controller.applyRemoteRecords(records);
      expect(storage.writeKeys, hasLength(1));
      expect(publications, 1);
      expect(controller.snapshot.favorites, hasLength(200));
      expect(
        controller.snapshot.favorites.first.subject.identityKey,
        'bangumi:199',
      );
    },
  );

  test(
    'older remote episode enriches resume map without moving continue watching',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final second = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'number': 2,
        'id': 102,
        'stableKey': 'ep:2',
      });
      final old = _entry.copyWith(
        episode: _episode,
        positionSeconds: 30,
        durationSeconds: 100,
      );
      final latest = _entry.copyWith(
        episode: second,
        positionSeconds: 88,
        durationSeconds: 100,
        updatedAt: DateTime.utc(2026, 8, 2),
      );
      await controller.applyRemoteRecords([
        _remote(CloudSyncRecordType.playbackPosition, latest),
        _remote(CloudSyncRecordType.playbackPosition, old),
        _remote(
          CloudSyncRecordType.playbackPosition,
          old.copyWith(
            positionSeconds: 12,
            updatedAt: DateTime.utc(2026, 7, 31),
          ),
        ),
      ]);
      final current = controller.snapshot.history.single;
      expect(current.episode!.number, 2);
      expect(current.resumePositionFor(_episode), const Duration(seconds: 30));
      expect(current.hasWatchedEpisode(_episode), isFalse);
      expect(current.hasWatchedEpisode(second), isTrue);
      await controller.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(
        controller.snapshot.history.single.resumePositionFor(_episode),
        const Duration(seconds: 30),
      );
    },
  );

  test(
    'first frame of the last episode is neither completion nor caught up',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final last = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'id': 112,
        'number': 12,
        'stableKey': 'ep:12',
      });
      await controller.addHistory(_subject, last);
      await controller.updatePlaybackProgress(
        _subject,
        last,
        position: const Duration(seconds: 2),
        duration: const Duration(seconds: 600),
      );
      final entry = controller.snapshot.history.single;
      expect(
        computeFollowingUpdateStatus(followingEntry: entry).unwatchedCount,
        12,
      );
      expect(
        computeFollowingUpdateStatus(followingEntry: entry).watchingEpisode,
        12,
      );
      expect(
        inferHistoryRecommendationEventType(entry),
        RecommendationEventType.firstFrame,
      );
    },
  );

  test(
    'episode resume survives A → B → restart → A, scoped by account and clear',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      final second = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'id': 102,
        'number': 2,
        'stableKey': 'ep:2',
      });
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.addHistory(_subject, _episode);
      await controller.updatePlaybackProgress(
        _subject,
        _episode,
        position: const Duration(seconds: 123),
        duration: const Duration(seconds: 600),
      );
      await controller.addHistory(_subject, second);
      await controller.loadForAccount(accountId: 'b', contextVersion: 2);
      await controller.addHistory(_subject, _episode);
      expect(
        controller.snapshot.history.single.resumePositionFor(_episode),
        Duration.zero,
      );
      await controller.loadForAccount(accountId: 'a', contextVersion: 3);
      expect(
        controller.snapshot.history.single.resumePositionFor(_episode),
        const Duration(seconds: 123),
      );
      await controller.addHistory(_subject, _episode);
      expect(controller.snapshot.history.single.positionSeconds, 123);
      await controller.clear('history');
      await controller.addHistory(_subject, _episode);
      expect(controller.snapshot.history.single.positionSeconds, 0);
    },
  );

  test(
    'v1 history echo cannot erase precise local season coordinates',
    () async {
      final controller = _controller(_MemoryLibraryStorage());
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final season = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'seasonNumber': 2,
        'seasonEpisodeNumber': 1,
        'number': 39,
      });
      await controller.addHistory(_subject, season);
      final entry = controller.snapshot.history.single;
      await controller.applyRemoteRecord(
        _remote(CloudSyncRecordType.history, entry),
      );
      expect(controller.snapshot.history.single.episode!.seasonNumber, 2);
      expect(
        controller.snapshot.history.single.episode!.seasonEpisodeNumber,
        1,
      );
    },
  );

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
        writeCloudMutation: (context, type, entry, {required deleted}) async {
          expect(type, CloudSyncRecordType.history);
          expect(entry.episode, _episode);
          expect(deleted, isFalse);
          syncContexts.add(context);
          return true;
        },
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

CloudSyncRecord _remote(
  CloudSyncRecordType type,
  LibraryEntry entry, {
  bool deleted = false,
  Map<String, int>? coordinates,
}) {
  const id = 'sync:v1:remote-device:00000001';
  final mutation = type == CloudSyncRecordType.playbackPosition
      ? CloudSyncMutation.playbackPosition(mutationId: id, entry: entry)
      : CloudSyncMutation.library(mutationId: id, type: type, entry: entry);
  return CloudSyncRecord.fromJson({
    'type': type.wireName,
    'record_id': mutation.recordId,
    'payload': mutation.payload,
    'deleted': deleted,
    'episode_context': ?coordinates,
    'client_mutation_id': id,
    'server_revision': 1,
  });
}

LibraryController _controller(_MemoryLibraryStorage storage) =>
    LibraryController(
      storage: storage,
      publishSnapshot: (_) {},
      now: () => DateTime.utc(2026, 8, 2, 12),
    );

final class _MemoryLibraryStorage implements BatchStore {
  bool failNextWrite = false;
  int commits = 0;
  final Map<String, Object?> values = {};
  final List<String> writeKeys = [];
  int rowsWritten = 0;
  Completer<void>? _nextGate;
  Completer<void>? _activeGate;
  String? blockedKey;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> putAll(Map<String, Object?> batch) async {
    commits++;
    for (final row in batch.entries) {
      await _write(row.key, row.value);
    }
  }

  Future<void> _write(String key, Object? value) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('transient write failure');
    }
    writeKeys.add(key);
    if (value is List) rowsWritten += value.length;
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
