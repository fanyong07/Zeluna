import 'dart:async';
import 'dart:convert';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('changing a split broadcast invalidates even the peer lookup key', () {
    List<Object?> scope(int part) => playbackLookupContext(
      AnimeSubject.fromJson({..._subject.toJson(), 'title': '测试番剧 第$part部分'}),
      _episode,
    );
    expect(scope(1), isNot(equals(scope(2))));
  });

  setUp(RulePlaybackSourceRepository.clearRuntimeCaches);

  testWidgets('another batch covers only remaining rule sources', (
    tester,
  ) async {
    final providers = _PendingSources();
    final controller = _controller(_source(providers, count: 37));
    Future<List<PlaybackLineLookupUpdate>> lookup({
      PlaybackRuleCoverage? coverage,
      AnimeEpisode episode = _episode,
    }) async {
      List<PlaybackLineLookupUpdate>? updates;
      controller
          .lineUpdatesForEpisode(_subject, episode, continueFrom: coverage)
          .toList()
          .then((result) => updates = result);
      for (var i = 0; i < 100 && updates == null; i++) {
        await tester.pump(Duration.zero);
        expect(providers.active, lessThanOrEqualTo(6));
        for (var n = 0; n < providers.calls.length; n++) {
          if (!providers.calls[n].result.isCompleted) providers.succeed(n);
        }
        if (providers.active == 0) {
          await tester.runAsync(() => Future<void>.value());
        }
      }
      return updates!;
    }

    Set<String> ids(List<PlaybackLineLookupUpdate> updates) =>
        updates.map((u) => u.resolvedProviderId).whereType<String>().toSet();
    final first = await lookup();
    expect(ids(first), hasLength(24));
    expect(
      first.where((u) => !u.isComplete).every((u) => u.ruleCoverage == null),
      isTrue,
    );
    final progress = first.last.ruleCoverage!;
    expect(progress.checked, 24);
    expect(progress.remaining, 13);
    final otherSeason = AnimeEpisode.fromJson({
      ..._episode.toJson(),
      'seasonNumber': 8,
    });
    expect(await lookup(coverage: progress, episode: otherSeason), isEmpty);
    final tail = await lookup(coverage: progress);
    expect(tail.last.ruleCoverage!.checked, 37);
    expect(tail.last.ruleCoverage!.remaining, 0);
    expect(await lookup(coverage: tail.last.ruleCoverage), isEmpty);
    controller.applyRuleState(_enabled([_fixture(1)]), contextVersion: 1);
    expect(await lookup(coverage: progress), isEmpty);
    controller.loadForAccount(
      accountId: 'another-account',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      ruleState: _enabled([_rule]),
      history: const [],
    );
    expect(await lookup(coverage: progress), isEmpty);
    expect(ids(first).intersection(ids(tail)), isEmpty);
    expect(ids(tail), hasLength(13));
    expect(
      ids(first).union(ids(tail)),
      List.generate(37, _fixture).map((r) => r.id).toSet(),
    );
  });

  test('a single outage counts once even if verification retries', () async {
    var recover = false;
    var calls = 0;
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.host == 'media.example.org') return _mp4();
        calls++;
        if (!recover) return http.Response('down', 503);
        return http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': 10,
                'vod_name': _subject.title,
                'vod_play_from': 'original',
                'vod_play_url': r'第1集$https://media.example.org/1.mp4',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    final source = _source(resolver);
    final updates = await source
        .lineUpdatesForEpisode(_subject, _episode)
        .toList();
    expect(calls, greaterThan(0));
    expect(
      updates.where((u) => u.phase == PlaybackLineLookupPhase.verification),
      hasLength(1),
    );
    expect(updates.last.lines.any((l) => l.available), isFalse);
    recover = true;
    resolver.clearCaches();
    final first = AnimeEpisode.fromJson({
      ..._episode.toJson(),
      'id': 101,
      'number': 1,
      'title': '第一集',
    });
    final ready = await _source(
      resolver,
      count: 2,
    ).verifiedLinesForProvider(_subject, first, providerId: _rule.id);
    expect(ready, hasLength(1));
  });

  for (final outcome in ['missing episode', 'empty search', 'outage']) {
    test('catalogue misses do not disable the supplier: $outcome', () async {
      var recover = false;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.host == 'media.example.org') return _mp4();
          if (!recover && outcome == 'outage') {
            return http.Response('down', 503);
          }
          return http.Response(
            jsonEncode({
              'list': [
                if (recover || outcome != 'empty search')
                  {
                    'vod_id': 10,
                    'vod_name': _subject.title,
                    'vod_play_from': 'original',
                    'vod_play_url': r'第1集$https://media.example.org/1.mp4',
                  },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final source = _source(resolver);
      final misses = [
        for (final full in [false, true])
          (await source.linesForEpisodeMode(
            _subject,
            _episode,
            expandAll: full,
          )).single,
      ];
      expect(misses.any((line) => line.available), isFalse);
      recover = true;
      resolver.clearCaches();
      final first = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'id': 101,
        'number': 1,
        'title': '第一集',
      });
      final ready = await _source(
        resolver,
        count: 2,
      ).verifiedLinesForProvider(_subject, first, providerId: _rule.id);
      if (outcome == 'outage') {
        expect(ready, isEmpty);
      } else {
        expect(ready, hasLength(1));
        expect(ready.single.episodeId, first.id);
        expect(
          misses.map((l) => l.diagnosticStatus),
          everyElement(
            outcome == 'empty search'
                ? PlaybackDiscoveryStatus.searchMiss
                : PlaybackDiscoveryStatus.matchedNoEpisode,
          ),
        );
      }
    });
  }

  testWidgets(
    'retiring a cache write keeps only live readers of the original result',
    (tester) async {
      final providers = _PendingSources();
      final source = _source(providers);
      final token = RulePlaybackCancellationToken();
      Future<List<PlaybackLine>> request({
        bool refresh = false,
        RulePlaybackCancellationToken? reader,
      }) => source.verifiedLinesForProvider(
        _subject,
        _episode,
        providerId: _rule.id,
        forceRefresh: refresh,
        cancellationToken: reader,
      );
      final cancelled = request(reader: token);
      final live = request();
      await tester.pump();
      expect(providers.calls, hasLength(1));
      final refreshed = request(refresh: true);
      await tester.pump();
      expect(providers.calls, hasLength(2));
      token.cancel();
      await tester.pump();
      expect(await cancelled, isEmpty);
      expect(providers.calls.first.token.isCancelled, isFalse);
      providers.succeed(1);
      await tester.pump();
      expect((await refreshed).single.id, 'line-1');
      providers.succeed(0);
      await tester.pump();
      expect((await live).map((l) => l.id), ['line-0']);
      final cached = request();
      await tester.pump();
      expect((await cached).single.id, 'line-1');
      expect(providers.calls, hasLength(2));
    },
  );

  testWidgets('refresh preserves an unrelated pending rule lookup', (
    tester,
  ) async {
    final providers = _PendingSources();
    final source = _source(providers);
    final other = AnimeEpisode.fromJson({
      ..._episode.toJson(),
      'seasonNumber': 2,
      'seasonEpisodeNumber': 1,
    });
    final pending = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    final refresh = source.linesForEpisodeMode(
      _subject,
      other,
      forceRefresh: true,
    );
    await tester.pump();
    final joined = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    final calls = providers.calls.length;
    for (var i = 0; i < calls; i++) {
      providers.succeed(i);
    }
    await tester.pump();
    final result = await Future.wait([pending, refresh, joined]);
    expect(calls, 2);
    expect(result.map((lines) => lines.single.id), [
      'line-0',
      'line-1',
      'line-0',
    ]);
    expect(
      (await source.linesForEpisode(_subject, _episode)).single.id,
      'line-0',
    );
  });
  tearDown(RulePlaybackSourceRepository.clearRuntimeCaches);

  testWidgets('full inventory keeps a real rule verified at second 13', (
    tester,
  ) async {
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.host == 'api.example.org') {
          await Future<void>.delayed(const Duration(seconds: 7));
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_id': 10,
                  'vod_name': _subject.title,
                  'vod_play_from': 'original',
                  'vod_play_url': r'第2集$https://media.example.org/2.mp4',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (request.url.host != 'media.example.org') {
          return http.Response('', 404);
        }
        await Future<void>.delayed(const Duration(seconds: 6));
        return _mp4();
      }),
    );
    final controller = _controller(_source(resolver));
    List<PlaybackLine>? inventory;
    controller
        .linesForEpisodeMode(_subject, _episode, expandAll: true)
        .then((lines) => inventory = lines);
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    expect(
      inventory,
      isNull,
      reason: 'The media check still has one second to run.',
    );
    await tester.pump(const Duration(seconds: 1));
    // Stream.cancel can complete in the root zone. Drain it without
    // advancing the simulated deadline.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(inventory, hasLength(1));
    expect(inventory!.single.clientVerified, isTrue);
    expect(inventory!.single.url, endsWith('/2.mp4'));
  });

  testWidgets('six slots, 14s per source and one 24s inventory deadline', (
    tester,
  ) async {
    final sources = _PendingSources();
    final controller = _controller(_source(sources, count: 8));
    List<PlaybackLine>? inventory;
    controller
        .linesForEpisodeMode(_subject, _episode, expandAll: true)
        .then((lines) => inventory = lines);
    await tester.pump();
    expect(sources.active, 6);

    await tester.pump(const Duration(seconds: 13));
    sources.succeed(0);
    await tester.pump();
    expect(sources.calls, hasLength(7));
    await tester.pump(const Duration(seconds: 1));
    expect(sources.calls, hasLength(8));
    expect(
      sources.active,
      2,
      reason: 'The five expired requests must release their slots.',
    );
    await tester.pump(const Duration(milliseconds: 9999));
    sources.succeed(6);
    await tester.pump();
    expect(inventory, isNull);
    await tester.pump(const Duration(milliseconds: 1));
    expect(inventory?.map((line) => line.id), ['line-0', 'line-6']);
    expect(sources.active, 0);
  });

  testWidgets('a second quick wave inherits only the remaining 500ms', (
    tester,
  ) async {
    final sources = _PendingSources();
    final source = _source(sources, count: 8);
    List<PlaybackLine>? result;
    source.linesForEpisode(_subject, _episode).then((lines) => result = lines);
    await tester.pump();
    expect(sources.active, 4);
    await tester.pump(const Duration(milliseconds: 6500));
    expect(sources.calls, hasLength(8));
    expect(sources.active, 4);
    await tester.pump(const Duration(milliseconds: 500));
    expect(result, isEmpty);
    expect(sources.active, 0);
  });

  for (final mode in [
    'same attempt',
    'new caller',
    'new season',
    'explicit refresh',
    'preferred provider',
    'custom rules',
    'anime',
    'series tail with an ad hint',
    'lower quality tail',
    'only one timeout',
  ]) {
    testWidgets('cold series scan preserves the bounded inventory ($mode)', (
      tester,
    ) async {
      final anime = mode == 'anime';
      final subject = anime
          ? _subject
          : _subject.copyWith(source: 'tmdb:tv:7', stableKey: 'v1|tmdb:tv:7');
      final providers = _PendingSources();
      final rules = List.generate(
        37,
        (index) => _fixture(index).copyWith(
          contentType: anime ? RuleContentType.anime : RuleContentType.series,
          groupId: 'same-subscription',
          qualityScore: mode == 'lower quality tail' && index >= 12 ? 40 : 80,
          managedInternal: mode != 'custom rules',
          rawConfig: index >= 12 && mode == 'series tail with an ad hint'
              ? const {
                  'curation': {'adFallback': true},
                }
              : const {},
        ),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _enabled(rules),
        resolver: providers,
      );
      final controller = _controller(source);
      final caller = RulePlaybackCancellationToken();
      List<PlaybackLine>? quick;
      controller
          .linesForEpisodeMode(
            subject,
            _episode,
            cancellationToken: caller,
            forceRefresh: mode == 'explicit refresh',
            preferredProviderId: mode == 'preferred provider'
                ? rules[0].id
                : null,
          )
          .then((rows) => quick = rows);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      if (mode != 'preferred provider') {
        expect(providers.active, 4);
        expect(
          providers.calls.map((call) => call.id),
          rules.take(4).map((rule) => rule.id),
        );
        providers.calls[1].result.complete([]);
        await tester.pump(const Duration(seconds: 2));
        providers.calls[4].result.complete([]);
        if (mode == 'only one timeout') {
          providers.calls[2].result.complete([]);
          providers.calls[3].result.complete([]);
        }
      }
      await tester.pump(const Duration(seconds: 7));
      expect(quick, isEmpty);
      expect(providers.active, 0);
      expect(caller.isCancelled, isFalse);

      final token = mode == 'new caller'
          ? RulePlaybackCancellationToken()
          : caller;
      final episode = mode == 'new season'
          ? AnimeEpisode.fromJson({..._episode.toJson(), 'seasonNumber': 2})
          : _episode;
      final first = providers.calls.length;
      List<PlaybackLineLookupUpdate>? snapshots;
      controller
          .lineUpdatesForEpisode(subject, episode, cancellationToken: token)
          .toList()
          .then((rows) => snapshots = rows);
      await tester.pump(Duration.zero);
      final started = providers.calls.skip(first).map((c) => c.id).toList();
      expect(started, hasLength(6));
      expect(started, contains(rules[0].id));
      if (mode != 'only one timeout') expect(started, contains(rules[2].id));
      // Equally healthy series feeds get the same retry opportunity even
      // with an embedded-ad hint. The full 24-source scan must still finish.
      final lend =
          mode == 'same attempt' || mode == 'series tail with an ad hint';
      expect(
        started.where((id) => rules.skip(12).any((r) => r.id == id)),
        lend ? [rules[18].id] : isEmpty,
        reason: 'Only a matching, stalled public scan lends one retry slot.',
      );
      if (!lend) {
        token.cancel();
        await tester.pump(Duration.zero);
        await tester.pump(Duration.zero);
        expect(providers.active, 0);
        for (var i = 0; i < 4 && snapshots == null; i++) {
          await tester.runAsync(() => Future<void>.value());
          await tester.pump(Duration.zero);
        }
        expect(snapshots, isNotNull);
        expect(providers.calls, hasLength(first + 6));
        return;
      }
      // All other sources miss. Even the displaced late responder must
      // survive as a fully verified candidate in the final inventory.
      for (var wave = 0; wave < 12 && providers.active > 0; wave++) {
        expect(providers.active, lessThanOrEqualTo(6));
        for (var i = first; i < providers.calls.length; i++) {
          final call = providers.calls[i];
          if (call.result.isCompleted) continue;
          if (call.id == rules[3].id) {
            providers.succeed(i);
          } else {
            call.result.complete([]);
          }
        }
        await tester.pump(Duration.zero);
        await tester.pump(Duration.zero);
      }
      await tester.pump(Duration.zero);
      for (var i = 0; i < 4 && snapshots == null; i++) {
        await tester.runAsync(() => Future<void>.value());
        await tester.pump(Duration.zero);
      }
      expect(snapshots, isNotNull);
      final updates = snapshots!;
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.lines.single.providerId, rules[3].id);
      expect(updates.last.lines.single.clientVerified, isTrue);
      expect(
        updates.map((u) => u.resolvedProviderId).whereType<String>().toSet(),
        rules.take(24).map((r) => r.id).toSet(),
      );
      expect(providers.active, 0);
      expect(caller.isCancelled, isFalse);
    });
  }

  for (final mode in [
    'ready',
    'different origin',
    'other account',
    'disabled',
    'changed policy',
    'changed content',
    'signed URL',
    'private header',
    'expires soon',
    'already stale',
    'ad risk',
    'lower quality',
    'lower priority',
    'other group',
    'custom rule',
    'preferred',
    'refresh',
    'refreshed hit',
  ]) {
    test('client-verified series hit cannot bypass policy ($mode)', () async {
      final subject = _subject.copyWith(
        source: 'tmdb:tv:7',
        stableKey: 'v1|tmdb:tv:7',
      );
      final other = subject.copyWith(
        source: 'tmdb:tv:8',
        stableKey: 'v1|tmdb:tv:8',
      );
      final providers = _PendingSources();
      final rules = List.generate(
        5,
        (i) => _fixture(i).copyWith(
          contentType: RuleContentType.series,
          managedInternal: mode != 'custom rule',
          groupId: mode == 'other group' && i == 4 ? 'peer' : 'subscription',
          priority: mode == 'lower priority' && i == 4 ? 101 : 100,
          qualityScore: mode == 'lower quality' && i == 4 ? 50 : 80,
        ),
      );
      RulePlaybackSourceRepository build({bool replay = false}) {
        final list = [...rules];
        if (replay && mode == 'changed policy') {
          list[4] = list[4].copyWith(version: '2.0');
        }
        if (replay && mode == 'disabled') list.removeLast();
        return RulePlaybackSourceRepository(
          repository: RulePluginRepository(extraRules: list),
          ruleState: _enabled(list),
          cacheNamespace: replay && mode == 'different origin'
              ? 'other'
              : 'initial',
          resolver: providers,
        );
      }

      final controller = _controller(build(replay: true));
      final seed = build();
      for (var i = 0; i < rules.length; i++) {
        final last = i == 4;
        final lookup = seed.verifiedLinesForProvider(
          last ? subject : other,
          _episode,
          providerId: rules[i].id,
        );
        if (!last) {
          providers.succeed(i);
        } else {
          // Four faster peers have only proved themselves on another title.
          await Future<void>.delayed(const Duration(milliseconds: 30));
          providers.calls[i].result.complete([
            PlaybackLine(
              id: 'ready',
              episodeId: _episode.id,
              providerId: rules[i].id,
              providerName: rules[i].name,
              title: _episode.title,
              quality: '1080P',
              format: 'HLS',
              available: true,
              clientVerified: true,
              captionAdRisk: mode == 'ad risk',
              cacheState: mode == 'already stale' ? 'stale' : '',
              headers: mode == 'private header'
                  ? const {'Cookie': 'fixture'}
                  : const {},
              expiresAt: mode == 'expires soon'
                  ? DateTime.now().add(const Duration(seconds: 10))
                  : null,
              url: mode == 'signed URL'
                  ? 'https://media.example.org/4.m3u8?t=1'
                  : 'https://media.example.org/4.m3u8',
            ),
          ]);
        }
        expect(await lookup, hasLength(1));
      }
      if (mode == 'other account') {
        controller.loadForAccount(
          accountId: 'switched',
          contextVersion: 1,
          services: const ExternalServiceSettings(),
          ruleState: _enabled(rules),
          history: const [],
        );
      }
      if (mode == 'refreshed hit') {
        final update = seed.verifiedLinesForProvider(
          subject,
          _episode,
          providerId: rules.last.id,
          forceRefresh: true,
        );
        providers.succeed(5);
        expect((await update).single.id, 'line-5');
      }
      final prior = providers.calls.length;
      final caller = RulePlaybackCancellationToken();
      final request = controller.linesForEpisodeMode(
        mode == 'changed content'
            ? AnimeSubject.fromJson({...subject.toJson(), 'region': 'other'})
            : subject,
        _episode,
        cancellationToken: caller,
        preferredProviderId: mode == 'preferred' ? rules.first.id : null,
        forceRefresh: mode == 'refresh',
      );
      await Future<void>.delayed(Duration.zero);
      final fresh = providers.calls.skip(prior).toList();
      caller.cancel();
      final result = await request;
      if (mode == 'ready' || mode == 'refreshed hit') {
        expect(
          fresh,
          isEmpty,
          reason: 'No competing page should start for a proven peer.',
        );
        expect(result.single.id, mode == 'ready' ? 'ready' : 'line-5');
      } else {
        expect(fresh, isNotEmpty, reason: 'Keep the original quick race.');
        if (mode == 'disabled') {
          expect(fresh.any((c) => c.id == rules.last.id), isFalse);
        }
      }
      expect(providers.active, 0);
    });
  }

  test('same numeric ID in another season cannot reuse TVBox media', () async {
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.host == 'media.example.org') return _mp4();
        return http.Response(
          jsonEncode({
            'list': [
              for (final season in [1, 2])
                {
                  'vod_id': season,
                  'vod_name': '测试番剧 第$season季',
                  'vod_play_from': 'original',
                  'vod_play_url': '第2集\$https://media.example.org/s$season.mp4',
                },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    final controller = _controller(_source(resolver));
    Future<String?> episode(int season) async {
      final lines = await controller.linesForEpisodeMode(
        _subject,
        AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'seasonNumber': season,
          'seasonEpisodeNumber': 2,
        }),
        expandAll: true,
      );
      return lines.single.url;
    }

    expect(await episode(1), endsWith('/s1.mp4'));
    expect(await episode(2), endsWith('/s2.mp4'));
    expect(await episode(1), endsWith('/s1.mp4'));
  });

  testWidgets('matching rule readers share work until the last one leaves', (
    tester,
  ) async {
    final sources = _PendingSources();
    final source = _source(sources);
    final callers = List.generate(20, (_) => RulePlaybackCancellationToken());
    final requests = [
      for (final caller in callers)
        source.linesForEpisode(_subject, _episode, cancellationToken: caller),
    ];
    await tester.pump();
    expect(sources.calls, hasLength(1));
    for (final caller in callers.take(19)) {
      caller.cancel();
    }
    await tester.pump();
    expect(sources.active, 1);
    expect(await Future.wait(requests.take(19)), everyElement(isEmpty));
    callers.last.cancel();
    await tester.pump();
    expect(await requests.last, isEmpty);
    expect(sources.active, 0);

    final fresh = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    expect(sources.calls, hasLength(2));
    sources.succeed(1);
    await tester.pump();
    expect((await fresh).single.id, 'line-1');
    sources.succeed(0);
    await tester.pump();
    expect(
      (await source.linesForEpisode(_subject, _episode)).single.id,
      'line-1',
    );
  });

  testWidgets('private source requests share neither active work nor results', (
    tester,
  ) async {
    final sources = _PendingSources();
    final source = _source(
      sources,
      rule: _rule.copyWith(requestHeaders: const {'X-API-Key': 'fixture-only'}),
    );
    final first = source.linesForEpisode(_subject, _episode);
    final second = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    expect(sources.active, 2);
    sources.succeed(0);
    sources.succeed(1);
    await tester.pump();
    expect((await first).single.id, 'line-0');
    expect((await second).single.id, 'line-1');
    final next = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    expect(sources.active, 1);
    sources.succeed(2);
    await tester.pump();
    expect((await next).single.id, 'line-2');
  });

  testWidgets('an expired candidate cannot stop the verified backup search', (
    tester,
  ) async {
    final sources = _PendingSources();
    final source = _source(sources, count: 2);
    final lookup = source.verifiedFallbackLinesExcludingProvider(
      _subject,
      _episode,
      excludedProviderId: 'original',
    );
    await tester.pump();
    expect(sources.active, 2);
    sources.succeed(0, expiresAt: DateTime.utc(2000));
    await tester.pump();
    expect(sources.active, 1);
    sources.succeed(1);
    await tester.pump();
    expect((await lookup).single.id, 'line-1');
  });

  testWidgets(
    'progressive results keep two request contexts with one route ID',
    (tester) async {
      final sources = _PendingSources();
      final source = _source(sources);
      final updates = source.lineUpdatesForEpisode(_subject, _episode).toList();
      await tester.pump();
      final variants = [
        for (final variant in ['A', 'B'])
          PlaybackLine(
            id: 'shared-name',
            episodeId: _episode.id,
            providerId: _rule.id,
            providerName: _rule.name,
            title: _episode.title,
            quality: '1080P',
            format: 'mp4',
            available: true,
            clientVerified: true,
            url: 'https://media.example.org/2.mp4',
            headers: {'X-Variant': variant},
          ),
      ];
      sources.calls.first.result.complete(variants);
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(sources.calls, hasLength(2));
      sources.calls.last.result.complete(variants);
      await tester.pump();
      final finalLines = (await updates).last.lines;
      expect(finalLines.map((line) => line.headers['X-Variant']), ['A', 'B']);
    },
  );

  testWidgets(
    'quick timeout leaves the shared inventory and verification alive',
    (tester) async {
      final providers = _PendingSources();
      final source = _source(providers);
      final quick = source.linesForEpisode(_subject, _episode);
      final scan = source.lineUpdatesForEpisode(_subject, _episode).toList();
      final full = source.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
      );
      await tester.pump();
      expect(providers.calls, hasLength(2));
      await tester.pump(const Duration(milliseconds: 6500));
      expect(await quick, isEmpty);
      expect(providers.active, 2);
      providers.succeed(0);
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(providers.calls, hasLength(2));
      providers.succeed(1);
      await tester.pump();
      expect((await full).single.id, 'line-1');
      final snapshots = await scan;
      expect(snapshots.first.lines.single.id, 'line-0');
      expect(snapshots.last.lines.single.id, 'line-1');
      expect(snapshots.last.isComplete, isTrue);
      expect(snapshots.last.timedOut, isFalse);
    },
  );

  for (final full in [true, false]) {
    testWidgets(
      'unresponsive external adapter is bounded and isolated (full=$full)',
      (tester) async {
        final adapter = _SilentAdapter();
        final controller = _controller(adapter);
        final parent = RulePlaybackCancellationToken();
        List<PlaybackLine>? inventory;
        controller
            .linesForEpisodeMode(
              _subject,
              _episode,
              expandAll: full,
              cancellationToken: parent,
            )
            .then((lines) => inventory = lines);
        await tester.pump();
        await tester.pump(Duration(seconds: full ? 23 : 11));
        expect(inventory, isNull);
        await tester.pump(const Duration(seconds: 1));
        expect(inventory, isEmpty);
        expect(adapter.token.isCancelled, isTrue);
        expect(parent.isCancelled, isFalse);
      },
    );
  }

  testWidgets(
    'account, origin, runtime, request config and stable ID scope both readers and hits',
    (tester) async {
      final providers = _PendingSources();
      final source = _source(providers);
      final config = <String, dynamic>{'variant': 'blue'};
      final changed = _source(
        providers,
        rule: _rule.copyWith(rawConfig: config),
      );
      List<Future<List<PlaybackLine>>> requests() => [
        source.linesForEpisode(_subject, _episode),
        _source(
          providers,
          namespace: 'other',
        ).linesForEpisode(_subject, _episode),
        source.linesForEpisode(
          AnimeSubject.fromJson({..._subject.toJson(), 'region': 'other'}),
          _episode,
        ),
        for (final metadata in [
          {'duration': '90:00'},
          {'stableKey': 'part-two'},
          {'seasonEpisodeNumber': 1},
        ])
          source.linesForEpisode(
            _subject,
            AnimeEpisode.fromJson({..._episode.toJson(), ...metadata}),
          ),
        changed.linesForEpisode(_subject, _episode),
      ];
      final first = requests();
      await tester.pump();
      expect(providers.active, first.length);
      for (var i = 0; i < first.length; i++) {
        providers.succeed(i);
      }
      await tester.pump();
      final before = await Future.wait(first);
      final hits = await Future.wait(requests());
      expect(
        hits.map((lines) => lines.single.id),
        before.map((lines) => lines.single.id),
      );
      expect(providers.calls, hasLength(first.length));
      config['variant'] = 'green';
      final next = changed.linesForEpisode(_subject, _episode);
      await tester.pump();
      expect(
        providers.active,
        1,
        reason: 'In-place config edits must invalidate a previous result.',
      );
      providers.succeed(first.length);
      await tester.pump();
      expect((await next).single.id, isNot(before.last.single.id));
    },
  );

  testWidgets('one malformed endpoint cannot break a healthy sibling', (
    tester,
  ) async {
    final providers = _PendingSources();
    final rules = [
      _rule.copyWith(searchUrl: 'https://api.example.org/search?q=%FF'),
      _fixture(1),
    ];
    final source = RulePlaybackSourceRepository(
      repository: RulePluginRepository(extraRules: rules),
      ruleState: _enabled(rules),
      resolver: providers,
    );
    final lookup = source.linesForEpisode(_subject, _episode);
    await tester.pump();
    final healthy = providers.calls.indexWhere(
      (call) => call.id == rules.last.id,
    );
    expect(healthy, isNonNegative);
    providers.succeed(healthy);
    await tester.pump();
    expect((await lookup).single.providerId, rules.last.id);
  });

  for (final full in [true, false]) {
    testWidgets('rule refresh retires the other lookup mode too (full=$full)', (
      tester,
    ) async {
      final providers = _PendingSources();
      final controller = _controller(_source(providers));
      Future<List<PlaybackLine>> request(bool all, {bool refresh = false}) =>
          controller.linesForEpisodeMode(
            _subject,
            _episode,
            expandAll: all,
            forceRefresh: refresh,
          );

      for (final all in [false, true]) {
        final seed = request(all);
        await tester.pump();
        expect(providers.active, 1);
        providers.succeed(all ? 1 : 0);
        await tester.pump();
        expect((await seed).single.id, all ? 'line-1' : 'line-0');
      }

      final refreshed = request(full, refresh: true);
      await tester.pump();
      expect(
        providers.active,
        1,
        reason: 'Explicit refresh must reach a provider.',
      );
      providers.succeed(2);
      await tester.pump();
      expect((await refreshed).single.id, 'line-2');
      final crossMode = request(!full);
      await tester.pump();
      expect(
        providers.active,
        1,
        reason: 'An old sibling snapshot must not reappear.',
      );
      providers.succeed(3);
      await tester.pump();
      expect((await crossMode).single.id, 'line-3');
    });
  }
}

