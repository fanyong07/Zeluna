import 'dart:async';
import 'dart:convert';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/rules/media_probe_budget.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

PlaybackLine _row(
  String path, {
  String quality = '1080P',
  bool server = false,
  bool mustProbe = false,
}) => PlaybackLine(
  id: path,
  episodeId: 1,
  providerId: 'catalog',
  providerName: 'test',
  title: '第1集',
  quality: quality,
  format: 'TS',
  url: 'https://media.invalid/$path.ts',
  serverVerified: server,
  requiresClientProbe: mustProbe,
  available: !mustProbe,
);

const _subject = AnimeSubject(
  id: 41,
  title: '预算样本',
  originalTitle: '预算样本',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2025-01-01',
  platform: 'TV',
  language: 'ja',
  region: 'JP',
  status: 'airing',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'bangumi',
);
const _episode = AnimeEpisode(
  id: 1,
  subjectId: 41,
  number: 1,
  title: '第1集',
  airdate: '2025-01-01',
  duration: '24:00',
  description: '',
);

final class _Inventory extends PlaybackSourceRepository {
  _Inventory([this.load]);
  final Future<List<PlaybackLine>> Function()? load;
  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async =>
      load?.call() ??
      [_row('server', server: true), _row('mandatory', mustProbe: true)];
}

PlaybackDiscoveryController _controller(
  PlaybackLineVerifier verify, {
  _Inventory? source,
}) {
  final controller =
      PlaybackDiscoveryController(
        backendRepository: (_) => source ?? _Inventory(),
        ruleRepository: (_) => throw StateError('rules disabled'),
        verifyLine: verify,
        isContextCurrent: (v) => v == 1,
        clearRuleRuntimeCaches: () {},
      )..loadForAccount(
        accountId: 'guest',
        contextVersion: 1,
        services: const ExternalServiceSettings(
          playbackBackendEnabled: true,
          playbackBackendEndpoint: 'https://backend.example',
        ),
        ruleState: const RulePluginState(),
        history: const [],
      );
  addTearDown(controller.dispose);
  return controller;
}

final class _RuleResolver extends RulePlaybackResolver {
  final observed = <int?>[];
  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    observed.add(cancellationToken?.probeBudget?.generation);
    return [_row('rule').withEvidence(outcome: ClientProbeOutcome.passed)];
  }
}

http.Response _media() => http.Response.bytes(
  List.filled(376, 0)
    ..[0] = 0x47
    ..[188] = 0x47,
  206,
  headers: {'content-type': 'video/mp2t'},
);

Future<void> _tick() => Future<void>.delayed(Duration.zero);

