import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/credential_backend.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/tmdb_credential_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:flutter/foundation.dart' show debugPrint, listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'support/fake_cloud_account_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('catalog lifecycle, stable backend, real Hive and providers', () async {
    final root = await Directory.systemTemp.createTemp('life-catalog-');
    Hive.init(root.path);
    final settings = await Hive.openBox<dynamic>('anime.settings.v2');
    await settings.put(
      'services',
      _offlineServices
          .copyWith(
            playbackBackendEnabled: true,
            playbackBackendSelfHosted: true,
            playbackBackendEndpoint: 'https://catalog.example',
            mediaMetadataEnabled: true,
          )
          .toJson(),
    );
    await settings.close();
    var now = DateTime(2026, 12, 27, 8);
    var homeCalls = 0, generation = 0, outage = false;
    final requests = <String>[];
    final started = <int, Completer<void>>{};
    final release = <int, Completer<void>>{};
    final mock = MockClient((request) async {
      final route = request.url.path;
      requests.add(route);
      if (!route.contains('/catalog/home/')) return http.Response('', 503);
      homeCalls++;
      if (outage) return http.Response('', 503);
      final type = request.url.pathSegments.last;
      final rows = <Map<String, Object>>[];
      final start =
          (const {'anime': 100000, 'tv': 200000, 'movie': 300000}[type] ?? 0) +
          generation * 1000;
      if (type == 'anime' && started.containsKey(generation)) {
        started[generation]!.complete();
        await release[generation]!.future;
      }
      final key = type == 'anime' ? 'bangumi' : 'tmdb:$type';
      for (int i = 1; i <= 240; i++) {
        final id = start + i;
        rows.add({
          'stable_id': '$key:$id',
          'title': 'Work $id',
          'original_title': 'Original $id',
          'summary': 'Local sample $id',
          'platform': type == 'movie' ? 'Movie' : 'TV',
          'date': "2025-01-${((i % 28) + 1).toString().padLeft(2, '0')}",
          'language': type == 'anime' ? 'ja' : 'en',
          'region': type == 'anime' ? 'JP' : 'US',
          'genres': ['Genre ${i % 10}'],
          'total_episodes': type == 'movie' ? 1 : 12,
          'rating': 7.5 + (i % 15) * .1,
          'rating_count': 4000 - i * 10,
        });
      }
      return http.Response.bytes(
        utf8.encode(jsonEncode(rows)),
        200,
        headers: {'content-type': 'application/json;charset=utf-8'},
      );
    });
    ProviderContainer boot() => ProviderContainer(
      overrides: [
        recommendationClockProvider.overrideWithValue(() => now),
        cloudAccountServiceProvider.overrideWithValue(
          FakeCloudAccountService(),
        ),
        bangumiCredentialStoreProvider.overrideWithValue(
          BangumiCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        tmdbCredentialStoreProvider.overrideWithValue(
          TmdbCredentialStore(backend: _MemoryCredentialBackend()),
        ),
        bangumiBuiltInAccessTokenProvider.overrideWithValue(null),
        tmdbBuiltInAccessTokenProvider.overrideWithValue(null),
        sourceCatalogRepositoryProvider.overrideWithValue(
          const _EmptySourceCatalogRepository(),
        ),
        bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
          EmptyBundledCommunitySubscriptionRepository(),
        ),
        selfHostedBackendHttpClientProvider(false).overrideWithValue(mock),
        zelunaBackendHttpClientProvider.overrideWithValue(mock),
        externalServiceHttpClientProvider.overrideWithValue(mock),
        bangumiMetadataHttpClientProvider.overrideWithValue(mock),
      ],
    );
    ProviderContainer? active;
    AnimeController getController() =>
        active!.read(animeControllerProvider.notifier);
    AnimeState getState() => active!.read(animeControllerProvider).requireValue;
    Box<dynamic> library() => Hive.box<dynamic>('anime.library.v2');
    addTearDown(() async {
      active?.dispose();
      await Hive.close();
      mock.close();
    });
    Future<void> settle() async {
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        await library().flush();
      }
    }

    var changes = 0;
    Future<void> open() async {
      final c = active = boot();
      await c.read(animeControllerProvider.future);
      c.listen(animeControllerProvider, (a, b) {
        if (!identical(a?.value?.homeFeed, b.value?.homeFeed)) changes++;
      });
      await getController().openRecommendations();
      await settle();
    }

    Future<void> close() async {
      await settle();
      active!.dispose();
      active = null;
      await Hive.close();
      Hive.init(root.path);
    }

    List<String> ids() =>
        getState().homeFeed.visiblePicks.map((s) => s.identityKey).toList();
    int served() =>
        ((library().get(recommendationServedStorageKey)?['events'] ?? [])
                as List)
            .length;
    int cursor() =>
        (library().get('recommendation.daily_rotation.v1')?['nonce'] ?? 0)
            as int;
    var prev = <String>[], servedAt = 0, homeAt = 0, changesAt = 0;
    final result = <String, Map>{};
    void trace(String label) {
      final now = ids(), counts = served();
      final row = {
        'n': now.length,
        'retained': prev.toSet().intersection(now.toSet()).length,
        'top8': prev.take(8).toSet().intersection(now.take(8).toSet()).length,
        'same': listEquals(prev, now),
        'servedDelta': counts - servedAt,
        'homeCalls': homeCalls - homeAt,
        'changes': changes - changesAt,
        'nonce': cursor(),
        'history': getState().history.length,
        'following': getState().following.length,
        'favorites': getState().favorites.length,
      };
      result[label] = row;
      debugPrint('LIFECYCLE $label ${jsonEncode(row)}');
      prev = now;
      servedAt = counts;
      homeAt = homeCalls;
      changesAt = changes;
    }

    Future<void> step(String label, FutureOr<void> Function() action) async {
      await action();
      await settle();
      trace(label);
    }

    await open();
    if (library().get(CatalogController.homeFeedCacheKey) == null) {
      for (
        var i = 0;
        i < 80 && library().get(CatalogController.homeFeedCacheKey) == null;
        i++
      ) {
        await settle();
      }
    }
    trace('cold');
    expect(homeCalls, 3, reason: requests.join(','));
    expect(ids(), hasLength(25));
    expect(served(), 25, reason: 'The placeholder is not a second feed');
    expect(cursor(), 0);
    await close();
    await open();
    trace('reopen');
    expect(result['reopen']!['homeCalls'], 0);
    final c = getController();
    final visible = getState().homeFeed.visiblePicks.skip(1).first;
    await step('firstDetail', () async {
      await c.detail(visible);
    });
    await step('secondDetail', () async {
      await c.detail(getState().homeFeed.hero);
    });
    final sorted = await c.discoverSubjects(sort: CatalogSortMode.topRated);
    trace('tabTopRated');
    expect(sorted, hasLength(240));
    await step('favorite', () async {
      await c.toggleFavorite(visible);
    });
    await step('follow', () async {
      await c.toggleFollowing(visible);
    });
    final end = c.beginPlaybackSession();
    final episode = AnimeEpisode(
      id: visible.id,
      subjectId: visible.id,
      number: 1,
      title: 'ep1',
      airdate: '2025-01-02',
      duration: '24:00',
      description: '',
    );
    await step('playing', () async {
      await c.recordRecommendationFirstFrame(visible, episode);
    });
    await step('return', end);
    await step('pull', c.refreshHome);
    await step('repeatPull', c.refreshHome);
    final sorted2 = await c.discoverSubjects(sort: CatalogSortMode.topRated);
    expect(
      sorted2.map((e) => e.identityKey),
      orderedEquals(sorted.map((e) => e.identityKey)),
    );
    outage = true;
    await step('pullOffline', c.refreshHome);
    await step('rotateOffline', c.rotateRecommendations);
    outage = false;
    await close();
    await open();
    trace('reopenAfterRotate');
    await close();
    final box = await Hive.openBox<dynamic>('anime.library.v2');
    final key = CatalogController.animeMetadataCacheKey;
    await box.put(key, {
      ...box.get(key) as Map,
      'fetchedAt': DateTime.utc(2020).toIso8601String(),
    });
    await box.close();
    await open();
    trace('staleTabStart');
    generation = 1;
    await step('staleTabUpdate', () async {
      await getController().discoverSubjects(
        sort: CatalogSortMode.topRated,
        waitForRefresh: true,
      );
    });
    await step('freshPull', getController().refreshHome);
    final fresh = getController();
    final pinnedHome = ids();
    final pinnedShelves = <List<String>>[];
    final shelves = [
      fresh.discoverSubjects,
      fresh.seriesSubjects,
      fresh.movieSubjects,
    ];
    for (final load in shelves) {
      final first = await load();
      expect(first, hasLength(240));
      final top = first.take(recommendationShelfSize).toSet();
      final same = await load(waitForRefresh: true);
      expect(same, orderedEquals(first));
      final visible = first.first;
      await fresh.markRecommendationNotInterested(visible);
      final after = await load();
      expect(
        after.map((s) => s.identityKey),
        orderedEquals([
          ...first.skip(1).map((s) => s.identityKey),
          visible.identityKey,
        ]),
      );
      expect(
        ids(),
        pinnedHome,
        reason: 'Feedback on another surface does not replace the home batch',
      );
      final type = subjectContentTypeOf(visible);
      await fresh.invalidateMetadataCache(type.name);
      final next = await load(waitForRefresh: true);
      final prior = top.map((x) => x.identityKey).toSet();
      expect(
        next
            .take(recommendationShelfSize)
            .where((s) => prior.contains(s.identityKey)),
        isEmpty,
      );
      expect(ids(), pinnedHome);
      pinnedShelves.add(next.map((s) => s.identityKey).toList());
    }
    final dismiss = getState().homeFeed.recommended.first;
    final replacementPool =
        await shelves[subjectContentTypeOf(dismiss).index]();
    final reserved = replacementPool.firstWhere(
      (item) => !pinnedHome.contains(item.identityKey),
    );
    await fresh.toggleFavorite(reserved);
    await settle();
    final priorSelection = library().get(recommendationDailyRotationStorageKey);
    await fresh.markRecommendationNotInterested(dismiss);
    expect(
      ids(),
      isNot(contains(reserved.identityKey)),
      reason: 'A locally saved work cannot fill a gap on the home page',
    );
    expect(ids(), isNot(contains(dismiss.identityKey)));
    expect(ids().where(pinnedHome.contains), hasLength(24));
    for (final name in [
      'pull',
      'repeatPull',
      'pullOffline',
      'rotateOffline',
      'freshPull',
    ]) {
      expect(
        result[name]!['retained'],
        lessThanOrEqualTo(6),
        reason: '$name must open a new batch',
      );
    }
    for (final name in [
      'reopen',
      'reopenAfterRotate',
      'staleTabStart',
      'firstDetail',
      'secondDetail',
      'tabTopRated',
      'favorite',
      'follow',
      'playing',
      'return',
      'staleTabUpdate',
    ]) {
      expect(
        result[name]!['same'],
        isTrue,
        reason: '$name should not replace recommendations',
      );
      expect(
        result[name]!['servedDelta'],
        0,
        reason: '$name is not another exposure',
      );
    }
    final remaining = ids();
    await close();
    await open();
    expect(ids(), orderedEquals(remaining));
    final afterRestart = getController();
    final again = [
      afterRestart.discoverSubjects,
      afterRestart.seriesSubjects,
      afterRestart.movieSubjects,
    ];
    for (var i = 0; i < again.length; i++) {
      final prior = pinnedShelves[i];
      final rows = await again[i]();
      final withoutDismissed = prior.where((id) => id != dismiss.identityKey);
      expect(
        rows.map((s) => s.identityKey).where((id) => id != dismiss.identityKey),
        orderedEquals(withoutDismissed),
      );
    }
    // The behaviour write committed, then the app stopped before the
    // replacement day table reached disk. Keep every other store intact.
    await library().put(recommendationDailyRotationStorageKey, priorSelection);
    await close();
    await open();
    expect(ids(), orderedEquals(remaining));
    expect(ids(), isNot(contains(dismiss.identityKey)));
    final before = getState();
    final count = homeCalls;
    generation = 2;
    now = DateTime(2026, 12, 27, 22);
    await close();
    await open();
    // Six-hour metadata expiry is independent of the day's display order.
    expect(homeCalls, count + 3);
    expect(ids(), orderedEquals(remaining));
    expect(
      (await getController().movieSubjects()).map((s) => s.identityKey),
      orderedEquals(
        (await getController().movieSubjects(
          waitForRefresh: true,
        )).map((s) => s.identityKey),
      ),
    );
    final foreground = getController();
    final stale = ids();
    final requestCount = requests.length;
    now = DateTime(2026, 12, 28, 8);
    await Future.wait([
      foreground.openRecommendations(),
      foreground.openRecommendations(),
    ]);
    await settle();
    expect(ids().toSet().intersection(stale.toSet()), isEmpty);
    expect(cursor(), 0);
    expect(homeCalls, count + 6);
    expect(
      requests.length - requestCount,
      6,
      reason: 'Only one primary and one sampled page per type',
    );
    final nextDay = ids();
    final nextShelf = await foreground.seriesSubjects();
    expect(nextShelf.every((s) => s.id > 202000), isTrue);
    expect(getState().history.length, before.history.length);
    expect(getState().following.length, before.following.length);
    expect(getState().favorites.length, before.favorites.length);
    await close();
    await open();
    expect(ids(), orderedEquals(nextDay));
    expect(
      (await getController().seriesSubjects()).map((s) => s.identityKey),
      orderedEquals(nextShelf.map((s) => s.identityKey)),
    );
    final playback = getController();
    final exit = playback.beginPlaybackSession();
    now = DateTime(2027, 1, 1, 8);
    await playback.openRecommendations();
    expect(ids(), orderedEquals(nextDay));
    await exit();
    await playback.openRecommendations();
    await settle();
    expect(ids(), isNot(orderedEquals(nextDay)));

    // The old request completes first. Even its fallback must not win a
    // later explicit refresh or change the pinned category on the next visit.
    for (final sort in [
      CatalogSortMode.recommended,
      CatalogSortMode.topRated,
    ]) {
      Future<List<AnimeSubject>> refresh() async {
        await playback.invalidateMetadataCache('anime');
        return playback.discoverSubjects(waitForRefresh: true, sort: sort);
      }

      Future<void> waitFor(int turn) =>
          started[turn]!.future.timeout(const Duration(seconds: 3));

      final old = ++generation;
      final current = old + 1;
      for (final id in [old, current]) {
        started[id] = Completer();
        release[id] = Completer();
      }
      final pending = refresh();
      await waitFor(old);
      generation = current;
      final next = refresh();
      await waitFor(current);
      release[old]!.complete();
      await pending;
      release[current]!.complete();
      final rows = await next;
      final reopened = await playback.discoverSubjects(
        waitForRefresh: true,
        sort: sort,
      );
      final explicit = await playback.discoverSubjects(
        waitForRefresh: true,
        sort: CatalogSortMode.topRated,
      );
      final minimum = 100000 + current * 1000;
      expect(explicit.first.id, greaterThan(minimum));
      expect(rows, hasLength(240));
      expect(rows.map((s) => s.id), everyElement(greaterThan(minimum)));
      expect(reopened.map((s) => s.id), orderedEquals(rows.map((s) => s.id)));
    }
    await close();
  });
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

class _EmptySourceCatalogRepository extends SourceCatalogRepository {
  const _EmptySourceCatalogRepository();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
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