http.Response _mp4() => http.Response.bytes(
  [0, 0, 0, 24, ...ascii.encode('ftyp'), ...List.filled(16, 0)],
  206,
  headers: {
    'content-type': 'video/mp4',
    'content-length': '24',
    'content-range': 'bytes 0-23/24',
  },
);

PlaybackDiscoveryController _controller(PlaybackSourceRepository source) {
  final controller = PlaybackDiscoveryController(
    backendRepository: (_) => null,
    ruleRepository: (_) => source,
    createStartupProbeClient: () =>
        MockClient((_) async => http.Response('', 503)),
    verifyLine:
        (
          line, {
          enrichMetadata = true,
          forceRefresh = false,
          cancellationToken,
        }) async => line,
    isContextCurrent: (version) => version == 1,
    clearRuleRuntimeCaches: () {},
  );
  addTearDown(controller.dispose);
  controller.loadForAccount(
    accountId: 'deadline-fixture',
    contextVersion: 1,
    services: const ExternalServiceSettings(),
    ruleState: _enabled([_rule]),
    history: const [],
  );
  return controller;
}

class _SilentAdapter extends EmptyPlaybackSourceRepository {
  late RulePlaybackCancellationToken token;
  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    token = cancellationToken!;
    return Completer<List<PlaybackLine>>().future;
  }
}

