import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/data/search_history_store.dart';

import 'package:anime/src/accounts/account_controller.dart'
    show historyCheckpointKey;
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/app/anime_app.dart' show AsyncAnimeGate;
import 'package:flutter/material.dart' show MaterialApp, Text;
import 'package:anime/src/data/credential_backend.dart';
import 'package:flutter/foundation.dart' show ReadBuffer, debugPrint;
import 'package:flutter/services.dart' show StandardMessageCodec;
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/media_download_backend.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/data/playback_line_memory_store.dart';
import 'package:anime/src/data/tmdb_credential_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/library/bangumi_sync_service.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/external_source_adapters.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:anime/src/sync/sync_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_cloud_account_service.dart';

// Pigeon wraps its one-field toggle message in a custom type marker.
class _ToggleCodec extends StandardMessageCodec {
  const _ToggleCodec();
  @override
  Object? readValueOfType(int type, ReadBuffer buffer) =>
      type >= 128 ? readValue(buffer) : super.readValueOfType(type, buffer);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'restricted library rows stay saved, offline and out of view until local opt-in',
    () async {
      addTearDown(Hive.close);
      for (final name in [
        'anime.settings.v2',
        'anime.library.v2',
        LocalAccountRepository.boxName,
        SearchHistoryStore.boxName,
      ]) {
        await Hive.openBox<dynamic>(name, bytes: Uint8List(0));
      }
      final library = Hive.box<dynamic>('anime.library.v2');
      final hidden = _subject.copyWith(
        tags: const [AnimeTag(name: '肉番')],
        source: 'bangumi',
      );
      final date = DateTime.utc(2026);
      final rows = [
        LibraryEntry(
          subject: hidden,
          updatedAt: date,
          episode: _episode,
        ).toJson(),
        LibraryEntry(subject: _otherSubject, updatedAt: date).toJson(),
      ];
      for (final key in [
        'favorites',
        'history',
        'following',
        'imageFavorites',
      ]) {
        await library.put(key, rows);
      }
      // An older favorite may have lost the tags retained in the history.
      await library.put('favorites', [
        {
          ...rows.first,
          'subject': {
            ...hidden.toJson(),
            'tags': [],
            'restrictedContent': false,
          },
        },
        rows.last,
      ]);
      final task = MediaDownloadTask(
        id: 'test',
        subject: hidden,
        episode: _episode,
        createdAt: date,
        updatedAt: date,
        status: MediaDownloadTaskStatus.paused,
      ).withScopedId();
      await library.put('offlineTasks', [task.toJson()]);
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        if (request.url.path.endsWith('/search')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode([
                if (request.url.queryParameters.values.contains('新分类'))
                  {
                    'stable_id': 'tmdb:movie:303',
                    'title': '测试影片',
                    'genres': ['情色'],
                  },
                {
                  'stable_id': 'bangumi:101',
                  'title': '测试项',
                  'genres': ['肉番'],
                },
                {
                  'stable_id': 'tmdb:movie:202',
                  'title': '普通影片',
                  'genres': ['剧情'],
                },
              ]),
            ),
            200,
          );
        }
        return http.Response('', 503);
      });
      addTearDown(client.close);
      final torrents = _FixtureTorrents();
      addTearDown(torrents.close);
      final container = ProviderContainer(
        overrides: [
          torrentSourceAdapterProvider.overrideWithValue(torrents),
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
          zelunaBackendHttpClientProvider.overrideWithValue(client),
          externalServiceHttpClientProvider.overrideWithValue(client),
          bangumiMetadataHttpClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      await container.read(animeControllerProvider.future);
      final owner = container.read(animeControllerProvider.notifier);
      AnimeState view() => container.read(animeControllerProvider).requireValue;
      void checkHidden() {
        final state = view();
        expect(state.showRestrictedContent, isFalse);
        for (final list in [
          state.favorites,
          state.history,
          state.following,
          state.imageFavorites,
        ]) {
          expect(list.map((row) => row.subject.title), [_otherSubject.title]);
        }
        expect(state.offlineTasks, isEmpty);
      }

      checkHidden();
      expect(
        (await owner.searchTorrentResources('影片')).items.map((e) => e.title),
        ['蓝色情人节'],
      );
      final oldCard = AnimeSubject.fromJson({
        'id': 303,
        'source': 'tmdb:movie:303',
        'title': '测试影片',
      });
      await owner.toggleFavorite(oldCard);
      expect(view().favorites, hasLength(2));
      expect(await owner.search('新分类'), hasLength(1));
      expect(view().favorites, hasLength(1));
      expect(owner.canAccessSubject(oldCard), isFalse);
      expect(await owner.search('测试'), hasLength(1));
      await owner.setShowRestrictedContent(true);
      expect(view().showRestrictedContent, isTrue);
      expect((await owner.searchTorrentResources('影片')).items, hasLength(3));
      expect(view().history, hasLength(2));
      expect(view().offlineTasks.single.subject.isRestricted, isTrue);
      expect(await owner.search('测试'), hasLength(2));
      final allowedTask = view().offlineTasks.single;
      await owner.setShowRestrictedContent(false);
      checkHidden();
      expect(await owner.search('测试'), hasLength(1));
      expect(await owner.linesForEpisode(hidden, _episode), isEmpty);
      expect(
        await owner.lineUpdatesForEpisode(hidden, _episode).toList(),
        isEmpty,
      );
      await owner.prefetchPlaybackForEpisode(hidden, _episode);
      expect(await owner.verifyForPlayback(allowedTask), isNull);
      expect(
        await owner.queueOfflineBatch(hidden, [
          _episode,
        ], expectedAccountContextVersion: owner.accountContextVersion),
        0,
      );
      expect(requests.where((uri) => uri.path.contains('/playback/')), isEmpty);
      expect(library.get('history'), hasLength(2));
      expect(library.get('offlineTasks'), hasLength(1));
      await owner.clearLibrary('history');
      expect(view().history, isEmpty);
      await owner.setShowRestrictedContent(true);
      expect(view().history.single.subject.isRestricted, isTrue);
    },
  );

  testWidgets(
    'a partially loaded account blocks edits until the user can retry',
    (tester) async {
      late final AnimeController owner;
      late final ProviderContainer container;
      await tester.runAsync(() async {
        final client = MockClient((_) async => http.Response('', 503));
        final catalog = _FailingCatalog(client);
        final backend = _MemoryCredentialBackend();
        addTearDown(client.close);
        addTearDown(Hive.close);
        for (final name in [
          'anime.settings.v2',
          'anime.library.v2',
          LocalAccountRepository.boxName,
          SearchHistoryStore.boxName,
        ]) {
          await Hive.openBox<dynamic>(name, bytes: Uint8List(0));
        }
        container = ProviderContainer(
          overrides: [
            cloudAccountServiceProvider.overrideWithValue(
              FakeCloudAccountService(),
            ),
            bangumiMetadataRepositoryProvider.overrideWithValue(catalog),
            bangumiCredentialStoreProvider.overrideWithValue(
              BangumiCredentialStore(backend: backend),
            ),
            tmdbCredentialStoreProvider.overrideWithValue(
              TmdbCredentialStore(backend: backend),
            ),
            sourceCatalogRepositoryProvider.overrideWithValue(
              const _EmptySourceCatalogRepository(),
            ),
            bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
              EmptyBundledCommunitySubscriptionRepository(),
            ),
            zelunaBackendHttpClientProvider.overrideWithValue(client),
            externalServiceHttpClientProvider.overrideWithValue(client),
            bangumiMetadataHttpClientProvider.overrideWithValue(client),
          ],
        );
        addTearDown(container.dispose);
        final visible = await container.read(animeControllerProvider.future);
        owner = container.read(animeControllerProvider.notifier);
        catalog.fail = true;
        await expectLater(
          owner.registerAccount(
            email: 'new@example.invalid',
            nickname: 'test',
            password: 'test-only-123',
            verificationCode: '123456',
          ),
          throwsStateError,
        );
        expect(
          container.read(animeControllerProvider).error,
          isA<AccountViewUnavailable>(),
        );
        expect(owner.isAccountViewCurrent, isFalse);
        await expectLater(
          owner.clearLibrary('imageFavorites'),
          throwsA(isA<AccountException>()),
        );
        for (final edit in [
          () => owner.updateMisc(
            const MiscSettings(bangumiAutoSyncProgress: true),
          ),
          () => owner.updateSettings(visible.settings),
          () => owner.updateAppearance(visible.appearance),
          () => owner.updateHomePreferences(visible.homePreferences),
          () => owner.updateDanmaku(visible.danmaku),
          () => owner.updateServices(visible.services),
        ]) {
          await expectLater(edit(), throwsA(isA<AccountException>()));
        }
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: AsyncAnimeGate(
              builder: (context, state) =>
                  Text(state.accountSession.current?.email ?? 'guest'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('重新加载'), findsOneWidget);
      expect(find.text('guest'), findsNothing);
      await tester.runAsync(() async {
        await tester.tap(find.text('重新加载'));
        await _waitForSync(() => owner.isAccountViewCurrent);
      });
      await tester.pumpAndSettle();
      expect(find.text('new@example.invalid'), findsOneWidget);
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .misc
            .bangumiAutoSyncProgress,
        isFalse,
      );
    },
  );

  test('only live playback sessions may keep the display awake', () async {
    const channel =
        'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final toggles = <bool>[];
    messenger.setMockMessageHandler(channel, (bytes) async {
      Object? value = const _ToggleCodec().decodeMessage(bytes);
      while (value is List && value.length == 1) {
        value = value.single;
      }
      toggles.add(value as bool);
      return const StandardMessageCodec().encodeMessage([null]);
    });
    addTearDown(() => messenger.setMockMessageHandler(channel, null));

    final root = await Directory.systemTemp.createTemp('zeluna-display-');
    Hive.init(root.path);
    final settings = await Hive.openBox<dynamic>('anime.settings.v2');
    await settings.put('services', _offlineServices.toJson());
    await settings.close();
    final container = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
        bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
          EmptyBundledCommunitySubscriptionRepository(),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    final state = await container.read(animeControllerProvider.future);
    final controller = container.read(animeControllerProvider.notifier);
    Future<void> allow(bool enabled) =>
        controller.updateMisc(state.misc.copyWith(keepScreenOn: enabled));
    Future<void> check(bool expected) async {
      await Future<void>.delayed(Duration.zero);
      expect(toggles.lastOrNull ?? false, expected);
    }

    expect(state.misc.keepScreenOn, isTrue);
    await check(false);
    final first = controller.beginPlaybackSession();
    await check(true);
    final second = controller.beginPlaybackSession();
    await first();
    await first();
    await check(true);
    await allow(false);
    await check(false);
    await allow(true);
    await check(true);
    await second();
    await check(false);
    await allow(false);
    await allow(true);
    await check(false);
  });

  test('measure v1 history capacity using a temporary Hive box', () async {
    final root = await Directory.systemTemp.createTemp('zeluna-capacity-');
    Hive.init(root.path);
    addTearDown(() async {
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    for (final count in [80, 160, 240, 320]) {
      final box = await Hive.openBox<dynamic>('history$count');
      final entries = [
        for (var i = 1; i <= count; i++)
          LibraryEntry(
            subject: AnimeSubject.fromJson({
              ..._subject.toJson(),
              'id': i,
              'summary': '一段简短的作品简介。' * 20,
            }),
            episode: AnimeEpisode.fromJson({
              ..._episode.toJson(),
              'subjectId': i,
            }),
            positionSeconds: 25,
            durationSeconds: 1440,
            updatedAt: DateTime.utc(2026),
          ),
      ];
      final elapsed = <int>[];
      for (var i = 0; i < 12; i++) {
        final clock = Stopwatch()..start();
        await box.put('history', [for (final entry in entries) entry.toJson()]);
        elapsed.add(clock.elapsedMicroseconds);
      }
      await box.flush();
      elapsed.sort();
      final bytes = await File(box.path!).length();
      debugPrint(
        'V1_HISTORY count=$count median_us=${elapsed[6]} bytes_per_put=${bytes ~/ 12}',
      );
      await box.close();
      final reloaded = await Hive.openBox<dynamic>('history$count');
      expect(reloaded.get('history'), hasLength(count));
      await reloaded.close();
    }
  });

  for (final count in [80, 81, 160]) {
    test(
      'a $count work import never displaces playback and remains idempotent on restart',
      () async {
        final root = await Directory.systemTemp.createTemp('zeluna-import-');
        Hive.init(root.path);
        final settings = await Hive.openBox<dynamic>('anime.settings.v2');
        final oldServices = _offlineServices.toJson();
        if (count == 81) oldServices['publicCollectionSyncEnabled'] = true;
        if (count == 160) oldServices.remove('publicCollectionSyncEnabled');
        await settings.put('services', oldServices);
        await settings.put(
          'misc',
          const MiscSettings(bangumiAutoSyncProgress: true).toJson(),
        );
        await settings.close();
        final items = [
          for (var i = 0; i < count; i++)
            {
              'ep_status': 4,
              'subject': {'id': i + 1001, 'name_cn': '作品$i', 'eps': 12},
            },
        ];
        ProviderContainer open() => ProviderContainer(
          overrides: [
            cloudAccountServiceProvider.overrideWithValue(
              _SyncCloudAccountService(),
            ),
            bangumiCredentialStoreProvider.overrideWithValue(
              BangumiCredentialStore(backend: _MemoryCredentialBackend()),
            ),
            tmdbCredentialStoreProvider.overrideWithValue(
              TmdbCredentialStore(backend: _MemoryCredentialBackend()),
            ),
            sourceCatalogRepositoryProvider.overrideWithValue(
              const _EmptySourceCatalogRepository(),
            ),
            bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
              EmptyBundledCommunitySubscriptionRepository(),
            ),
            bangumiMetadataRepositoryProvider.overrideWithValue(
              BangumiMetadataRepository(
                accessCredentialProvider: () async =>
                    const BangumiAccessCredential(token: 'synthetic'),
                client: MockClient((req) async {
                  final q = req.url.queryParameters;
                  final offset = int.tryParse(q['offset'] ?? '') ?? 0;
                  final limit = int.tryParse(q['limit'] ?? '') ?? 50;
                  return http.Response.bytes(
                    utf8.encode(
                      jsonEncode(
                        req.url.path == '/v0/me'
                            ? {'username': 'sample'}
                            : {
                                'total': count,
                                'data': items.skip(offset).take(limit).toList(),
                              },
                      ),
                    ),
                    200,
                  );
                }),
              ),
            ),
          ],
        );
        var container = open();
        addTearDown(() async {
          container.dispose();
          await Hive.close();
          if (await root.exists()) await root.delete(recursive: true);
        });
        await container.read(animeControllerProvider.future);
        final controller = container.read(animeControllerProvider.notifier);
        await controller.addHistory(_subject, _episode);
        await controller.updatePlaybackProgress(
          _subject,
          _episode,
          position: const Duration(seconds: 47),
          duration: const Duration(seconds: 1440),
        );
        final service = container.read(bangumiSyncServiceProvider);
        final box = Hive.box<dynamic>('anime.library.v2');
        var writes = 0;
        final sub = box.watch().listen((e) {
          if (e.key == 'history' || e.key == 'following') writes++;
        });
        final clock = Stopwatch()..start();
        final first = await service.importWatchingToLibrary();
        final firstTime = clock.elapsedMilliseconds;
        final firstWrites = writes;
        final second = await service.importWatchingToLibrary();
        await sub.cancel();
        debugPrint(
          'IMPORT_FIXTURE count=$count elapsed_ms=$firstTime first_writes=$firstWrites second_writes=${writes - firstWrites} second_updated=${second.progressUpdated} history=${container.read(animeControllerProvider).requireValue.history.length}',
        );
        expect(
          (first.totalFetched, first.newlyFollowed, first.progressUpdated),
          (count, count, count),
        );
        expect((second.newlyFollowed, second.progressUpdated), (0, 0));
        expect(writes, 1);
        container.dispose();
        await Hive.close();
        container = open();
        final after = await container.read(animeControllerProvider.future);
        expect(after.services.publicCollectionSyncEnabled, isFalse);
        expect(after.misc.bangumiAutoSyncProgress, isTrue);
        expect(
          Hive.box<dynamic>('anime.settings.v2').get('services'),
          oldServices,
          reason: 'Do not rewrite a legacy services map while reading history',
        );
        expect(after.following, hasLength(count));
        expect(
          after.following.every(
            (e) =>
                e.episode?.number == 4 &&
                e.watchStage == EpisodeWatchStage.imported,
          ),
          isTrue,
        );
        expect(after.history.single.positionSeconds, 47);
        expect(after.history.single.subject.id, _subject.id);
        final next = await container
            .read(bangumiSyncServiceProvider)
            .importWatchingToLibrary();
        expect((next.newlyFollowed, next.progressUpdated), (0, 0));
      },
    );
  }

  test(
    'playback recommendations survive same-ID seasons, replay and old events',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-lifecycle-');
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.close();
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            _SyncCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });
      await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      final box = Hive.box<dynamic>('anime.library.v2');
      List<Map> events() =>
          (box.get(recommendationBehaviorStorageKey)['events'] as List)
              .cast<Map>();
      final work = canonicalWorkKey(_subject);
      final oldId = 'recommendation:playback:completed:$work:${_episode.id}';
      final s1 = _episode.withSeasonMetadata(season: 1, local: 1);
      final s2 = _episode.withSeasonMetadata(season: 2, local: 1);
      await controller.recordRecommendationCompleted(_subject, _episode);
      expect(events().single['id'], oldId);
      await controller.recordRecommendationCompleted(_subject, s1);
      expect(events(), hasLength(1), reason: 'upgrade must not double-count');
      await controller.recordRecommendationCompleted(_subject, s2);
      expect(
        events(),
        hasLength(2),
        reason: 'matching numbers in distinct seasons are different events',
      );
      for (final ep in [s1, s2, _episode]) {
        await controller.recordRecommendationCompleted(_subject, ep);
        expect(events(), hasLength(2));
      }
      expect(events().map((r) => r['id']).toSet(), {
        for (final ep in [s1, s2])
          'recommendation:playback:completed:$work:${ep.scopedKey(subjectKey: _subject.identityKey)}',
      });
      await controller.recordRecommendationEffectiveWatch(_subject, s1);
      expect(
        events(),
        hasLength(3),
        reason: 'other event types remain independent',
      );
    },
  );

  test(
    'playback checkpoints publish immediately and refresh the hidden home once',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-lifecycle-');
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.close();
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            _SyncCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });
      await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      await controller.addHistory(_subject, _episode);
      final box = Hive.box<dynamic>('anime.library.v2');
      var changed = 0;
      final sub = container.listen(animeControllerProvider, (prev, next) {
        if (!identical(prev?.value?.homeFeed, next.value?.homeFeed)) changed++;
      });
      addTearDown(sub.close);
      final end1 = controller.beginPlaybackSession();
      final end2 = controller.beginPlaybackSession();
      final watch = Stopwatch()..start();
      for (int i = 1; i <= 20; i++) {
        await controller.updatePlaybackProgress(
          _subject,
          _episode,
          position: Duration(seconds: i * 15),
          duration: const Duration(minutes: 24),
        );
        expect(
          container
              .read(animeControllerProvider)
              .requireValue
              .history
              .single
              .positionSeconds,
          i * 15,
        );
      }
      watch.stop();
      debugPrint(
        'HOME_DURING_PLAYBACK checkpoints=20 updates=$changed elapsed_us=${watch.elapsedMicroseconds}',
      );
      expect(changed, 0);
      expect(box.get(historyCheckpointKey), isNotNull);
      await end1();
      await end1();
      expect(changed, 0);
      expect(box.get(historyCheckpointKey), isNotNull);
      await end2();
      expect(changed, 1);
      expect(box.get(historyCheckpointKey), isNull);
      final entries = box.get('history') as List;
      expect(
        LibraryEntry.fromJson(
          (entries.single as Map).cast<String, dynamic>(),
        ).positionSeconds,
        300,
      );
      await end2();
      expect(changed, 1);
      final end3 = controller.beginPlaybackSession();
      await end3();
      expect(changed, 1);
      await controller.toggleFavorite(_subject);
      expect(changed, 2);
    },
  );

  test(
    'accounts import legacy guest data once and isolate each library',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'anime-controller-accounts-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      final library = await Hive.openBox<dynamic>('anime.library.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.put('rulePlugins', _privateRuleState.toJson());
      await settings.put(
        'playback',
        const PlaybackSettings(speed: 1.5).toJson(),
      );
      await settings.put(playbackLineMemorySettingsKey, {
        'version': 1,
        'entries': [
          {
            'subjectKey': _subject.identityKey,
            'providerId': 'zeluna:guest',
            'updatedAt': DateTime(2026).millisecondsSinceEpoch,
          },
        ],
      });
      await settings.put(
        'profile',
        const UserProfileSettings()
            .copyWith(nickname: 'fanyong', uid: '31979')
            .toJson(),
      );
      await settings.put(
        'homePreferences',
        const HomePreferences(defaultTab: AnimeHomeTab.browse).toJson(),
      );
      await settings.put(
        'appearance',
        const AppearanceSettings(
          darkMode: false,
          compactMode: true,
          reduceMotion: true,
        ).toJson(),
      );
      await settings.put(
        'danmaku',
        const DanmakuSettings(enabled: false, opacity: 0.4).toJson(),
      );
      await settings.put(
        'misc',
        const MiscSettings(
          autoCheckUpdates: false,
          wifiOnlyCache: false,
          keepScreenOn: false,
          saveCrashLog: false,
        ).toJson(),
      );
      await settings.put('sourceEnabled', const {'private-source': false});
      await library.put('favorites', [
        LibraryEntry(subject: _subject, updatedAt: DateTime(2026)).toJson(),
      ]);
      await library.put('history', [
        LibraryEntry(
          subject: _subject,
          episode: _episode,
          updatedAt: DateTime(2026),
        ).toJson(),
      ]);
      await library.put('following', [
        LibraryEntry(subject: _subject, updatedAt: DateTime(2026)).toJson(),
      ]);
      await library.put('imageFavorites', [
        LibraryEntry(
          subject: _subject,
          updatedAt: DateTime(2026),
          note: '收藏封面图',
        ).toJson(),
      ]);
      await library.put('feedbacks', [
        LocalFeedback(
          id: 'guest-feedback',
          title: '游客反馈',
          content: '仅第一账号可见',
          createdAt: DateTime(2026),
          subject: _subject,
        ).toJson(),
      ]);
      await library.put('offlineTasks', [
        MediaDownloadTask(
          id: 'guest-download',
          subject: _subject,
          episode: _episode,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
          status: MediaDownloadTaskStatus.paused,
          url: 'https://media.example/video.mp4',
          headers: const {'Referer': 'https://media.example/'},
          message: '已暂停',
        ).toJson(),
      ]);
      await settings.close();
      await library.close();

      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      var state = await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      expect(state.accountSession.isSignedIn, isFalse);
      expect(state.profile.nickname, '游客');
      expect(state.favorites.single.subject.title, _subject.title);

      await controller.registerAccount(
        email: 'first@example.com',
        nickname: '第一位用户',
        password: 'first-password',
        verificationCode: '123456',
      );
      state = container.read(animeControllerProvider).requireValue;
      expect(state.accountSession.current?.email, 'first@example.com');
      expect(state.profile.nickname, '第一位用户');
      expect(state.favorites.single.subject.title, _subject.title);
      expect(state.offlineTasks.single.id, startsWith('download:v1:'));
      expect(state.offlineTasks.single.legacyId, 'guest-download');
      expect(state.offlineTasks.single.legacyIds, contains('guest-download'));
      expect(state.settings.speed, 1.5);
      expect(state.history.single.episode?.id, _episode.id);
      expect(state.following.single.subject.id, _subject.id);
      expect(state.imageFavorites.single.note, '收藏封面图');
      expect(state.feedbacks.single.id, 'guest-feedback');
      expect(state.homePreferences.defaultTab, AnimeHomeTab.browse);
      expect(state.appearance.compactMode, isTrue);
      expect(state.appearance.reduceMotion, isTrue);
      expect(state.danmaku.enabled, isFalse);
      expect(state.danmaku.opacity, 0.4);
      expect(state.misc.keepScreenOn, isFalse);
      expect(state.services.bangumiEnabled, isFalse);
      expect(
        state.rulePlugins.customRules.map((rule) => rule.id),
        contains('private-rule'),
      );
      final firstAccountId = state.accountSession.current!.id;
      final migratedSettings = await Hive.openBox<dynamic>('anime.settings.v2');
      final migratedLibrary = await Hive.openBox<dynamic>('anime.library.v2');
      expect(migratedSettings.containsKey('playback'), isFalse);
      expect(migratedSettings.containsKey('services'), isFalse);
      expect(migratedSettings.containsKey('rulePlugins'), isFalse);
      expect(migratedSettings.containsKey('homePreferences'), isFalse);
      expect(migratedSettings.containsKey('appearance'), isFalse);
      expect(migratedSettings.containsKey('danmaku'), isFalse);
      expect(migratedSettings.containsKey('misc'), isFalse);
      expect(migratedSettings.containsKey('sourceEnabled'), isFalse);
      expect(
        migratedSettings.containsKey(playbackLineMemorySettingsKey),
        isFalse,
      );
      expect(migratedLibrary.containsKey('favorites'), isFalse);
      expect(migratedLibrary.containsKey('history'), isFalse);
      expect(migratedLibrary.containsKey('following'), isFalse);
      expect(migratedLibrary.containsKey('imageFavorites'), isFalse);
      expect(migratedLibrary.containsKey('feedbacks'), isFalse);
      expect(migratedLibrary.containsKey('offlineTasks'), isFalse);
      expect(
        migratedSettings.containsKey('account.$firstAccountId.services'),
        isTrue,
      );
      expect(
        migratedSettings.containsKey('account.$firstAccountId.sourceEnabled'),
        isTrue,
      );
      expect(
        migratedSettings.containsKey(
          'account.$firstAccountId.$playbackLineMemorySettingsKey',
        ),
        isTrue,
      );
      expect(
        migratedSettings.containsKey('account.$firstAccountId.rulePlugins'),
        isTrue,
      );
      expect(
        migratedLibrary.containsKey('account.$firstAccountId.offlineTasks'),
        isTrue,
      );

      await controller.recordRecommendationFirstFrame(_subject, _episode);
      final recommendationKey =
          'account.$firstAccountId.$recommendationBehaviorStorageKey';
      final recommendationPayload = migratedLibrary.get(recommendationKey);
      expect(recommendationPayload, isA<Map>());
      expect(
        ((recommendationPayload as Map)['events'] as List).single['type'],
        RecommendationEventType.firstFrame.name,
      );
      await controller.resetRecommendationPreferences();
      expect(migratedLibrary.containsKey(recommendationKey), isFalse);
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .history
            .single
            .episode,
        _episode,
      );
      await controller.updateHomePreferences(
        state.homePreferences.copyWith(personalizedRecommendations: false),
      );
      await controller.recordRecommendationEffectiveWatch(_subject, _episode);
      expect(
        migratedLibrary.containsKey(recommendationKey),
        isFalse,
        reason: '关闭个性化后仍应保存播放进度，但不新增推荐事件',
      );
      await controller.updateHomePreferences(
        state.homePreferences.copyWith(personalizedRecommendations: true),
      );

      await controller.registerAccount(
        email: 'second@example.com',
        nickname: '第二位用户',
        password: 'second-password',
        verificationCode: '123456',
      );
      state = container.read(animeControllerProvider).requireValue;
      expect(state.accountSession.current?.email, 'second@example.com');
      expect(state.favorites, isEmpty);
      expect(state.history, isEmpty);
      expect(state.following, isEmpty);
      expect(state.imageFavorites, isEmpty);
      expect(state.feedbacks, isEmpty);
      expect(state.offlineTasks, isEmpty);
      expect(state.settings.speed, const PlaybackSettings().speed);
      expect(state.homePreferences.defaultTab, AnimeHomeTab.recommended);
      expect(state.appearance.compactMode, isFalse);
      expect(state.danmaku.enabled, const DanmakuSettings().enabled);
      expect(state.misc.keepScreenOn, isTrue);
      expect(state.services.bangumiEnabled, isFalse);
      expect(state.rulePlugins.customRules, isEmpty);
      await controller.toggleFavorite(_otherSubject);
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .favorites
            .single
            .subject,
        _otherSubject,
      );

      await controller.loginAccount(
        email: 'first@example.com',
        password: 'first-password',
      );
      state = container.read(animeControllerProvider).requireValue;
      expect(state.profile.nickname, '第一位用户');
      expect(state.favorites.single.subject.title, _subject.title);
      expect(state.offlineTasks.single.id, startsWith('download:v1:'));
      expect(state.offlineTasks.single.legacyId, 'guest-download');
      expect(state.offlineTasks.single.legacyIds, contains('guest-download'));
      expect(state.settings.speed, 1.5);
      expect(state.history.single.episode?.id, _episode.id);
      expect(state.following.single.subject.id, _subject.id);
      expect(state.imageFavorites.single.note, '收藏封面图');
      expect(state.feedbacks.single.id, 'guest-feedback');
      expect(state.homePreferences.defaultTab, AnimeHomeTab.browse);
      expect(state.appearance.compactMode, isTrue);
      expect(state.danmaku.enabled, isFalse);
      expect(state.misc.keepScreenOn, isFalse);
      expect(state.services.bangumiEnabled, isFalse);
      expect(
        state.rulePlugins.customRules.map((rule) => rule.id),
        contains('private-rule'),
      );

      await controller.signOutAccount();
      state = container.read(animeControllerProvider).requireValue;
      expect(state.accountSession.isSignedIn, isFalse);
      expect(state.profile.nickname, '游客');
      expect(state.favorites, isEmpty);
      expect(state.history, isEmpty);
      expect(state.following, isEmpty);
      expect(state.imageFavorites, isEmpty);
      expect(state.feedbacks, isEmpty);
      expect(state.offlineTasks, isEmpty);
      expect(state.settings.speed, const PlaybackSettings().speed);
      expect(state.homePreferences.defaultTab, AnimeHomeTab.recommended);
      expect(state.appearance.compactMode, isFalse);

      await Future.wait([
        controller.loginAccount(
          email: 'first@example.com',
          password: 'first-password',
        ),
        controller.loginAccount(
          email: 'second@example.com',
          password: 'second-password',
        ),
      ]);
      state = container.read(animeControllerProvider).requireValue;
      final secondAccountId = state.accountSession.current!.id;
      expect(state.accountSession.current?.email, 'second@example.com');
      expect(
        LocalAccountRepository(
          await Hive.openBox<dynamic>(LocalAccountRepository.boxName),
        ).currentAccount()?.id,
        secondAccountId,
      );
      await migratedSettings.put('account.$secondAccountId.syncState.v1', {
        'schemaVersion': 1,
        'queue': <Object?>[],
      });
      await controller.deleteCurrentAccount(password: 'second-password');
      state = container.read(animeControllerProvider).requireValue;
      expect(state.accountSession.current, isNull);
      expect(state.accountSession.available, hasLength(1));
      expect(
        migratedLibrary.containsKey('account.$secondAccountId.favorites'),
        isFalse,
      );
      expect(
        migratedSettings.containsKey('account.$secondAccountId.syncState.v1'),
        isFalse,
      );

      await controller.loginAccount(
        email: 'first@example.com',
        password: 'first-password',
      );
      await controller.resetAccountPassword(
        email: 'FIRST@example.com ',
        verificationCode: '123456',
        newPassword: 'first-password-reset',
      );
      state = container.read(animeControllerProvider).requireValue;
      expect(state.accountSession.isSignedIn, isFalse);
      expect(state.profile.nickname, '游客');
      await expectLater(
        controller.loginAccount(
          email: 'first@example.com',
          password: 'first-password',
        ),
        throwsA(isA<AccountException>()),
      );
      await controller.loginAccount(
        email: 'first@example.com',
        password: 'first-password-reset',
      );
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .accountSession
            .current
            ?.email,
        'first@example.com',
      );
    },
  );

  test(
    'pending first registration resumes safely on the next startup',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'anime-controller-account-recovery-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      final library = await Hive.openBox<dynamic>('anime.library.v2');
      final accounts = await Hive.openBox<dynamic>(
        LocalAccountRepository.boxName,
      );
      await settings.put('services', _offlineServices.toJson());
      await library.put('favorites', [
        LibraryEntry(subject: _subject, updatedAt: DateTime(2026)).toJson(),
      ]);
      final now = DateTime.now().toUtc();
      const recoveredId = 'cloud-recover-account';
      await LocalAccountRepository(accounts).beginCloudRegistration(
        account: LocalAccount(
          id: recoveredId,
          email: 'recover@example.com',
          nickname: '恢复用户',
          createdAt: now,
          lastLoginAt: now,
          cloudAuthenticated: true,
        ),
        importGuestData: true,
      );
      await LocalAccountRepository(accounts).completeRegistration(recoveredId);
      expect(LocalAccountRepository(accounts).currentAccount(), isNull);
      expect(
        LocalAccountRepository(accounts).pendingRegistration()?.account.id,
        recoveredId,
      );
      await settings.close();
      await library.close();
      await accounts.close();

      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      final state = await container.read(animeControllerProvider.future);
      expect(state.accountSession.current?.id, recoveredId);
      expect(state.accountSession.current?.email, 'recover@example.com');
      expect(state.favorites.single.subject.title, _subject.title);
      final recoveredSettings = await Hive.openBox<dynamic>(
        'anime.settings.v2',
      );
      final recoveredLibrary = await Hive.openBox<dynamic>('anime.library.v2');
      final recoveredAccounts = await Hive.openBox<dynamic>(
        LocalAccountRepository.boxName,
      );
      expect(recoveredSettings.containsKey('services'), isFalse);
      expect(recoveredLibrary.containsKey('favorites'), isFalse);
      expect(
        LocalAccountRepository(recoveredAccounts).pendingRegistration(),
        isNull,
      );
    },
  );

  test('failed guest credential migration retries on next startup', () async {
    const token = 'controller_migration_test_token_abcdefghijklmnopqrstuvwxyz';
    final root = await Directory.systemTemp.createTemp(
      'anime-controller-credential-migration-',
    );
    Hive.init(root.path);
    final settings = await Hive.openBox<dynamic>('anime.settings.v2');
    await settings.put('services', _offlineServices.toJson());
    await settings.close();

    final backend = _FaultingCredentialBackend();
    final credentialStore = BangumiCredentialStore(backend: backend);
    await credentialStore.saveToken(token: token);
    backend.failNextWrite = true;
    final firstContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(credentialStore),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    ProviderContainer? secondContainer;
    addTearDown(() async {
      secondContainer?.dispose();
      firstContainer.dispose();
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    await firstContainer.read(animeControllerProvider.future);
    final controller = firstContainer.read(animeControllerProvider.notifier);
    await controller.registerAccount(
      email: 'credential-retry@example.com',
      nickname: '凭据迁移用户',
      password: 'credential-password',
      verificationCode: '123456',
    );
    final accountId = firstContainer
        .read(animeControllerProvider)
        .requireValue
        .accountSession
        .current!
        .id;
    final activeSettings = Hive.box<dynamic>('anime.settings.v2');
    await activeSettings.put(
      'account.$accountId.$playbackLineMemorySettingsKey',
      <String, dynamic>{
        'version': 1,
        'entries': <Map<String, dynamic>>[
          <String, dynamic>{
            'subjectKey': _subject.identityKey,
            'providerId': 'zeluna:account-owned',
            'updatedAt': DateTime(2026).millisecondsSinceEpoch,
          },
        ],
      },
    );
    expect(await credentialStore.readAccessToken(), token);
    expect(await credentialStore.readAccessToken(accountId: accountId), isNull);
    final firstSettings = await Hive.openBox<dynamic>('anime.settings.v2');
    expect(firstSettings.get('credentials.pending.bangumi.v1'), accountId);

    firstContainer.dispose();
    await Hive.close();
    Hive.init(root.path);
    secondContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(credentialStore),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    await secondContainer.read(animeControllerProvider.future);

    expect(await credentialStore.readAccessToken(), isNull);
    expect(await credentialStore.readAccessToken(accountId: accountId), token);
    final recoveredSettings = await Hive.openBox<dynamic>('anime.settings.v2');
    expect(
      recoveredSettings.containsKey('credentials.pending.bangumi.v1'),
      isFalse,
    );
  });

  test(
    'TMDB guest credential follows the first account and is cleared with it',
    () async {
      const token = 'tmdb_controller_guest_token_not_a_real_secret_1234567890';
      final root = await Directory.systemTemp.createTemp(
        'anime-controller-tmdb-credential-lifecycle-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.close();

      final tmdbStore = TmdbCredentialStore(
        backend: _MemoryCredentialBackend(),
      );
      await tmdbStore.saveToken(token: token);
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(tmdbStore),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      await controller.registerAccount(
        email: 'tmdb-first@example.com',
        nickname: 'TMDB User',
        password: 'tmdb-password',
        verificationCode: '123456',
      );
      final accountId = container
          .read(animeControllerProvider)
          .requireValue
          .accountSession
          .current!
          .id;

      expect(await tmdbStore.readAccessToken(), isNull);
      expect(await tmdbStore.readAccessToken(accountId: accountId), token);
      final migratedSettings = await Hive.openBox<dynamic>('anime.settings.v2');
      expect(
        migratedSettings.containsKey('credentials.pending.tmdb.v1'),
        isFalse,
      );

      await controller.deleteCurrentAccount(password: 'tmdb-password');

      expect(await tmdbStore.readAccessToken(accountId: accountId), isNull);
      expect(
        container
            .read(animeControllerProvider)
            .requireValue
            .accountSession
            .current,
        isNull,
      );
    },
  );

  test('failed TMDB guest migration retries on the next startup', () async {
    const token = 'tmdb_controller_retry_token_not_a_real_secret_1234567890';
    final root = await Directory.systemTemp.createTemp(
      'anime-controller-tmdb-credential-retry-',
    );
    Hive.init(root.path);
    final settings = await Hive.openBox<dynamic>('anime.settings.v2');
    await settings.put('services', _offlineServices.toJson());
    await settings.close();

    final backend = _FaultingCredentialBackend();
    final tmdbStore = TmdbCredentialStore(backend: backend);
    await tmdbStore.saveToken(token: token);
    backend.failNextWrite = true;
    final firstContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(tmdbStore),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    ProviderContainer? secondContainer;
    addTearDown(() async {
      secondContainer?.dispose();
      firstContainer.dispose();
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    await firstContainer.read(animeControllerProvider.future);
    final controller = firstContainer.read(animeControllerProvider.notifier);
    await controller.registerAccount(
      email: 'tmdb-retry@example.com',
      nickname: 'TMDB Retry',
      password: 'tmdb-password',
      verificationCode: '123456',
    );
    final accountId = firstContainer
        .read(animeControllerProvider)
        .requireValue
        .accountSession
        .current!
        .id;
    expect(await tmdbStore.readAccessToken(), token);
    expect(await tmdbStore.readAccessToken(accountId: accountId), isNull);
    final firstSettings = await Hive.openBox<dynamic>('anime.settings.v2');
    expect(firstSettings.get('credentials.pending.tmdb.v1'), accountId);

    firstContainer.dispose();
    await Hive.close();
    Hive.init(root.path);
    secondContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(tmdbStore),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    await secondContainer.read(animeControllerProvider.future);

    expect(await tmdbStore.readAccessToken(), isNull);
    expect(await tmdbStore.readAccessToken(accountId: accountId), token);
    final recoveredSettings = await Hive.openBox<dynamic>('anime.settings.v2');
    expect(
      recoveredSettings.containsKey('credentials.pending.tmdb.v1'),
      isFalse,
    );
  });

  test(
    'late TMDB rejection from the previous account cannot affect the new one',
    () async {
      const firstToken =
          'tmdb_controller_account_a_token_not_a_real_secret_123456';
      const secondToken =
          'tmdb_controller_account_b_token_not_a_real_secret_654321';
      final root = await Directory.systemTemp.createTemp(
        'anime-controller-tmdb-account-switch-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.close();

      final oldRequestStarted = Completer<void>();
      final oldResponse = Completer<http.Response>();
      final authorizationHeaders = <String>[];
      final client = MockClient((request) async {
        final authorization =
            request.headers['authorization'] ??
            request.headers['Authorization'] ??
            '';
        authorizationHeaders.add(authorization);
        if (authorization == 'Bearer $firstToken') {
          if (!oldRequestStarted.isCompleted) oldRequestStarted.complete();
          return oldResponse.future;
        }
        return http.Response(
          '{"results":[]}',
          200,
          headers: const {'content-type': 'application/json'},
        );
      });
      final tmdbStore = TmdbCredentialStore(
        backend: _MemoryCredentialBackend(),
      );
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(tmdbStore),
          externalServiceHttpClientProvider.overrideWithValue(client),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        if (!oldResponse.isCompleted) {
          oldResponse.complete(http.Response('', 401));
        }
        container.dispose();
        client.close();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      await controller.registerAccount(
        email: 'tmdb-account-a@example.com',
        nickname: 'TMDB Account A',
        password: 'tmdb-password-a',
        verificationCode: '123456',
      );
      final firstAccountId = container
          .read(animeControllerProvider)
          .requireValue
          .accountSession
          .current!
          .id;
      await tmdbStore.saveToken(accountId: firstAccountId, token: firstToken);

      await controller.registerAccount(
        email: 'tmdb-account-b@example.com',
        nickname: 'TMDB Account B',
        password: 'tmdb-password-b',
        verificationCode: '123456',
      );
      final secondAccountId = container
          .read(animeControllerProvider)
          .requireValue
          .accountSession
          .current!
          .id;
      await tmdbStore.saveToken(accountId: secondAccountId, token: secondToken);
      await controller.loginAccount(
        email: 'tmdb-account-a@example.com',
        password: 'tmdb-password-a',
      );

      final repository = container.read(externalServiceRepositoryProvider);
      final staleRequest = repository.tmdbDetail(_tmdbProbeSubject());
      await oldRequestStarted.future;
      await controller.loginAccount(
        email: 'tmdb-account-b@example.com',
        password: 'tmdb-password-b',
      );
      oldResponse.complete(http.Response('', 401));

      expect(await staleRequest, isNull);
      expect(
        (await tmdbStore.readStatus(accountId: firstAccountId)).health,
        TmdbCredentialHealth.ready,
      );
      expect(
        (await tmdbStore.readStatus(accountId: secondAccountId)).health,
        TmdbCredentialHealth.ready,
      );
      expect(await repository.tmdbDetail(_tmdbProbeSubject()), isNull);
      expect(authorizationHeaders.last, 'Bearer $secondToken');
    },
  );

  Future<void> interruptedDeletion({required bool shared}) async {
    final root = await Directory.systemTemp.createTemp(
      'anime-controller-account-delete-recovery-',
    );
    Hive.init(root.path);
    final mediaFile = File('${root.path}${Platform.pathSeparator}owned.mp4');
    await mediaFile.writeAsBytes([1, 2, 3]);
    final settings = await Hive.openBox<dynamic>('anime.settings.v2');
    final library = await Hive.openBox<dynamic>('anime.library.v2');
    await settings.put('services', _offlineServices.toJson());
    await library.put('offlineTasks', [
      MediaDownloadTask(
        id: 'owned-download',
        subject: _subject,
        episode: _episode,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        status: MediaDownloadTaskStatus.paused,
        localPath: mediaFile.path,
        message: '已暂停',
      ).toJson(),
    ]);
    await settings.close();
    await library.close();

    final failingService = MediaDownloadService(
      backend: _FileDeleteBackend(failFirstDelete: true),
    );
    final firstContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        mediaDownloadServiceProvider.overrideWithValue(failingService),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    ProviderContainer? secondContainer;
    MediaDownloadService? recoveryService;
    addTearDown(() async {
      secondContainer?.dispose();
      recoveryService?.dispose();
      firstContainer.dispose();
      failingService.dispose();
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    await firstContainer.read(animeControllerProvider.future);
    final controller = firstContainer.read(animeControllerProvider.notifier);
    await controller.registerAccount(
      email: 'delete@example.com',
      nickname: '待删除用户',
      password: 'delete-password',
      verificationCode: '123456',
    );
    final accountId = firstContainer
        .read(animeControllerProvider)
        .requireValue
        .accountSession
        .current!
        .id;

    await expectLater(
      controller.deleteCurrentAccount(password: 'delete-password'),
      throwsA(isA<AccountException>()),
    );
    expect(
      firstContainer
          .read(animeControllerProvider)
          .requireValue
          .accountSession
          .hasPendingCleanup,
      isTrue,
    );
    expect(mediaFile.existsSync(), isTrue);
    final accountBox = await Hive.openBox<dynamic>(
      LocalAccountRepository.boxName,
    );
    expect(LocalAccountRepository(accountBox).pendingDeletion(), isNotNull);
    expect(accountBox.containsKey('account.$accountId'), isFalse);

    if (shared) {
      await Hive.box<dynamic>('anime.library.v2').put(
        'account.b.offlineTasks',
        [
          {
            'id': 'other',
            'legacyLocalPaths': [mediaFile.path],
          },
        ],
      );
    }
    firstContainer.dispose();
    failingService.dispose();
    await Hive.close();
    Hive.init(root.path);
    final guestSettings = await Hive.openBox<dynamic>('anime.settings.v2');
    await guestSettings.put('services', _offlineServices.toJson());
    await guestSettings.close();

    recoveryService = MediaDownloadService(backend: _FileDeleteBackend());
    secondContainer = ProviderContainer(
      overrides: [
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        mediaDownloadServiceProvider.overrideWithValue(recoveryService),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
      ],
    );
    final recovered = await secondContainer.read(
      animeControllerProvider.future,
    );
    expect(recovered.accountSession.current, isNull);
    expect(recovered.accountSession.available, isEmpty);
    expect(recovered.accountSession.hasPendingCleanup, isFalse);
    expect(mediaFile.existsSync(), shared);
    if (shared) expect(await mediaFile.readAsBytes(), [1, 2, 3]);
    final recoveredAccounts = await Hive.openBox<dynamic>(
      LocalAccountRepository.boxName,
    );
    expect(LocalAccountRepository(recoveredAccounts).pendingDeletion(), isNull);
    final recoveredSettings = Hive.box<dynamic>('anime.settings.v2');
    expect(
      recoveredSettings.containsKey(
        'account.$accountId.$playbackLineMemorySettingsKey',
      ),
      isFalse,
    );
  }

  test(
    'interrupted account deletion resumes on next startup',
    () => interruptedDeletion(shared: false),
  );
  test(
    'resumed deletion preserves a file now owned by another account',
    () => interruptedDeletion(shared: true),
  );

  test(
    'cloud account sync is local-first, merges pulls, and isolates logout',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'anime-controller-cloud-sync-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('anime.settings.v2');
      await settings.put('services', _offlineServices.toJson());
      await settings.close();
      final cloud = _SyncCloudAccountService();
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(cloud),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _MemoryCredentialBackend()),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(
            const _EmptySourceCatalogRepository(),
          ),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });
      await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);

      await controller.registerAccount(
        email: 'sync@example.com',
        nickname: '同步用户',
        password: 'sync-password',
        verificationCode: '123456',
      );
      await _waitForSync(
        () =>
            container
                .read(animeControllerProvider)
                .requireValue
                .syncStatus
                .phase ==
            SyncPhase.synced,
      );
      cloud.pushed.clear();

      expect(await controller.toggleFavorite(_subject), isTrue);
      expect(
        container.read(animeControllerProvider).requireValue.favorites,
        hasLength(1),
        reason: 'local UI updates before the cloud acknowledgement',
      );
      await _waitForSync(
        () => cloud.pushed.any(
          (batch) =>
              batch.any((item) => item.type == CloudSyncRecordType.favorite),
        ),
      );
      await _waitForSync(
        () =>
            container
                .read(animeControllerProvider)
                .requireValue
                .syncStatus
                .phase ==
            SyncPhase.synced,
      );

      final remote = CloudSyncMutation.library(
        mutationId: 'sync:v1:remote-device:00000001',
        type: CloudSyncRecordType.following,
        entry: LibraryEntry(
          subject: _subject,
          updatedAt: DateTime.utc(2026, 8, 8),
        ),
      );
      cloud.addRemote(remote);
      final pushesBeforePull = cloud.pushed.length;
      await controller.synchronizeCloud();
      expect(
        container.read(animeControllerProvider).requireValue.following,
        hasLength(1),
      );
      expect(
        cloud.pushed,
        hasLength(pushesBeforePull),
        reason: 'pull must not echo',
      );

      await controller.signOutAccount();
      expect(
        container.read(animeControllerProvider).requireValue.syncStatus.phase,
        SyncPhase.localOnly,
      );
      final pushesBeforeGuestMutation = cloud.pushed.length;
      await controller.toggleFavorite(_subject);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cloud.pushed, hasLength(pushesBeforeGuestMutation));
    },
  );
}

class _SyncCloudAccountService extends FakeCloudAccountService
    implements CloudSyncTransport {
  final pushed = <List<CloudSyncMutation>>[];
  final _records = <CloudSyncRecord>[];
  var _revision = 0;

  @override
  Future<CloudSyncPushResult> push(List<CloudSyncMutation> mutations) async {
    pushed.add(List<CloudSyncMutation>.from(mutations));
    final acknowledged = mutations
        .map((mutation) {
          final record = _record(mutation, ++_revision);
          _records.removeWhere(
            (item) =>
                item.type == record.type && item.recordId == record.recordId,
          );
          _records.add(record);
          return record;
        })
        .toList(growable: false);
    return CloudSyncPushResult(
      acknowledged: acknowledged,
      nextRevision: acknowledged.last.serverRevision,
    );
  }

  @override
  Future<CloudSyncPullResult> pull({
    required int afterRevision,
    int limit = 200,
  }) async {
    final records = _records
        .where((item) => item.serverRevision > afterRevision)
        .take(limit)
        .toList(growable: false);
    return CloudSyncPullResult(
      records: records,
      nextRevision: records.isEmpty
          ? afterRevision
          : records.last.serverRevision,
    );
  }

  void addRemote(CloudSyncMutation mutation) {
    final record = _record(mutation, ++_revision);
    _records.removeWhere(
      (item) => item.type == record.type && item.recordId == record.recordId,
    );
    _records.add(record);
  }

  CloudSyncRecord _record(CloudSyncMutation mutation, int revision) =>
      CloudSyncRecord.fromJson({
        'type': mutation.type.wireName,
        'record_id': mutation.recordId,
        'payload': mutation.payload,
        'deleted': mutation.deleted,
        'client_mutation_id': mutation.mutationId,
        'server_revision': revision,
      });
}

Future<void> _waitForSync(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for cloud sync.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _MemoryCredentialBackend implements CredentialBackend {
  final values = <String, String>{};

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }
}

class _FaultingCredentialBackend extends _MemoryCredentialBackend {
  bool failNextWrite = false;

  @override
  Future<void> write(String key, String value) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('simulated secure write failure');
    }
    await super.write(key, value);
  }
}

