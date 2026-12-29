import 'dart:io';

import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

void main() {
  late Directory temporary;
  late Box<dynamic> box;
  late LibraryController active;

  Future<void> start() async {
    box = await Hive.openBox<dynamic>('isolated_history');
    active = LibraryController(
      storage: HiveStore(box),
      publishSnapshot: (_) {},
    );
    await active.loadForAccount(accountId: null, contextVersion: 1);
  }

  Future<void> restart() async {
    active.dispose();
    await box.close();
    await start();
  }

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('zeluna-history-');
    Hive.init(temporary.path);
    await start();
  });
  tearDown(() async {
    active.dispose();
    await Hive.close();
    await temporary.delete(recursive: true);
  });

  final work = AnimeSubject.fromJson({
    'id': 9007199254740993,
    'title': 'QA film',
    'stableKey': 'tmdb:movie:9001',
    'source': 'tmdb:movie',
    'legacyIds': [9007199254740995, 100],
  });
  final episode = AnimeEpisode.fromJson({
    'id': 7023909901130121093,
    'subjectId': work.id,
    'number': 1,
    'stableKey': 'tmdb:movie:9001:1',
    'seasonNumber': 1,
    'seasonEpisodeNumber': 1,
  });

  test(
    'a real Hive close and restart preserves 63-bit IDs and resume position',
    () async {
      await active.addHistory(work, episode);
      final initial = box.get('history');
      await active.updatePlaybackProgress(
        work,
        episode,
        position: const Duration(seconds: 101),
        duration: const Duration(minutes: 30),
      );
      expect(box.get('history'), same(initial));
      await restart();
      final restored = active.snapshot.history.single;
      expect(restored.subject.id, work.id);
      expect(restored.subject.legacyIds, work.legacyIds);
      expect(restored.episode!.id, episode.id);
      expect(restored.episode!.subjectId, work.id);
      expect(restored.resumePositionFor(episode).inSeconds, 101);
      await active.flushProgress();
      expect(box.get('historyCheckpoint.v1'), isNull);
      await restart();
      expect(
        active.snapshot.history.single.resumePositionFor(episode).inSeconds,
        101,
      );
    },
  );

  test(
    '100 checkpoints survive restart across repeated season numbers',
    () async {
      final series = AnimeSubject.fromJson({
        'id': 8765,
        'title': 'Four seasons',
        'stableKey': 'tmdb:tv:8765',
        'source': 'tmdb:tv',
      });
      AnimeEpisode item(int index) {
        final number = index % 25 + 1;
        return AnimeEpisode.fromJson({
          'id': 9007199254740993 + index,
          'subjectId': series.id,
          'number': number,
          'stableKey': 'tmdb:tv:8765:$number',
          'seasonNumber': index ~/ 25 + 1,
          'seasonEpisodeNumber': number,
        });
      }

      const duration = Duration(minutes: 22);
      for (var i = 0; i < 100; i++) {
        final current = item(i);
        await active.addHistory(series, current);
        await active.updatePlaybackProgress(
          series,
          current,
          position: i % 4 == 0 ? duration : Duration(seconds: 50 + i),
          duration: duration,
        );
        if (i == 49) await restart();
      }
      await restart();
      final entry = active.snapshot.history.single;
      expect(entry.episode!.id, item(99).id);
      expect(entry.previousEpisodes.length, 99);
      for (var i = 0; i < 100; i++) {
        final current = item(i);
        expect(
          entry.resumePositionFor(current).inSeconds,
          i % 4 == 0 ? 0 : 50 + i,
          reason: 'season ${current.seasonNumber}, episode ${current.number}',
        );
        expect(entry.hasWatchedEpisode(current), i % 4 == 0);
      }
      expect(entry.checkpointFor(item(100)), isNull);
    },
  );

  test(
    'wire identity and the same journal after reopening Hive agree',
    () async {
      final original = CloudSyncMutation.playbackPosition(
        mutationId: 'sync:v1:qa-desktop:000000001',
        entry: LibraryEntry(
          subject: work,
          episode: episode,
          updatedAt: DateTime.utc(2026, 1),
          positionSeconds: 101,
          durationSeconds: 1800,
        ),
      );
      await box.put('outbox', original.toJson());
      await restart();
      final fromDisk = CloudSyncMutation.fromJson(
        (box.get('outbox') as Map).cast<String, dynamic>(),
      );
      expect(fromDisk.toWireJson(), original.toWireJson());
      expect(
        (fromDisk.toWireJson()['payload']['episode'] as Map)['id'],
        episode.id,
      );
    },
  );
}