// Simulate providers that acknowledge cancellation late or never. Each
// pending call represents external work, not a timer in the test fixture.
class _PendingSources extends RulePlaybackResolver {
  final calls =
      <
        ({
          String id,
          RulePlaybackCancellationToken token,
          Completer<List<PlaybackLine>> result,
        })
      >[];

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    final result = Completer<List<PlaybackLine>>();
    calls.add((id: rule.id, token: cancellationToken!, result: result));
    return result.future;
  }

  void succeed(int index, {DateTime? expiresAt}) {
    final call = calls[index];
    call.result.complete([
      PlaybackLine(
        id: 'line-$index',
        episodeId: _episode.id,
        providerId: call.id,
        providerName: call.id,
        title: _episode.title,
        quality: '1080P',
        format: 'mp4',
        available: true,
        clientVerified: true,
        expiresAt: expiresAt,
        url: 'https://media.example.org/$index.mp4',
      ),
    ]);
  }

  int get active => calls
      .where((call) => !call.result.isCompleted && !call.token.isCancelled)
      .length;
}

RulePlaybackSourceRepository _source(
  RulePlaybackResolver resolver, {
  int count = 1,
  RulePlugin? rule,
  String namespace = 'deadline',
}) {
  final rules = rule == null ? List.generate(count, _fixture) : [rule];
  return RulePlaybackSourceRepository(
    repository: RulePluginRepository(extraRules: rules),
    ruleState: _enabled(rules),
    resolver: resolver,
    cacheNamespace: namespace,
  );
}

