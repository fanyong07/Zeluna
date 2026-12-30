import 'dart:convert';
import 'dart:typed_data';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_playback_history.dart';
import 'package:anime/src/playback/anime_route_order.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const show = AnimeSubject(
  id: 101,
  title: 'private-series',
  originalTitle: 'private-original',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '',
  platform: 'TV',
  language: 'ja',
  region: 'JP',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 24,
);
AnimeEpisode episode({int id = 2, int? season = 1, int subjectId = 101}) =>
    AnimeEpisode(
      id: id,
      subjectId: subjectId,
      number: id,
      title: 'private-episode',
      airdate: null,
      duration: '',
      description: '',
      seasonNumber: season,
      seasonEpisodeNumber: id,
    );

PlaybackLine line({
  String source = '源A-2',
  String? name,
  String quality = '1080P',
  String title = '第2集 简中 日语',
  int episodeId = 2,
  int? height,
  bool mirror = true,
  bool verified = true,
  bool? episodeMirror,
  bool feature = false,
  bool? matched,
  bool? episodeFound,
  bool captionAdRisk = false,
  String inventory = '',
  bool live = false,
  String? tag,
  String diagnostic = '',
  DateTime? expires,
  String? url = 'https://media.example/show/master.m3u8?ticket=private-ticket',
}) => PlaybackLine(
  id: 'ep-$episodeId-$source',
  episodeId: episodeId,
  providerId: source,
  providerName: name ?? source,
  sourceName: tag ?? source,
  sourceInventoryId: inventory,
  isLive: live,
  expiresAt: expires,
  diagnosticStatus: diagnostic,
  matched: matched,
  episodeFound: episodeFound,
  title: title,
  quality: quality,
  videoHeight: height,
  format: 'HLS',
  url: url,
  headers: const {'X-Test': 'private-header'},
  animeMirror: mirror,
  animeEpisodeMirror: episodeMirror ?? (mirror && !feature),
  animeFeatureMirror: feature,
  available: verified,
  serverVerified: verified,
  requiresClientProbe: !verified,
  captionAdRisk: captionAdRisk,
);

class _FailNextWrite extends Fake implements Box<dynamic> {
  _FailNextWrite(this.box);
  final Box<dynamic> box;
  bool fail = true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      box.get(key, defaultValue: defaultValue);
  @override
  Future<void> put(dynamic key, dynamic value) async {
    if (fail) {
      fail = false;
      throw StateError('fixture');
    }
    await box.put(key, value);
  }
}

