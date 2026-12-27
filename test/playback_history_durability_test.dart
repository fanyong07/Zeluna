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
      syncHistory: (_, _, _) async {},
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