void main() {
  test(
    'response, first nonempty bytes and full validation have distinct clocks',
    () async {
      var sent = 0;
      Stream<List<int>> body() async* {
        yield const [];
        await Future<void>.delayed(const Duration(milliseconds: 25));
        yield _media().bodyBytes.sublist(0, 188);
        await Future<void>.delayed(const Duration(milliseconds: 25));
        yield _media().bodyBytes.sublist(188);
      }

      final resolver = RulePlaybackResolver(
        client: MockClient.streaming((request, _) async {
          sent++;
          return http.StreamedResponse(
            body(),
            206,
            request: request,
            headers: {'content-type': 'video/mp2t', 'content-length': '376'},
          );
        }),
      );
      final row = _row('timing', server: true);
      expect(row.probeResponseTime, isNull);
      expect(row.probeFirstChunkTime, isNull);
      final checked = await resolver.verifyPlaybackLine(line: row);
      expect(checked.available, isTrue);
      final headers = checked.probeResponseTime!;
      final chunk = checked.probeFirstChunkTime!;
      expect(chunk - headers, greaterThan(const Duration(milliseconds: 12)));
      expect(
        checked.latency! - chunk,
        greaterThan(const Duration(milliseconds: 12)),
      );
      expect(
        (await resolver.verifyPlaybackLine(line: row)).probeFirstChunkTime,
        chunk,
      );
      expect(sent, 1);
      expect(checked.withEvidence(quality: 'HD').probeResponseTime, headers);
      expect(
        checked
            .withEvidence(outcome: ClientProbeOutcome.retryable)
            .probeFirstChunkTime,
        isNull,
      );
    },
  );

  for (final format in ['HLS', 'DASH']) {
    test(
      '$format uses actual media bytes instead of playlists and init data',
      () async {
        final paths = <String>[];
        final root = format == 'HLS' ? 'index.m3u8' : 'index.mpd';
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            final path = request.url.pathSegments.last;
            paths.add(path);
            if (path == root) {
              return http.Response.bytes(
                utf8.encode(
                  format == 'HLS'
                      ? '#EXTM3U\n#EXTINF:6,\nmain.ts\n#EXT-X-ENDLIST\n'
                      : '<MPD type="static" mediaPresentationDuration="PT60S"><Period><AdaptationSet contentType="video" mimeType="video/mp4">'
                            '<SegmentTemplate initialization="init.ts" media="main.ts" startNumber="1" />'
                            '<Representation id="v" width="1280" height="720" bandwidth="3000000"/>'
                            '</AdaptationSet></Period></MPD>',
                ),
                200,
                headers: {
                  'content-type': format == 'HLS'
                      ? 'application/vnd.apple.mpegurl'
                      : 'application/dash+xml',
                },
              );
            }
            if (path == 'main.ts') {
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
            return _media();
          }),
        );
        final checked = await resolver.verifyPlaybackLine(
          line: PlaybackLine(
            id: 'timing-$format',
            episodeId: 1,
            providerId: 'catalog',
            providerName: 'catalog',
            title: 'test',
            quality: 'auto',
            format: format,
            url: 'https://media.invalid/$root',
            available: true,
          ),
        );
        expect(paths, [root, if (format == 'DASH') 'init.ts', 'main.ts']);
        expect(checked.available, isTrue);
        expect(
          checked.probeFirstChunkTime! - checked.probeResponseTime!,
          greaterThan(const Duration(milliseconds: 12)),
        );
        expect(
          checked.latency!,
          greaterThanOrEqualTo(checked.probeFirstChunkTime!),
        );
      },
    );
  }

  test(
    'the startup payload race shares slots and drops queued peers on success',
    () async {
      final budget = MediaProbeBudget();
      final token = RulePlaybackCancellationToken(probeBudget: budget);
      final gate = Completer<void>();
      final started = <String>[];
      final client = MockClient((request) async {
        started.add(request.url.path);
        await gate.future;
        return _media();
      });
      addTearDown(client.close);
      final result = LocalRouteRanker().raceFastestPlayable(
        [for (var i = 0; i < 4; i++) _row('rank$i', server: true)],
        client: client,
        cancellationToken: token,
      );
      await _tick();
      expect(started, ['/rank0.ts', '/rank1.ts']);
      gate.complete();
      expect((await result)?.id, anyOf('rank0', 'rank1'));
      await _tick();
      expect(started, hasLength(2));
      expect(token.isCancelled, isFalse);
    },
  );

  test('a late verification is ignored after a network switch', () async {
    final budget = MediaProbeBudget();
    final token = RulePlaybackCancellationToken(probeBudget: budget);
    final gate = Completer<PlaybackLine>();
    final controller = _controller(
      (
        line, {
        enrichMetadata = true,
        forceRefresh = false,
        cancellationToken,
      }) => gate.future,
    );
    final row = _row('delayed', mustProbe: true);
    final result = controller.verifyPlaybackLine(row, cancellationToken: token);
    budget.invalidate();
    gate.complete(row.withEvidence(outcome: ClientProbeOutcome.passed));
    expect(await result, same(row));
  });

  test(
    'network changes detach pending catalogues but never cancel an open',
    () async {
      final previous = Completer<List<PlaybackLine>>();
      var calls = 0;
      final source = _Inventory(() async {
        if (++calls == 1) return previous.future;
        return [_row('new', server: true)];
      });
      final controller = _controller(
        (
          line, {
          enrichMetadata = true,
          forceRefresh = false,
          cancellationToken,
        }) async => line,
        source: source,
      );
      final original = RulePlaybackCancellationToken();
      final first = controller.linesForEpisode(
        _subject,
        _episode,
        cancellationToken: original,
      );
      await _tick();
      expect(calls, 1);
      controller.invalidateWarmupsForNetwork();
      final second = controller.linesForEpisode(_subject, _episode);
      await _tick();
      previous.complete([_row('old', server: true)]);
      expect((await first).single.id, 'old');
      expect(original.isCancelled, isFalse);
      expect((await second).single.id, 'new');
      expect(
        (await controller.linesForEpisode(_subject, _episode)).single.id,
        'new',
      );
      expect(calls, 2);
    },
  );

  test(
    'a previous device check may finish without overwriting new network evidence',
    () async {
      final previous = Completer<PlaybackLine>();
      final row = _row('same', mustProbe: true);
      var checks = 0;
      final controller = _controller((
        line, {
        enrichMetadata = true,
        forceRefresh = false,
        cancellationToken,
      }) async {
        if (++checks == 1) return previous.future;
        return row.withEvidence(
          outcome: ClientProbeOutcome.passed,
          latency: const Duration(milliseconds: 20),
        );
      }, source: _Inventory(() async => [row]));
      final first = controller.linesForEpisode(_subject, _episode);
      await _tick();
      expect(checks, 1);
      controller.invalidateWarmupsForNetwork();
      final second = controller.linesForEpisode(_subject, _episode);
      await _tick();
      previous.complete(
        row.withEvidence(
          outcome: ClientProbeOutcome.passed,
          latency: const Duration(milliseconds: 900),
        ),
      );
      expect(
        (await first).any((line) => line.latency?.inMilliseconds == 900),
        isTrue,
      );
      expect(
        (await second).any((line) => line.latency?.inMilliseconds == 20),
        isTrue,
      );
      final cached = controller.prefetchedLineForEpisode(_subject, _episode);
      expect(cached?.latency?.inMilliseconds, 20);
      expect(checks, 2);
    },
  );

  test(
    'detail checks without a panel budget cannot hydrate from old network media',
    () async {
      var requests = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          requests++;
          return _media();
        }),
      );
      final row = _row('same', mustProbe: true);
      final controller = _controller(
        (
          line, {
          enrichMetadata = true,
          forceRefresh = false,
          cancellationToken,
        }) => resolver.verifyPlaybackLine(
          line: line,
          enrichMetadata: enrichMetadata,
          cancellationToken: cancellationToken,
        ),
        source: _Inventory(() async => [row]),
      );
      await controller.linesForEpisode(_subject, _episode);
      expect(requests, 1);
      controller.invalidateWarmupsForNetwork();
      await controller.linesForEpisode(_subject, _episode);
      expect(requests, 2);
      await controller.linesForEpisode(_subject, _episode);
      expect(requests, 2);
      final liveAction = _subject.copyWith(source: 'tmdb:tv', animation: false);
      await controller.linesForEpisode(liveAction, _episode);
      expect(requests, 2);
    },
  );

  test(
    'inventory defers only optional timing and shares the caller budget with required checks',
    () async {
      final attempts = <(String, int?)>[];
      final controller = _controller((
        line, {
        enrichMetadata = true,
        forceRefresh = false,
        cancellationToken,
      }) async {
        attempts.add((line.id, cancellationToken?.probeBudget?.generation));
        return line.withEvidence(outcome: ClientProbeOutcome.passed);
      });
      final budget = MediaProbeBudget(schedulesTimings: true);
      Future<void> scan() async {
        await controller
            .lineUpdatesForEpisode(
              _subject,
              _episode,
              cancellationToken: RulePlaybackCancellationToken(
                probeBudget: budget,
              ),
            )
            .last;
      }

      await scan();
      expect(attempts, [('mandatory', budget.generation)]);
      attempts.clear();
      budget.schedulesTimings = false;
      await scan();
      expect(
        attempts,
        unorderedEquals([
          ('mandatory', budget.generation),
          ('server', budget.generation),
        ]),
      );
    },
  );

  test(
    'rule resolution inherits episode budget and never replays a previous network',
    () async {
      final rule = RulePlugin(
        id: 'fixture:probe-budget',
        name: 'sample',
        version: '1.0.0',
        source: RuleSourceKind.custom,
        contentType: RuleContentType.anime,
        engine: 'tvbox-json-api',
        updatedAt: DateTime.utc(2026),
        qualityScore: 100,
        tags: const [],
        baseUrl: 'https://rule.example',
        searchUrl: 'https://rule.example/search?q={keyword}',
        searchable: true,
        quickSearch: true,
        filterable: false,
      );
      final resolver = _RuleResolver();
      final repository = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: RulePluginState(
          installedIds: {rule.id},
          enabledIds: {rule.id},
          customRules: [rule],
          approvedPermissionDigests: {
            rule.id: rule.effectiveManifest.permissionDigest,
          },
        ),
        resolver: resolver,
        cacheNamespace: 'r3-budget-fixture',
      );
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final budget = MediaProbeBudget();
      final epoch = budget.generation;
      Future<List<PlaybackLine>> lookup() => repository.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
        cancellationToken: RulePlaybackCancellationToken(probeBudget: budget),
      );
      expect((await lookup()).single.id, 'rule');
      await lookup();
      expect(resolver.observed, [epoch]);
      budget.invalidate();
      await lookup();
      expect(resolver.observed, [epoch, budget.generation]);
      for (final network in [0, 0, 1, 1]) {
        await repository.linesForEpisodeMode(
          _subject,
          _episode,
          expandAll: true,
          cancellationToken: RulePlaybackCancellationToken(
            networkEpoch: network,
          ).fork(),
        );
      }
      expect(resolver.observed, [epoch, budget.generation, null, null]);
    },
  );

  for (final total in [64, 100]) {
    test(
      '$total candidates share a dynamic budget and two slots per host',
      () async {
        final budget = MediaProbeBudget();
        final gate = Completer<void>();
        final started = <int>[];
        final active = <int, int>{};
        var peak = 0;
        var maxOnHost = 0;
        final jobs = [
          for (var i = 0; i < total; i++)
            budget.run('h${i ~/ 5}', RulePlaybackCancellationToken(), () async {
              started.add(i);
              final host = i ~/ 5;
              active[host] = (active[host] ?? 0) + 1;
              if (active[host]! > maxOnHost) maxOnHost = active[host]!;
              final running = active.values.fold(0, (n, c) => n + c);
              if (running > peak) peak = running;
              await gate.future;
              active[host] = active[host]! - 1;
              return i;
            }),
        ];
        await _tick();
        expect(started.length, 4);
        expect(started.map((i) => i ~/ 5).toSet(), hasLength(4));
        budget.limit = 8;
        await _tick();
        expect(started.length, 8);
        budget.limit = 12;
        await _tick();
        expect(started.length, 12);
        expect(started.map((i) => i ~/ 5).toSet(), hasLength(12));
        budget.limit = 2;
        await _tick();
        expect(started.length, 12);
        gate.complete();
        expect(await Future.wait(jobs), List.generate(total, (i) => i));
        expect(maxOnHost, lessThanOrEqualTo(2));
        expect(peak, 12);
      },
    );
  }

  test(
    'queued cancellation releases quickly, open wins, exceptions give back capacity',
    () async {
      final budget = MediaProbeBudget(limit: 1);
      final token = RulePlaybackCancellationToken();
      final canceled = RulePlaybackCancellationToken();
      final gate = Completer<int>();
      final order = <int>[];
      final busy = budget.run('a', token, () => gate.future);
      final old = budget.run('b', canceled, () async => 99);
      final background = budget.run('b', token, () async => order..add(2));
      final open = budget.run(
        'c',
        token,
        () async => order..add(1),
        foreground: true,
      );
      canceled.cancel();
      expect(await old.timeout(const Duration(seconds: 1)), isNull);
      gate.complete(1);
      await Future.wait([busy, background, open]);
      expect(order, [1, 2]);
      await expectLater(
        budget.run<int>('a', token, () => throw StateError('x')),
        throwsStateError,
      );
      expect(await budget.run('a', token, () async => 3), 3);
    },
  );

  test('network or episode retirement cannot publish old work', () async {
    final budget = MediaProbeBudget(limit: 1);
    final token = RulePlaybackCancellationToken(probeBudget: budget);
    final gate = Completer<int>();
    final running = budget.run('a', token, () => gate.future);
    final queued = budget.run('b', token, () async => 2);
    await _tick();
    final before = budget.generation;
    budget.invalidate();
    expect(budget.generation, isNot(before));
    expect(await queued, isNull);
    gate.complete(1);
    expect(await running, isNull);
    expect(await budget.run('a', token, () async => 4), 4);
    budget.dispose();
    expect(await budget.run('a', token, () async => 5), isNull);
  });

  test(
    'child token inherits reservation, extra samples follow live panel and network state',
    () {
      final budget = MediaProbeBudget(limit: 8);
      final parent = RulePlaybackCancellationToken(
        probeBudget: budget,
        probeReserved: true,
        measureAnimeSize: true,
        refreshAnimeMeasurement: true,
      );
      final child = parent.fork();
      expect(child.probeBudget, same(budget));
      expect(child.probeReserved, isTrue);
      expect(child.refreshAnimeMeasurement, isTrue);
      expect(child.measureAnimeSize, isTrue);
      expect(child.allowExtraAnimeSample, isFalse);
      budget.panelOpen = true;
      expect(child.allowExtraAnimeSample, isTrue);
      budget.limit = 2;
      expect(child.allowExtraAnimeSample, isFalse);
      budget.limit = 8;
      budget.panelOpen = false;
      expect(child.allowExtraAnimeSample, isFalse);
      child.cancel();
      expect(parent.isCancelled, isFalse);
    },
  );

  test(
    'resolver and reserved measurement share host capacity without nesting',
    () async {
      final budget = MediaProbeBudget(limit: 8);
      final gate = Completer<void>();
      var sent = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          sent++;
          await gate.future;
          return _media();
        }),
      );
      final token = RulePlaybackCancellationToken(probeBudget: budget);
      final holder = RulePlaybackCancellationToken(
        probeBudget: budget,
        probeReserved: true,
        measureAnimeSize: true,
      );
      final reserved = budget.run(
        'MEDIA.INVALID.',
        holder,
        () => resolver.verifyPlaybackLine(
          line: _row('reserved'),
          cancellationToken: holder,
        ),
      );
      final normal = [
        for (final name in ['a', 'b', 'c'])
          resolver.verifyPlaybackLine(
            line: _row(name),
            cancellationToken: token,
          ),
      ];
      await _tick();
      expect(sent, 2);
      gate.complete();
      expect((await reserved)?.available, isTrue);
      expect((await Future.wait(normal)).every((l) => l.available), isTrue);
      expect(sent, 4);
    },
  );

  test(
    'fresh measurements isolate cache by rendition, network, mode and episode budget',
    () async {
      var calls = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          calls++;
          return _media();
        }),
      );
      final budget = MediaProbeBudget();
      Future<void> read({
        bool measure = true,
        bool refresh = false,
        String quality = '1080P',
        MediaProbeBudget? scope,
      }) async {
        final line = await resolver.verifyPlaybackLine(
          line: _row('a', quality: quality),
          cancellationToken: RulePlaybackCancellationToken(
            probeBudget: scope ?? budget,
            measureAnimeSize: measure,
            refreshAnimeMeasurement: refresh,
          ),
        );
        expect(line.available, isTrue);
      }

      await read(measure: false);
      await read();
      await read();
      expect(calls, 2);
      await read(quality: '4K');
      expect(calls, 3);
      await read(refresh: true);
      await read();
      expect(calls, 4);
      budget.invalidate();
      await read();
      expect(calls, 5);
      await read(scope: MediaProbeBudget());
      expect(calls, 6);
    },
  );

  test('an unsuccessful manual refresh retires the old sample', () async {
    var calls = 0;
    final resolver = RulePlaybackResolver(
      client: MockClient((_) async {
        calls++;
        return calls == 2 ? http.Response('absent', 404) : _media();
      }),
    );
    final budget = MediaProbeBudget();
    Future<PlaybackLine> read({bool refresh = false}) =>
        resolver.verifyPlaybackLine(
          line: _row('change'),
          cancellationToken: RulePlaybackCancellationToken(
            probeBudget: budget,
            measureAnimeSize: true,
            refreshAnimeMeasurement: refresh,
          ),
        );
    expect((await read()).available, isTrue);
    expect((await read(refresh: true)).available, isFalse);
    expect((await read()).available, isTrue);
    expect(calls, 3);
  });
}