RulePluginState _enabled(List<RulePlugin> rules) => RulePluginState(
  installedIds: {for (final rule in rules) rule.id},
  enabledIds: {for (final rule in rules) rule.id},
  customRules: rules,
  approvedPermissionDigests: {
    for (final rule in rules) rule.id: rule.effectiveManifest.permissionDigest,
  },
);

final _rule = _fixture(0);

RulePlugin _fixture(int index) => RulePlugin(
  priority: index,
  id: 'custom:tvbox:budget-$index',
  name: 'Deadline fixture $index',
  version: '1.0',
  source: RuleSourceKind.tvbox,
  contentType: RuleContentType.anime,
  engine: 'tvbox-json-api',
  updatedAt: DateTime.utc(2026, 7, 13),
  qualityScore: 80,
  tags: const [],
  baseUrl: 'https://api.example.org/vod',
  searchUrl: 'https://api.example.org/vod',
  searchable: true,
  quickSearch: true,
  filterable: false,
  permissionManifest: RulePermissionManifest.untrusted(
    id: 'custom:tvbox:budget-$index',
    name: 'Deadline fixture $index',
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: ['anime'],
    pageDomains: ['api.example.org'],
    mediaDomains: ['media.example.org'],
    customReferer: true,
  ),
);

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: '测试番剧',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全12集',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);

const _episode = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '第二集',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '',
);
