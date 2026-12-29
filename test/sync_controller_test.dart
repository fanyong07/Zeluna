import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/settings/settings_controller.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:anime/src/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final legacy in [true, false, null]) {
    test(
      'legacy public flag=$legacy leaves account history and Bangumi independent',
      () async {
        final old = {'publicCollectionSyncEnabled': ?legacy};
        final store = _Store()
          ..data['account.a.services'] = old
          ..data['account.a.misc'] = const MiscSettings(
            bangumiAutoSyncProgress: true,
          ).toJson();
        final settings = SettingsController(
          storage: store,
          publishSnapshot: (_) {},
          applyKeepScreenOn: (_) async {},
          onExternalServicesChanged: (_) async =>
              fail('No metadata or playback change'),
        );
        final loaded = settings.loadForAccount(
          accountId: 'a',
          contextVersion: 1,
        );
        expect(loaded.services.publicCollectionSyncEnabled, isFalse);
        expect(loaded.misc.bangumiAutoSyncProgress, isTrue);
        expect(store.get('account.a.services'), same(old));
        expect(
          SettingsController.servicesSignature(loaded.services),
          'true:false:false:false:false:false:false:false:false:false:true',
        );

        final sync = SyncController(
          isContextCurrent: (version) => version == 1,
          storage: store,
          cloudTransport: _Offline(),
          readLocalSnapshot: () => const SyncLocalSnapshot(),
          applyRecord: (_) async => fail('offline'),
        );
        final library = sync.createLibrary(
          storage: store,
          publishSnapshot: (_) {},
        );
        addTearDown(library.dispose);
        addTearDown(sync.dispose);
        await library.loadForAccount(accountId: 'a', contextVersion: 1);
        sync.loadForAccount(accountId: 'a', contextVersion: 1);
        await sync.settle();
        await library.addHistory(_subject, _episode);
        await library.updatePlaybackProgress(
          _subject,
          _episode,
          position: const Duration(seconds: 29),
          duration: const Duration(minutes: 24),
        );
        await sync.settle();
        final journal = store.get('account.a.syncState.v1') as Map;
        final records = (journal['queue'] as List).cast<Map>();
        expect(records.map((m) => m['type']), ['history', 'playback_position']);
        expect(records.last['payload']['positionSeconds'], 29);
        expect(sync.status.phase, SyncPhase.offline);
        expect(sync.status.pendingMutations, 2);
        await settings.updateServices(
          loaded.services.copyWith(publicCollectionSyncEnabled: true),
        );
        expect(store.get('account.a.syncState.v1'), same(journal));
        expect(
          (store.get('account.a.services')
              as Map)['publicCollectionSyncEnabled'],
          isFalse,
        );
        expect(settings.snapshot.misc.bangumiAutoSyncProgress, isTrue);
        await library.loadForAccount(accountId: 'a', contextVersion: 1);
        expect(library.snapshot.history.single.positionSeconds, 29);
        expect(store.get('history'), isNull);
        expect(store.get('account.b.history'), isNull);
      },
    );
  }
}

class _Store implements ValueStore, BatchStore {
  final data = <String, Object?>{};
  @override
  Object? get(String key) => data[key];
  @override
  Future<void> put(String key, Object? value) async {
    data[key] = value;
  }

  @override
  Future<void> putAll(Map<String, Object?> values) async => data.addAll(values);
}

class _Offline implements CloudSyncTransport {
  @override
  Future<CloudSyncPushResult> push(List<CloudSyncMutation> mutations) async =>
      throw const CloudSyncUnavailableException();
  @override
  Future<CloudSyncPullResult> pull({
    required int afterRevision,
    int limit = 200,
  }) async => throw const CloudSyncUnavailableException();
}

const _subject = AnimeSubject(
  id: 1,
  title: 'Test subject',
  originalTitle: 'Test subject',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-08-02',
  platform: 'TV',
  language: 'ja',
  region: 'JP',
  status: 'airing',
  categories: [],
  tags: [],
  totalEpisodes: 2,
  source: 'bangumi',
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: 'Episode 1',
  airdate: '2026-08-02',
  duration: '24:00',
  description: '',
);