class _FailingCatalog extends BangumiMetadataRepository {
  _FailingCatalog(http.Client client) : super(client: client);

  bool fail = false;

  @override
  AnimeHomeFeed fallbackHomeFeed() {
    if (!fail) return super.fallbackHomeFeed();
    fail = false;
    throw StateError('interrupted after settings and library load');
  }
}

class _EmptySourceCatalogRepository extends SourceCatalogRepository {
  const _EmptySourceCatalogRepository();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}

class _FileDeleteBackend implements MediaDownloadBackend {
  _FileDeleteBackend({this.failFirstDelete = false});

  final bool failFirstDelete;
  var _deleteAttempts = 0;

  @override
  Future<MediaDownloadResult> download({
    required MediaDownloadRequest request,
    required MediaDownloadControl control,
    required void Function(MediaDownloadProgress progress) onProgress,
  }) => throw UnsupportedError('Downloads are not used by this test');

  @override
  Future<void> deleteFile(String path) async {
    _deleteAttempts++;
    if (failFirstDelete && _deleteAttempts == 1) {
      throw const FileSystemException('simulated delete interruption');
    }
    final file = File(path);
    if (await file.exists()) await file.delete();
  }

  @override
  Future<bool> fileExists(String path) => File(path).exists();

  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    final file = File(path);
    if (!await file.exists()) {
      return const MediaDownloadVerification(
        status: MediaDownloadFileStatus.missing,
      );
    }
    final bytes = await file.length();
    return MediaDownloadVerification(
      status: expectedBytes == null || expectedBytes == bytes
          ? MediaDownloadFileStatus.valid
          : MediaDownloadFileStatus.corrupt,
      bytes: bytes,
    );
  }

  @override
  Future<List<MediaDownloadStorageEntry>> listStorageEntries() async =>
      const [];
}

