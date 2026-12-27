import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/credential_backend.dart';
import 'package:anime/src/data/tmdb_credential_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_cloud_account_service.dart';

const _faces = {'anime': 'anime', 'series': 'tv', 'movie': 'movie'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mode in [
    'all',
    'private',
    'reenable',
    'rotate',
    ..._faces.keys,
    'tiny',
    'new source',
    'midnight',
    'playback',
    'offline player',
    'preference during fetch',
    'playback during fetch',
    'failed shelf refresh',
  ]) {
    test('guest daily recommendations recover after $mode', () async {
      final missing = switch (mode) {
        'tiny' ||
        'midnight' ||
        'playback' ||
        'new source' ||
        'failed shelf refresh' => const <String>{},
        _ when _faces.containsKey(mode) => {mode},
        _ => _faces.keys.toSet(),
      };
      final charts = _faces.map(
        (face, api) => MapEntry(face, _chart(api, mode == 'tiny' ? 3 : 24)),
      );
      var offline = true;
      var now = DateTime(2026, 12, 27, 8);
      final delay = Completer<void>();
      final started = Completer<void>();
      var sampleCalls = 0;
      var rejectRefresh = false;
      final client = MockClient((request) async {
        if (request.url.host == 'offline.example') {
          return http.Response('', 503);
        }
        final path = request.url.path;
        if (mode == 'all' &&
            path.contains('/catalog/') &&
            !path.contains('/catalog/home/')) {
          sampleCalls++;
        }
        if (mode.endsWith('during fetch')) {
          if (path.contains('/catalog/home/')) {
            if (!started.isCompleted) started.complete();
            await delay.future;
          } else if (path.contains('/catalog/')) {
            sampleCalls++;
          }
        }
        for (final entry in _faces.entries) {
          if (!path.endsWith('/catalog/home/${entry.value}')) continue;
          if (rejectRefresh || offline && missing.contains(entry.key)) break;
          return http.Response(
            jsonEncode(charts[entry.key]),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('', 503);
      });
      addTearDown(client.close);
      addTearDown(Hive.close);
      Future<Box<dynamic>> memory(String name) =>
          Hive.openBox<dynamic>(name, bytes: Uint8List(0));
      await memory(LocalAccountRepository.boxName);
      final library = await memory('anime.library.v2');
      final settings = await memory('anime.settings.v2');
      await settings.put('services', _services.toJson());

      final container = ProviderContainer(
        overrides: [
          recommendationClockProvider.overrideWithValue(() => now),
          cloudAccountServiceProvider.overrideWithValue(
            FakeCloudAccountService(),
          ),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: _NoCredentials()),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: _NoCredentials()),
          ),
          bangumiBuiltInAccessTokenProvider.overrideWithValue(null),
          tmdbBuiltInAccessTokenProvider.overrideWithValue(null),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            EmptyBundledCommunitySubscriptionRepository(),
          ),
          selfHostedBackendHttpClientProvider(false).overrideWithValue(client),
          zelunaBackendHttpClientProvider.overrideWithValue(client),
          externalServiceHttpClientProvider.overrideWithValue(client),
          bangumiMetadataHttpClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(animeControllerProvider.notifier);
      AnimeState state() =>
          container.read(animeControllerProvider).requireValue;
      Future<Map<String, List<String>>> browse() async {
        await controller.openRecommendations();
        final pages = {
          'anime': await controller.discoverSubjects(waitForRefresh: true),
          'series': await controller.seriesSubjects(waitForRefresh: true),
          'movie': await controller.movieSubjects(waitForRefresh: true),
        };
        // Drain the serial writes to the in-memory Hive boxes.
        await Future<void>.delayed(Duration.zero);
        return pages.map(
          (k, rows) => MapEntry(k, rows.map((s) => s.identityKey).toList()),
        );
      }

      Map<dynamic, dynamic> saved() =>
          library.get(recommendationDailyRotationStorageKey)?['pages'] ??
          const {};
      List<dynamic> impressions() =>
          library.get(recommendationServedStorageKey)?['events'] ?? const [];
      await container.read(animeControllerProvider.future);
      expect(state().accountSession.current, isNull);
      if (mode.endsWith('during fetch')) {
        offline = false;
        final opening = controller.openRecommendations();
        await started.future;
        if (mode == 'playback during fetch') {
          final exit = controller.beginPlaybackSession();
          delay.complete();
          await opening;
          await Future<void>.delayed(Duration.zero);
          expect(saved(), isEmpty);
          final requested = sampleCalls;
          await exit();
          await Future<void>.delayed(Duration.zero);
          expect(saved().keys, containsAll(['home', ..._faces.keys]));
          expect(sampleCalls, requested);
          return;
        }
        final options = state().homePreferences;
        await controller.updateHomePreferences(
          options.copyWith(personalizedRecommendations: false),
        );
        delay.complete();
        await opening;
        await Future<void>.delayed(Duration.zero);
        expect(saved().keys, containsAll(['home', ..._faces.keys]));
        expect(impressions(), isEmpty);
        expect(sampleCalls, lessThanOrEqualTo(3));
        expect(state().homeFeed.recommended, hasLength(24));
        return;
      }
      final before = await browse();
      if (mode == 'all') {
        await controller.openRecommendations();
        await controller.openRecommendations();
        expect(
          sampleCalls,
          3,
          reason: 'Offline retries must only reload the primary charts',
        );
      }
      for (final face in missing) {
        expect(saved(), isNot(contains(face)));
        expect(impressions().where((e) => e['surface'] == face), isEmpty);
      }
      if (missing.length == _faces.length) expect(saved(), isEmpty);
      if (mode == 'failed shelf refresh') {
        rejectRefresh = true;
        await controller.invalidateMetadataCache('anime');
        expect(
          (await controller.discoverSubjects(
            waitForRefresh: true,
          )).map((s) => s.identityKey),
          before['anime'],
        );
        rejectRefresh = false;
        expect(
          (await controller.discoverSubjects(
            waitForRefresh: true,
          )).map((s) => s.identityKey),
          before['anime'],
        );
        return;
      }
      if (mode == 'new source') {
        final previous = state().homeFeed.hero.identityKey;
        final epoch = state().recommendationEpoch;
        final old = before.values.expand((x) => x).toSet();
        expect(old, contains(previous));
        await controller.updateServices(
          _services.copyWith(
            playbackBackendEndpoint: 'https://offline.example',
          ),
        );
        await controller.openRecommendations();
        expect(
          state().homeFeed.visiblePicks
              .map((s) => s.identityKey)
              .where(old.contains),
          isEmpty,
        );
        expect(state().recommendationEpoch, greaterThan(epoch));
        return;
      }
      if (mode == 'midnight') {
        final epoch = state().recommendationEpoch;
        now = now.add(const Duration(days: 1));
        controller.rotateRecommendations();
        await controller.openRecommendations();
        await Future<void>.delayed(Duration.zero);
        expect(saved().keys, containsAll(['home', ..._faces.keys]));
        expect(state().recommendationEpoch, greaterThan(epoch));
        expect(library.get(recommendationDailyRotationStorageKey)['nonce'], 0);
        return;
      }
      if (mode == 'playback' || mode == 'offline player') {
        final exit = controller.beginPlaybackSession();
        final count = impressions().length;
        if (mode == 'playback') now = now.add(const Duration(days: 1));
        offline = false;
        await controller.openRecommendations();
        if (mode == 'playback') await controller.seriesSubjects();
        await Future<void>.delayed(Duration.zero);
        expect(impressions(), hasLength(count));
        await exit();
        await Future<void>.delayed(Duration.zero);
        expect(saved().keys, containsAll(['home', ..._faces.keys]));
        expect(
          library.get(recommendationDailyRotationStorageKey)['dayKey'],
          recommendationLocalDayKey(now),
        );
        return;
      }
      if (mode == 'private' || mode == 'reenable') {
        final options = state().homePreferences;
        await controller.updateHomePreferences(
          options.copyWith(personalizedRecommendations: false),
        );
        if (mode == 'reenable') await controller.updateHomePreferences(options);
      }
      if (mode == 'rotate') controller.rotateRecommendations();

      offline = false;
      final after = await browse();
      expect(saved(), contains('home'));
      for (final face in _faces.keys) {
        final expected = charts[face]!.map((r) => r['stable_id']);
        expect(after[face], unorderedEquals(expected));
        expect(saved()[face], hasLength(expected.length));
        if (!missing.contains(face)) expect(after[face], before[face]);
      }
      if (missing.length == _faces.length) {
        expect(state().homeFeed.recommended, hasLength(24));
      }
      final ledger = List.of(impressions());
      expect(ledger, mode == 'private' ? isEmpty : isNotEmpty);
      expect(await browse(), after);
      expect(impressions(), ledger);
    });
  }
}

List<Map<String, Object>> _chart(String type, int count) {
  final first = const {'anime': 100000, 'tv': 200000, 'movie': 300000}[type]!;
  final source = type == 'anime' ? 'bangumi' : 'tmdb:$type';
  return [
    for (int id = first; id < first + count; id++)
      {
        'stable_id': '$source:$id',
        'title': 'Title $id',
        'platform': type == 'movie' ? 'Movie' : 'TV',
        'date': '2025-01-03',
        'genres': ['Mystery'],
        'rating': 8,
        'rating_count': 500,
      },
  ];
}

class _NoCredentials implements CredentialBackend {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
  @override
  Future<void> delete(String key) async {}
}

const _services = ExternalServiceSettings(
  playbackBackendEnabled: true,
  playbackBackendSelfHosted: true,
  playbackBackendEndpoint: 'https://catalog.example',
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