void main() {
  group('account preferences', () {
    late Box<dynamic> box;
    late AnimeRoutePreferences store;
    setUp(() async {
      box = await Hive.openBox<dynamic>(
        'anime_route_choices',
        bytes: Uint8List(0),
      );
      store = AnimeRoutePreferences(box)
        ..loadForAccount(accountId: 'a', contextVersion: 1);
    });
    tearDown(() async {
      await store.settleWrites();
      store.dispose();
      await box.close();
    });
    AnimeRouteChoice choice({
      int season = 1,
      bool remember = true,
      AnimeSubject subject = show,
    }) => store.choiceFor(
      subject,
      episode(id: 3, season: season),
      rememberLine: remember,
    );

    test(
      'stale listeners and queued writes cannot cross account changes',
      () async {
        final pending = store.pin(
          subject: show,
          episode: episode(),
          line: line(),
          expectedContextVersion: 1,
        );
        store.loadForAccount(accountId: 'b', contextVersion: 2);
        await pending;
        await store.setGlobal(
          const AnimeRouteDefaults(quality: AnimeRouteQuality.p1080),
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: show,
          episode: episode(),
          line: line(),
          expectedContextVersion: 1,
        );
        expect(choice().hasPreference, isFalse);
        expect(choice().hasMemory, isFalse);
        await store.pin(
          subject: show,
          episode: episode(),
          line: line(),
          expectedContextVersion: 2,
        );
        expect(choice().hasPin, isTrue);
        store.loadForAccount(accountId: 'a', contextVersion: 3);
        expect(choice().hasPin, isFalse);
        store.loadForAccount(accountId: null, contextVersion: 4);
        expect(choice().hasPin, isFalse);
        store.loadForAccount(accountId: 'b', contextVersion: 5);
        expect(choice().hasPin, isTrue);
      },
    );

    test(
      'a failed write recovers the last saved state without discarding a newer choice',
      () async {
        const hd = AnimeRouteDefaults(quality: AnimeRouteQuality.p1080);
        const ultra = AnimeRouteDefaults(quality: AnimeRouteQuality.p2160);
        final failing = _FailNextWrite(box);
        final prefs = AnimeRoutePreferences(failing)
          ..loadForAccount(accountId: 'a', contextVersion: 1);
        addTearDown(prefs.dispose);
        final first = prefs.setGlobal(hd, expectedContextVersion: 1);
        expect(prefs.global.quality, AnimeRouteQuality.p1080);
        await expectLater(first, throwsStateError);
        expect(prefs.global.quality, AnimeRouteQuality.auto);
        failing.fail = true;
        final second = prefs.setGlobal(hd, expectedContextVersion: 1);
        final third = prefs.setGlobal(ultra, expectedContextVersion: 1);
        await expectLater(second, throwsStateError);
        await third;
        expect(prefs.global.quality, AnimeRouteQuality.p2160);
        store.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(store.global.quality, AnimeRouteQuality.p2160);
      },
    );

    test('reset, unpin and clear history touch different records', () async {
      const global = AnimeRouteDefaults(quality: AnimeRouteQuality.p2160);
      await store.setGlobal(global, expectedContextVersion: 1);
      for (final season in [1, 2]) {
        await store.pin(
          subject: show,
          episode: episode(season: season),
          line: line(),
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: show,
          episode: episode(season: season),
          line: line(source: '源B'),
          expectedContextVersion: 1,
        );
      }
      await store.clearPin(
        subject: show,
        episode: episode(),
        expectedContextVersion: 1,
      );
      expect(choice().hasPin, isFalse);
      expect(choice().hasMemory, isTrue);
      await store.resetForSubject(
        subject: show,
        episode: episode(),
        expectedContextVersion: 1,
      );
      expect(choice().hasMemory, isFalse);
      expect(choice(season: 2).hasPin, isTrue);
      expect(choice(season: 2).hasMemory, isTrue);
      await store.clearForCurrentAccount(expectedContextVersion: 1);
      store.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(choice(season: 2).hasMemory, isFalse);
      expect(choice(season: 2).hasPin, isTrue);
      expect(store.global.quality, AnimeRouteQuality.p2160);
      await store.setGlobal(
        const AnimeRouteDefaults(),
        expectedContextVersion: 2,
      );
      expect(choice().hasPreference, isFalse);
      expect(choice(season: 2).hasPin, isTrue);
    });

    test('unknown season cannot reuse a season-zero pin', () async {
      await store.pin(
        subject: show,
        episode: episode(season: 0),
        line: line(),
        expectedContextVersion: 1,
      );
      expect(choice(season: 0).hasPin, isTrue);
      expect(
        store.choiceFor(show, episode(season: null), rememberLine: true).hasPin,
        isFalse,
      );
    });

    test(
      'protect membership, provider policy and successful playback evidence',
      () async {
        for (final invalid in [
          line(source: 'local:tmp'),
          line(source: 'offline'),
          line(source: 'network'),
          line(source: 'direct'),
          line(url: 'file:///local.mp4'),
          line(url: 'data:video/mp4,test'),
          line(url: null),
          line(live: true),
          line(diagnostic: PlaybackDiscoveryStatus.clientResolverRequired),
          line(diagnostic: PlaybackDiscoveryStatus.sourceDisabled),
          line(diagnostic: PlaybackDiscoveryStatus.quarantined),
          line(diagnostic: PlaybackDiscoveryStatus.matchedNoEpisode),
          line(diagnostic: PlaybackDiscoveryStatus.circuitSuppressed),
          line(episodeFound: false),
          line(matched: false),
          line(url: 'https://user:private@example.test/media.mp4'),
          line(episodeMirror: false),
          line(expires: DateTime.utc(2001)),
        ]) {
          expect(AnimeRoutePreferences.canPin(invalid), isFalse);
        }
        await store.pin(
          subject: show,
          episode: episode(),
          line: line(episodeId: 9),
          expectedContextVersion: 1,
        );
        await store.pin(
          subject: show,
          episode: episode(subjectId: 900),
          line: line(),
          expectedContextVersion: 1,
        );
        expect(choice().hasPin, isFalse);
        final pending = line(verified: false);
        await store.pin(
          subject: show,
          episode: episode(),
          line: pending,
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: show,
          episode: episode(),
          line: pending,
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: show,
          episode: episode(),
          line: line(captionAdRisk: true),
          expectedContextVersion: 1,
        );
        expect(choice().hasPin, isTrue);
        expect(choice().hasMemory, isFalse);
        expect(pending.available, isFalse);
        expect(pending.requiresClientProbe, isTrue);
        await store.setGlobal(
          const AnimeRouteDefaults(quality: AnimeRouteQuality.p1080),
          expectedContextVersion: 1,
        );
        for (final subject in [
          show.copyWith(source: 'tmdb:movie:11', animation: false),
          show.copyWith(source: 'tmdb:tv:11', animation: false),
          show.copyWith(source: 'offline', animation: true),
          show.copyWith(source: 'direct', animation: true),
        ]) {
          expect(choice(subject: subject).hasPreference, isFalse);
        }
      },
    );

    test(
      'movie families use public labels but remember the complete provider ID',
      () async {
        final film = AnimeSubject.fromJson({
          ...show.toJson(),
          'platform': '剧场版',
        });
        final item = episode(id: 1, season: null);
        const names = {
          'mk': '源E',
          'mi': '源F',
          'mh': '源G',
          'ys': '源AA',
          'yw': '源AB',
          'mk-24-2': '源E-24-2',
          'mi-6-2': '源F-6-2',
          'mh-6': '源G-6',
          'ys-11': '源AA-11',
          'yw-2-3': '源AB-2-3',
        };
        final repository = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example.com',
          client: MockClient((request) async {
            expect(request.url.queryParameters['content_type'], 'movie');
            expect(
              request.url.queryParameters.containsKey('season_number'),
              isFalse,
            );
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  for (final raw in names.keys)
                    {
                      'catalog_source': '聚合线路',
                      'origin_kind': 'anime_mirror',
                      'provider_id': raw,
                      if (raw.contains('-')) 'tag': raw,
                      'url': 'https://media.example.com/$raw.mp4',
                      'format': 'mp4',
                      'quality': '1080P',
                      'available': true,
                      'status': 'server_verified',
                      'duration_seconds': 6700,
                      'size_bytes': 540000000,
                    },
                ]),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }),
        );
        addTearDown(repository.dispose);
        final rows = await repository.linesForEpisodeMode(
          film,
          item,
          expandAll: true,
        );
        expect(rows.map((row) => row.providerId), unorderedEquals(names.keys));
        await store.setGlobal(
          const AnimeRouteDefaults(sourceOrder: ['源F']),
          expectedContextVersion: 1,
        );
        final global = store.choiceFor(film, item, rememberLine: true);
        final history = AnimePlaybackHistory(box)
          ..loadForAccount(accountId: 'a', contextVersion: 1);
        addTearDown(history.dispose);
        AnimeRouteOrder? order(AnimeSubject subject) =>
            AnimeRouteOrder.forEpisode(
              subject: subject,
              episode: item,
              preferences: store,
              history: history,
              rememberLine: true,
            );
        final movieOrder = order(film);
        expect(movieOrder?.catalogMovie, isTrue);
        expect(
          movieOrder?.preferReady(rows)?.providerId,
          anyOf('mi', 'mi-6-2'),
        );
        expect(order(film.copyWith(animation: false)), isNull);
        expect(order(show)?.preferReady(rows), isNull);
        expect(
          rows.where(global.matchesPreferred).map((row) => row.providerId),
          unorderedEquals(['mi', 'mi-6-2']),
        );
        await store.setGlobal(
          const AnimeRouteDefaults(),
          expectedContextVersion: 1,
        );
        for (final row in rows) {
          final label = names[row.providerId]!;
          expect(row.providerName, label);
          expect(row.animeFeatureMirror, isTrue);
          expect(row.animeEpisodeMirror, isFalse);
          await store.remember(
            subject: film,
            episode: item,
            line: row,
            expectedContextVersion: 1,
          );
          store.loadForAccount(accountId: 'a', contextVersion: 1);
          final saved = store.choiceFor(film, item, rememberLine: true);
          expect(saved.preferredProviderId, row.providerId);
          expect(rows.where(saved.matchesPreferred).single, row);
        }
      },
    );

    test(
      'animated features share defaults but not a TV season pin or memory',
      () async {
        final feature = AnimeSubject.fromJson({
          ...show.toJson(),
          'platform': '剧场版',
        });
        expect(feature.identityKey, show.identityKey);
        await store.setGlobal(
          const AnimeRouteDefaults(quality: AnimeRouteQuality.p2160),
          expectedContextVersion: 1,
        );
        expect(choice(subject: feature).hasPreference, isTrue);
        await store.pin(
          subject: show,
          episode: episode(),
          line: line(),
          expectedContextVersion: 1,
        );
        await store.pin(
          subject: feature,
          episode: episode(),
          line: line(),
          expectedContextVersion: 1,
        );
        expect(choice(subject: feature).hasPin, isFalse);
        final target = line(feature: true, source: '源B-2', quality: '4K');
        await store.pin(
          subject: feature,
          episode: episode(),
          line: target,
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: feature,
          episode: episode(),
          line: target,
          expectedContextVersion: 1,
        );
        store.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(choice(subject: feature, season: 9).matchesPin(target), isTrue);
        expect(choice(subject: feature).hasMemory, isTrue);
        expect(choice().hasMemory, isFalse);
        expect(choice().matchesPin(line()), isTrue);
        await store.resetForSubject(
          subject: feature,
          episode: episode(),
          expectedContextVersion: 2,
        );
        expect(choice(subject: feature).hasPin, isFalse);
        expect(choice(subject: feature).hasMemory, isFalse);
        expect(choice().hasPin, isTrue);
      },
    );

    test(
      'stored order and tags are filtered before reaching the panel',
      () async {
        final key = AccountController.settingsKeyFor(
          'a',
          animeRoutePreferencesSettingsKey,
        );
        await box.put(key, {
          'version': 1,
          'global': {
            'order': ['源A', 'https://abc', '源A', '源B-2', '源AB', 9],
            'quality': 'bad',
            'subtitle': 42,
          },
          'pins': 'bad',
          'memory': {
            'unused': {'tag': 'ad'},
          },
        });
        store.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(store.global.sourceOrder, ['源A', '源AB']);
        expect(store.global.quality, AnimeRouteQuality.auto);
        expect(store.global.subtitle, AnimeRouteSubtitle.any);
        expect(choice().hasPin, isFalse);
        expect(choice().hasMemory, isFalse);
        expect(
          () => store.global.sourceOrder.add('源C'),
          throwsUnsupportedError,
        );
      },
    );

    test(
      'the 200 most recent automatic records do not displace a manual pin',
      () async {
        await store.pin(
          subject: show,
          episode: episode(),
          line: line(),
          expectedContextVersion: 1,
        );
        for (var i = 0; i < 201; i++) {
          await store.remember(
            subject: show.copyWith(stableKey: 'test-$i'),
            episode: episode(),
            line: line(),
            expectedContextVersion: 1,
          );
        }
        store.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(
          choice(subject: show.copyWith(stableKey: 'test-0')).hasMemory,
          isFalse,
        );
        expect(
          choice(subject: show.copyWith(stableKey: 'test-1')).hasMemory,
          isTrue,
        );
        expect(
          choice(subject: show.copyWith(stableKey: 'test-200')).hasMemory,
          isTrue,
        );
        expect(choice().hasPin, isTrue);
      },
    );

    test(
      'reload keeps custom order, explicit pin and automatic memory separate',
      () async {
        final order = ['源AB', '源B', '源E', '源AB', 'bogus'];
        await store.setGlobal(
          AnimeRouteDefaults(
            sourceOrder: order,
            subtitle: AnimeRouteSubtitle.simplified,
            quality: AnimeRouteQuality.p2160,
          ),
          expectedContextVersion: 1,
        );
        order.clear();
        await store.pin(
          subject: show,
          episode: episode(),
          line: line(quality: '4K', title: 'private-title 简中 日语'),
          expectedContextVersion: 1,
        );
        await store.remember(
          subject: show,
          episode: episode(),
          line: line(source: '源B-1'),
          expectedContextVersion: 1,
        );
        store.loadForAccount(accountId: 'a', contextVersion: 2);
        expect(store.global.sourceOrder, ['源AB', '源B', '源E']);
        expect(store.global.quality, AnimeRouteQuality.p2160);
        expect(store.global.subtitle, AnimeRouteSubtitle.simplified);
        expect(choice().hasPin, isTrue);
        expect(choice().hasMemory, isTrue);
        expect(
          choice().matchesPreferred(line(episodeId: 3, quality: '4K')),
          isTrue,
        );
        expect(choice(remember: false).hasPin, isTrue);
        expect(choice(remember: false).hasMemory, isFalse);
        expect(choice(season: 2).hasPin, isFalse);
        expect(choice(season: 2).hasMemory, isFalse);
        final raw = jsonEncode(
          box.get(
            AccountController.settingsKeyFor(
              'a',
              animeRoutePreferencesSettingsKey,
            ),
          ),
        );
        for (final value in [
          'private-',
          'https://',
          'X-Test',
          'media.example',
          'ep-2-',
          'bangumi:101',
        ]) {
          expect(raw, isNot(contains(value)));
        }
      },
    );
  });
  test(
    'default policy is neutral and explicit source order only applies to catalogue families',
    () {
      final a = line();
      final b = line(source: '源B-3');
      final e = line(source: 'mk-24-2', name: '源E-24-2');
      final spoof = line(source: 'mk-24-2', name: '源E-24-2', mirror: false);
      final choice = AnimeRouteChoice();
      expect(choice.hasPreference, isFalse);
      expect(choice.matchesPreferred(a), isTrue);
      expect(choice.explicitRank(a), isEmpty);
      expect(choice.compare(a, b), 0);
      expect(choice.compare(e, a), 0);
      final ordered = AnimeRouteChoice(
        global: const AnimeRouteDefaults(sourceOrder: ['源E', '源B', '源A']),
        remembered: a,
      );
      expect(ordered.hasPreference, isTrue);
      expect(ordered.hasMemory, isTrue);
      expect(ordered.compare(e, b), isNegative);
      expect(ordered.compare(b, a), isNegative);
      expect(ordered.compare(a, spoof), isNegative);
      expect(ordered.matchesPreferred(a), isFalse);
      expect(ordered.matchesPreferred(e), isTrue);
      expect(ordered.fallbackReason(a), contains('源E'));
    },
  );

  test(
    'global subtitle and quality precede memory, but cannot replace explicit season choice',
    () {
      final legacy = line(quality: '4K', height: 1080);
      final trad = line(quality: '4K', title: '第2集 繁中 日语');
      final simp = line(quality: '4K');
      const defaults = AnimeRouteDefaults(
        quality: AnimeRouteQuality.p2160,
        subtitle: AnimeRouteSubtitle.traditional,
      );
      final global = AnimeRouteChoice(global: defaults, remembered: legacy);
      expect(global.compare(trad, simp), isNegative);
      expect(global.compare(trad, legacy), isNegative);
      expect(global.matchesPreferred(trad), isTrue);
      expect(global.matchesPreferred(legacy), isFalse);
      expect(global.fallbackReason(legacy), contains('繁中'));
      final pinned = AnimeRouteChoice(
        global: defaults,
        pinned: legacy,
        remembered: trad,
      );
      expect(pinned.compare(legacy, trad), isNegative);
      expect(pinned.matchesPreferred(legacy), isTrue);
      expect(pinned.fallbackReason(legacy), isNull);
    },
  );
  test('an explicit 4K subtitled version returns after a 1080P fallback', () {
    final selected = line(episodeId: 1, quality: '4K', title: '第1集 简中 日语');
    final choice = AnimeRouteChoice(pinned: selected, remembered: line());
    final sameName = line();
    final otherSubs = line(quality: '4K', title: '第2集 繁中 日语');
    final otherAudio = line(quality: '2160P', title: '第2集 简中 国语');
    final next = line(quality: '2160P', url: 'https://new.example/next.m3u8');
    expect(choice.matchesPin(sameName), isFalse);
    expect(choice.fallbackReason(sameName), contains('4K'));
    for (final other in [sameName, otherSubs, otherAudio]) {
      expect(choice.compare(next, other), isNegative);
    }
    expect(choice.matchesPin(next), isTrue);
    expect(choice.fallbackReason(next), isNull);
  });

  test('only matching registered families expose a raw provider hint', () {
    for (final (id, label) in [
      ('abc', '源F'),
      ('mi', '源AA'),
      ('mk-6-2', '源F-6-2'),
    ]) {
      final choice = AnimeRouteChoice(
        pinned: line(source: id, name: label, feature: true),
      );
      expect(choice.preferredProviderId, isNull);
    }
  });

  test('raw tag, inventory source and resolution evidence are independent', () {
    final selected = line(
      source: 'mk-24-2',
      name: '源E-24-2',
      quality: '4K',
      inventory: 'channel-a',
    );
    final choice = AnimeRouteChoice(pinned: selected);
    expect(choice.pinLabel, contains('源E-24-2'));
    expect(choice.preferredProviderId, 'mk-24-2');
    expect(
      choice.matchesPin(
        line(
          source: 'mk-24-2',
          name: '源E-24-2',
          quality: '4K',
          inventory: 'channel-b',
        ),
      ),
      isFalse,
    );
    expect(
      choice.matchesPin(
        line(
          source: 'mk-24-2',
          name: '源E-24-2',
          quality: '4K',
          inventory: 'channel-a',
          tag: 'mk-99',
        ),
      ),
      isFalse,
    );
    expect(
      choice.matchesPin(
        line(
          source: 'mk-24-2',
          name: '源E-24-2',
          quality: '4K',
          inventory: 'channel-a',
          height: 1080,
        ),
      ),
      isFalse,
    );
    final noEvidence = line(quality: '', title: '第2集');
    expect(AnimeRoutePreferences.canPin(noEvidence), isFalse);
    expect(
      AnimeRouteChoice(pinned: noEvidence).matchesPin(noEvidence),
      isFalse,
    );
  });

  test(
    'distinct stable providers cannot become the same release by copying a public label',
    () {
      final pinned = line(source: 'different-provider', name: '源B', tag: '源B');
      expect(
        AnimeRouteChoice(pinned: pinned).matchesPin(line(source: '源B')),
        isFalse,
      );
      expect(
        AnimeRouteChoice(
          pinned: pinned,
        ).matchesPin(line(source: '源B', mirror: false)),
        isFalse,
      );
    },
  );

  test(
    'explicit tags in titles can supplement unknown but not measured resolution',
    () {
      final choice = AnimeRouteChoice(
        global: const AnimeRouteDefaults(quality: AnimeRouteQuality.p1080),
      );
      expect(
        choice.matchesPreferred(line(quality: '', title: '第 1080 集')),
        isFalse,
      );
      expect(
        choice.matchesPreferred(line(quality: '', title: '第 2 集 1080P')),
        isTrue,
      );
      expect(
        choice.matchesPreferred(line(quality: '720P', title: '第 2 集 1080P')),
        isFalse,
      );
      expect(
        choice.matchesPreferred(
          line(quality: '', title: '第 2 集 1080P', height: 720),
        ),
        isFalse,
      );
      final ultra = AnimeRouteChoice(
        global: const AnimeRouteDefaults(quality: AnimeRouteQuality.p2160),
      );
      expect(
        ultra.matchesPreferred(line(quality: '', title: '[4K] 第2集')),
        isTrue,
      );
    },
  );
}