const _offlineServices = ExternalServiceSettings(
  mediaMetadataEnabled: false,
  tmdbEnabled: false,
  cinemetaEnabled: false,
  peerTubeEnabled: false,
  wikimediaCommonsEnabled: false,
  anilistEnabled: false,
  jikanEnabled: false,
  kitsuEnabled: false,
  bangumiEnabled: false,
  publicCollectionSyncEnabled: false,
  bilibiliSubtitleEnabled: false,
  dandanplayDanmakuEnabled: false,
  bilibiliDanmakuEnabled: false,
);

class _FixtureTorrents extends DmhySourceAdapter {
  @override
  Future<SourceAdapterBatch<TorrentResource>> search({
    required Iterable<VideoSource> sources,
    required String query,
    int limit = 60,
  }) async => SourceAdapterBatch(
    items: [
      for (final (title, category) in [
        ('蓝色情人节', '剧情'),
        ('测试影片 A', '情色片'),
        ('测试影片 B【成人影片】', '电影'),
      ])
        TorrentResource(
          id: title,
          sourceId: 'mock',
          sourceName: '样例',
          title: title,
          category: category,
          magnetUri: Uri(),
          infoHash: '',
        ),
    ],
  );
}

const _subject = AnimeSubject(
  id: 101,
  title: '游客收藏',
  originalTitle: 'Guest Favorite',
  summary: '用于验证首次账号迁移',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: '测试',
  language: '中文',
  region: '中国',
  status: '完结',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'test',
);

const _otherSubject = AnimeSubject(
  id: 202,
  title: '第二账号收藏',
  originalTitle: 'Second Account Favorite',
  summary: '用于验证账号数据隔离',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: '测试',
  language: '中文',
  region: '中国',
  status: '完结',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'test',
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 101,
  number: 1,
  title: '第一集',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '',
);

final _privateRuleState = RulePluginState(
  installedIds: const {'private-rule'},
  enabledIds: const {'private-rule'},
  customRules: [
    RulePlugin(
      id: 'private-rule',
      name: '私密源',
      version: '1.0',
      source: RuleSourceKind.custom,
      contentType: RuleContentType.anime,
      engine: 'native',
      updatedAt: DateTime(2026),
      qualityScore: 60,
      tags: const ['私密'],
      baseUrl: 'https://private.example',
      searchUrl: 'https://private.example/search?q=@keyword',
      searchable: true,
      quickSearch: true,
      filterable: false,
      requiresPrivateAuth: true,
      rawConfig: const {'Cookie': 'session=private'},
    ),
  ],
);

AnimeSubject _tmdbProbeSubject() => const AnimeSubject(
  id: 603,
  title: '凭证探针',
  originalTitle: '',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: '电影',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'tmdb:movie',
);
