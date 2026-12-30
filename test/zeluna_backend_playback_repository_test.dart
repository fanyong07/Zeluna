import 'dart:convert';

import 'package:anime/src/data/media_download_line_selector.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const subject = AnimeSubject(
    id: 1,
    title: '葬送的芙莉莲',
    originalTitle: 'Sousou no Frieren',
    summary: '',
    coverUrl: null,
    bannerUrl: null,
    date: '2023',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '完结',
    categories: [AnimeCategory(name: '动画')],
    tags: [],
    totalEpisodes: 28,
  );
  const episode = AnimeEpisode(
    id: 101,
    subjectId: 1,
    number: 1,
    title: '第1集',
    airdate: null,
    duration: '',
    description: '',
  );

  test('one unrepresentable expiry cannot hide other candidates', () async {
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode([
            {
              'expires_at': 9007199254740991,
              'url': 'https://cdn.example/invalid.mp4',
            },
            {'url': 'https://cdn.example/episode.mp4'},
          ]),
          200,
        ),
      ),
    );
    addTearDown(repository.dispose);
    final lines = await repository.linesForEpisode(subject, episode);
    expect(lines.single.url, 'https://cdn.example/episode.mp4');
    expect(lines.single.title, '聚合线路2');
  });

  group('provisional public mirrors', () {
    const candidate = <String, Object>{
      'provider_id': 'crawler.anich',
      'tag': '源A-3',
      'early_probe': true,
      'quick': true,
      'url': 'https://a.byteimg.com/start.mp4',
      'format': 'mp4',
      'status': 'client_probe_required',
      'available': false,
      'discovery_pending': true,
    };
    for (final mode in [
      'allowed',
      'notRequested',
      'selfHosted',
      'drama',
      'movie',
      'noHeader',
      'final',
      'quick',
    ]) {
      test('source, consumer and snapshot guards for $mode', () async {
        final queries = <Map<String, String>>[];
        final repo = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example.com',
          service: mode == 'selfHosted'
              ? NetworkServiceKind.selfHostedPlaybackBackend
              : NetworkServiceKind.officialPlaybackBackend,
          client: MockClient((request) async {
            queries.add(request.url.queryParameters);
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  candidate,
                  for (final invalid in <Map<String, Object>>[
                    {'available': true},
                    {'status': 'server_verified'},
                    {'provider_id': 'other'},
                    {'quick': false},
                    {'is_live': true},
                    {
                      'headers': {'Origin': 'https://extra.example'},
                    },
                    {'expires_at': 1},
                    {'expires_at': 'invalid'},
                    {'discovery_pending': false},
                    {'client_resolver': {}},
                    {'url': 'https://a.byteimg.com/index.html'},
                    {'line_id': ' ', 'early_probe': 'yes'},
                  ])
                    {...candidate, ...invalid},
                ]),
              ),
              200,
              headers: {
                if (mode != 'noHeader') 'x-zeluna-early-probe': 'snapshot',
                if (mode != 'final') 'x-zeluna-discovery': 'pending',
                'x-zeluna-progress': '1',
              },
            );
          }),
        );
        addTearDown(repo.dispose);
        final progress = mode == 'notRequested'
            ? PlaybackScanProgress()
            : PlaybackScanProgress.early();
        final se = mode == 'drama' || mode == 'movie';
        final item = !se
            ? subject
            : AnimeSubject.fromJson({
                ...subject.toJson(),
                'id': 15,
                'source': mode == 'drama' ? 'tmdb:tv:15' : 'tmdb:movie:15',
                'stableKey': null,
                'platform': mode == 'drama' ? 'TV' : 'Movie',
                'categories': const [],
              });
        final lines = await repo.linesForEpisodeMode(
          item,
          episode,
          expandAll: mode != 'quick',
          progress: progress,
        );
        expect(
          queries.single['early_probe'],
          ['allowed', 'noHeader', 'final'].contains(mode) ? '1' : null,
        );
        if (mode == 'allowed') {
          final choice = lines.single;
          expect(choice.providerName, '源A-3');
          expect(choice.available, isFalse);
          expect(choice.publicHttpOnly && choice.requiresClientProbe, isTrue);
          expect(progress.provisional!.single, same(choice));
        } else {
          expect(lines, isEmpty);
          if (mode == 'final') {
            expect(progress.provisional, isEmpty);
          } else {
            expect(progress.provisional, isNull);
          }
        }
      });
    }
  });

  AnimeEpisode ep(int n, {int? relative, int season = 2}) => AnimeEpisode(
    id: 1000 + n,
    subjectId: 1,
    number: n,
    title: '第$n集',
    stableKey: 'episode:$n',
    seasonNumber: season,
    seasonEpisodeNumber: relative,
    airdate: null,
    duration: '',
    description: 'metadata',
  );
  test('continuous sequel numbering preserves identity and display order', () {
    final entries = [ep(28), ep(26), ep(27)];
    final actual = inferSeasonEpisodeNumbers(entries);
    expect(actual.map((e) => e.seasonEpisodeNumber), [3, 1, 2]);
    expect(
      actual.map((e) => (e.number, e.id, e.identityKey(), e.description)),
      entries.map((e) => (e.number, e.id, e.identityKey(), e.description)),
    );
    for (final nonSeason in [
      [ep(26)],
      [ep(26), ep(28)],
      [ep(26), ep(26)],
      [ep(26), ep(27, relative: 7)],
      [ep(26), ep(27, season: 3)],
      [ep(1), ep(2)],
      [
        AnimeEpisode(
          id: 1039,
          subjectId: 1,
          number: 39,
          title: '第三十九集',
          seasonNumber: null,
          seasonEpisodeNumber: null,
          airdate: null,
          duration: '',
          description: '',
        ),
        AnimeEpisode(
          id: 1040,
          subjectId: 1,
          number: 40,
          title: '第四十集',
          seasonNumber: null,
          seasonEpisodeNumber: null,
          airdate: null,
          duration: '',
          description: '',
        ),
      ],
    ]) {
      expect(inferSeasonEpisodeNumbers(nonSeason), same(nonSeason));
    }
  });
  const miss = {
    'source': 'matched-site',
    'diagnostic_status': 'matched_no_episode',
    'available': false,
  };
  const feature = {
    'url': 'https://cdn.example/full.mp4',
    'source': 'matched-site',
    'available': true,
    'status': 'server_verified',
    'format': 'mp4',
    'size_bytes': 412 * 1024 * 1024,
  };
  group('reviewed HLS content', () {
    const known =
        'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199';
    const other =
        'b66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199';
    final route = {
      ...feature,
      'tag': '源A-3',
      'format': 'hls',
      'url': 'https://cdn.example/video.m3u8',
      'duration_seconds': 6739.983,
    };
    AnimeSubject film(String id) => AnimeSubject.fromJson({
      ...subject.toJson(),
      'id': int.parse(id.split(':').last),
      'source': id.substring(0, id.lastIndexOf(':')),
      'stableKey': id,
      'title': '模拟电影',
      'platform': 'Movie',
      'totalEpisodes': 1,
    });
    Future<PlaybackLine> read(Map<String, Object> extra) async {
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient(
          (r) async => _jsonResponse([
            {...route, ...extra},
          ]),
        ),
      );
      addTearDown(repo.dispose);
      return (await repo.linesForEpisode(
        film('tmdb:movie:615453'),
        episode,
      )).single;
    }

    bool automatic(PlaybackLine line, String id) => automaticDownloadCandidates(
      [line],
      subject: film(id),
      episode: episode,
      now: DateTime.utc(2026),
    ).isNotEmpty;

    test(
      'same verified bytes cannot autoplay as an unrelated feature',
      () async {
        final line = await read({'hls_content_sha256': known});
        expect(line.serverVerified && line.available, isTrue);
        expect(line.requiresClientProbe || line.captionAdRisk, isFalse);
        for (final key in [
          'tmdb:movie:615453',
          'bangumi:231261',
          'bangumi:311673',
        ]) {
          expect(automatic(line, key), isFalse, reason: key);
        }
        for (final key in ['tmdb:movie:568160', 'bangumi:269235']) {
          expect(automatic(line, key), isTrue, reason: key);
        }
      },
    );
    test(
      'a matching runtime alone can only request a public device check',
      () async {
        for (final row in <Map<String, Object>>[
          {},
          {'hls_content_sha256': 'bad'},
          {'hls_content_sha256': 123},
          {'stale': true, 'hls_content_sha256': known},
        ]) {
          final line = await read(row);
          expect(line.requiresClientProbe && line.publicHttpOnly, isTrue);
          expect(automatic(line, 'tmdb:movie:615453'), isFalse);
          final ok = line.withEvidence(outcome: ClientProbeOutcome.passed);
          expect(automatic(ok, 'tmdb:movie:615453'), isTrue);
        }
      },
    );
    test(
      'same label, unrelated media and unverified metadata stay independent',
      () async {
        for (final row in <Map<String, Object>>[
          {'hls_content_sha256': other},
          {'duration_seconds': 6740.020},
          {
            'format': 'mp4',
            'url': 'https://cdn.example/ok.mp4',
            'hls_content_sha256': known,
          },
        ]) {
          final ok = await read(row);
          expect(ok.requiresClientProbe, isFalse);
          expect(automatic(ok, 'tmdb:movie:615453'), isTrue);
        }
        final pending = await read({
          'hls_content_sha256': known,
          'status': 'client_probe_required',
          'available': false,
        });
        expect(pending.requiresClientProbe, isTrue);
        expect(pending.serverVerified || pending.clientVerified, isFalse);
        expect(
          automatic(
            pending.withEvidence(outcome: ClientProbeOutcome.passed),
            'tmdb:movie:615453',
          ),
          isTrue,
        );
      },
    );
  });
  test(
    'a contradictory season receipt cannot authorize same-number media',
    () async {
      for (final returnedSeason in ['1', 'broken', '2']) {
        final repo = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example',
          client: MockClient((r) async {
            expect(r.url.queryParameters['season_number'], '2');
            return http.Response(
              jsonEncode([feature]),
              200,
              headers: {'x-zeluna-season-number': returnedSeason},
            );
          }),
        );
        addTearDown(repo.dispose);
        final result = await repo.linesForEpisode(subject, ep(1, relative: 1));
        expect(result.any((l) => l.available), returnedSeason == '2');
      }
    },
  );
  test(
    'a season-aware server never triggers a second unscoped lookup',
    () async {
      var calls = 0;
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient((r) async {
          calls++;
          return http.Response(
            jsonEncode([miss]),
            200,
            headers: {'x-zeluna-season-number': '2'},
          );
        }),
      );
      addTearDown(repo.dispose);
      await repo.linesForEpisode(subject, ep(27, relative: 2));
      expect(calls, 1);
    },
  );
  test(
    'a pending discovery header invalidates partial rows without a per-row flag',
    () async {
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient(
          (r) async => http.Response(
            jsonEncode([feature]),
            200,
            headers: {
              'x-zeluna-discovery': 'pending',
              'x-zeluna-progress': '3',
            },
          ),
        ),
      );
      addTearDown(repo.dispose);
      final lines = await repo.linesForEpisodeMode(
        subject,
        episode,
        expandAll: true,
      );
      expect(lines.single.cacheState, 'partial');
    },
  );
  test('backend playback drops adult and specialty providers', () async {
    final repo = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: MockClient(
        (_) async => _jsonResponse([
          {
            ...feature,
            'title': 'clean',
            'provider_id': 'crawler.clean',
            'provider_name': 'Clean source',
          },
          {
            ...feature,
            'title': 'adult-id',
            'provider_id': 'hanime1_1080p',
            'provider_name': 'hanime1',
          },
          {
            ...feature,
            'title': 'adult-embed',
            'provider_id': 'hembed.com',
            'provider_name': 'hembed.com',
          },
          {
            ...feature,
            'title': 'adult-cn',
            'provider_id': 'specialty',
            'provider_name': '里番',
          },
        ]),
      ),
    );
    addTearDown(repo.dispose);
    final lines = await repo.linesForEpisode(subject, episode);
    expect(lines.map((line) => line.title), ['clean']);
  });
  const placeholder = {
    'source': 'pending-site',
    'source_inventory_entry': true,
    'available': false,
  };
  test('catalogue minute units rule out 67s and 78s namesakes', () async {
    const key = 'v1|tmdb:tv:215197|episode:season:1:episode:3';
    final repo = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example',
      client: MockClient(
        (_) async => _jsonResponse([
          for (final secs in [67, 78, 2716, 5820])
            {
              ...feature,
              'url': 'https://cdn.example/$secs.m3u8',
              'title': '$secs',
              'duration_seconds': secs,
              'format': 'hls',
              'is_live': false,
            },
          for (final live in [true, null])
            {
              ...feature,
              'url': 'https://cdn.example/other-$live.m3u8',
              'title': 'other-$live',
              'duration_seconds': 45,
              'format': 'hls',
              'is_live': ?live,
            },
        ]),
      ),
    );
    addTearDown(repo.dispose);
    for (final (identity, raw, reject) in [
      (key, '45', true),
      (key, '00:45:00', true),
      (key, '2', false),
      (key, '24:00', false),
      ('bangumi:1:episode:3', '45', false),
      ('bangumi:1:episode:3', '25min', true),
      ('v1|bangumi:1|episode:3', '97m', true),
      ('bangumi:1:episode:3', '24m', true),
      ('bangumi:1:episode:3', '23m', true),
      ('bangumi:1:episode:3', ' 25 min ', true),
      ('bangumi:1:episode:3', '24:00', false),
      ('bangumi:1:episode:3', '0min', false),
      ('bangumi:1:episode:3', '2m', false),
      ('bangumi:1:episode:3', '181min', false),
      ('bangumi:1:episode:3', '2h25m', false),
      ('bangumi:1:episode:3', '15min extra', false),
      ('v1|archive:bangumi:1|episode:3', '25m', false),
      ('bangumi:1:episode:bad', '25m', false),
      ('v1|bangumi:1|episode:', '25m', false),
      ('v1|archive:tmdb:tv:215197|episode:3', '45', false),
      (key, '181', false),
    ]) {
      final item = AnimeEpisode.fromJson({
        ...episode.toJson(),
        'stableKey': identity,
        'number': 3,
        'duration': raw,
      });
      final lines = await repo.linesForEpisode(subject, item);
      expect(
        lines.where((l) => l.available).map((l) => l.title),
        unorderedEquals([
          if (!reject) ...['67', '78'],
          if (raw != '97m') '2716',
          '5820',
          'other-true',
          'other-null',
        ]),
        reason: '$identity [$raw]',
      );
      expect(item.toJson()['duration'], raw);
    }
  });
  test('short server MP4 never enters a known full episode warmup', () async {
    final repo = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example',
      client: MockClient(
        (_) async => _jsonResponse([
          for (final fields in <Map<String, Object>>[
            {'title': 'extract', 'duration_seconds': 595.4},
            {
              'title': 'pending',
              'durationSeconds': 595,
              'status': 'client_probe_required',
            },
            {'title': 'full', 'duration_seconds': 1540},
            {'title': 'alternate', 'duration_seconds': 1460},
            {'title': 'live', 'duration_seconds': 595, 'is_live': true},
            {'title': 'unknown'},
          ])
            {
              ...feature,
              'url': 'https://cdn.example/${fields['title']}.mp4',
              'size_bytes': 24 * 1024 * 1024,
              ...fields,
            },
        ]),
      ),
    );
    addTearDown(repo.dispose);
    final lines = await repo.linesForEpisode(
      subject,
      const AnimeEpisode(
        id: 108,
        subjectId: 1,
        number: 8,
        title: '第8集',
        airdate: null,
        duration: '00:25:40',
        description: '',
      ),
    );
    final removed = lines.where(
      (line) => line.sourceErrorCategory == 'incomplete_episode',
    );
    expect(
      removed.map((line) => line.title),
      unorderedEquals(['extract', 'pending']),
    );
    expect(
      removed.every(
        (l) =>
            l.url == null &&
            !l.available &&
            !l.requiresClientProbe &&
            !l.serverVerified,
      ),
      isTrue,
    );
    expect(lines.where((l) => l.available), hasLength(4));
    expect(lines.singleWhere((l) => l.title == 'full').vodSeconds, 1540);
    expect(lines.singleWhere((l) => l.title == 'alternate').vodSeconds, 1460);
    expect(lines.singleWhere((l) => l.title == 'live').vodSeconds, isNull);
    expect(removed.every((l) => l.vodSeconds == null), isTrue);
  });
  for (final full in [true, false]) {
    test(
      'legacy full=$full retries only the missing source, keeping episode identity',
      () async {
        final calls = <String>[];
        final repo = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example',
          client: MockClient((r) async {
            expect(r.url.pathSegments[2], full ? 'playback' : 'quick-playback');
            final query = r.url.queryParameters;
            calls.add(query['episode']!);
            if (calls.length == 1) {
              expect(query['season_episode'], '2');
              expect(query['season_number'], '2');
              return _jsonResponse([miss, placeholder]);
            }
            expect(query.containsKey('season_episode'), isFalse);
            expect(query['season_number'], '2');
            return _jsonResponse([
              feature,
              {
                ...feature,
                'source': 'unrelated',
                'url': 'https://cdn.example/other.mp4',
              },
            ]);
          }),
        );
        final lines = await repo.linesForEpisodeMode(
          subject,
          ep(27, relative: 2),
          expandAll: full,
        );
        expect(calls, ['27', '2']);
        expect(lines, hasLength(2));
        expect(lines.where((l) => l.available).single.url, feature['url']);
        expect(lines.every((l) => l.episodeId == 1027), isTrue);
      },
    );
  }
  for (final mode in [
    'supported',
    'playable',
    'empty',
    'search_failed',
    'pending',
    'cancel',
    'anonymous',
  ]) {
    test('no relative retry after $mode', () async {
      var calls = 0;
      final token = RulePlaybackCancellationToken();
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient((r) async {
          calls++;
          if (mode == 'cancel') token.cancel();
          final response = _jsonResponse(switch (mode) {
            'playable' => [miss, feature],
            'empty' => [],
            'search_failed' => [
              {...miss, 'diagnostic_status': 'search_failed'},
            ],
            'pending' => [
              {...miss, 'discovery_pending': true},
            ],
            'anonymous' => [
              {...miss, 'source': ''},
            ],
            _ => [miss],
          });
          return mode == 'supported'
              ? http.Response.bytes(
                  response.bodyBytes,
                  200,
                  headers: {'x-zeluna-season-episode': 'supported'},
                )
              : response;
        }),
      );
      final lines = await repo.linesForEpisodeMode(
        subject,
        ep(27, relative: 2),
        cancellationToken: token,
      );
      expect(calls, 1);
      if (mode == 'cancel') expect(lines, isEmpty);
    });
  }
  test(
    'a 6s ad can never win startup, while genuine full file and stream exceptions remain',
    () async {
      const ad = 'https://highlight-video.cdn.bcebos.com/video/6s/ad';
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient(
          (_) async => _jsonResponse([
            {
              ...feature,
              'title': 'ad',
              'url': ad,
              'size_bytes': 614400,
              'startup_profile': 'mp4_faststart',
              'startup_latency_ms': 110,
            },
            feature,
            for (final extra in <Map<String, Object>>[
              {'title': 'small'},
              {'title': 'estimate', 'size_estimated': true},
              {'title': 'live', 'is_live': true},
              {'title': 'duration', 'duration_seconds': 60},
              {'title': 'threshold', 'size_bytes': 5 * 1024 * 1024},
              {'title': 'hls', 'format': 'hls'},
              {'title': 'dash', 'format': 'dash'},
            ])
              {
                ...feature,
                'url': 'https://cdn.example/${extra['title']}.mp4',
                'size_bytes': 614400,
                ...extra,
              },
          ]),
        ),
      );
      final lines = await repo.linesForEpisode(subject, ep(27, relative: 2));
      final blocked = lines.where((l) => !l.available);
      expect(blocked.map((l) => l.title), unorderedEquals(['ad', 'small']));
      expect(
        blocked.every(
          (l) =>
              l.url == null &&
              !l.requiresClientProbe &&
              !l.serverVerified &&
              l.message!.contains('短片'),
        ),
        isTrue,
      );
      final ranked = rankPlaybackLinesForStartup(
        lines.where((l) => l.title == 'ad' || l.url == feature['url']),
      );
      expect(ranked.first.url, feature['url']);
      expect(lines.where((l) => l.available), hasLength(7));
      var requests = 0;
      final probe = RulePlaybackResolver(
        client: MockClient((_) async {
          requests++;
          return http.Response('', 404);
        }),
      );
      final checked = await probe.verifyPlaybackLine(
        line: const PlaybackLine(
          id: 'ad',
          episodeId: 1027,
          providerId: 'old',
          providerName: 'old',
          title: 'ad',
          quality: '',
          format: 'mp4',
          url: ad,
          available: true,
          serverVerified: true,
        ),
      );
      expect(requests, 0);
      expect(checked.url, isNull);
      expect(checked.available, isFalse);
      expect(checked.serverVerified, isFalse);
    },
  );
  for (final type in ['movie', 'tv']) {
    for (final explicitKey in [false, true]) {
      test(
        'TMDB $type short source uses canonical identity explicit=$explicitKey',
        () async {
          const providerId = 535167;
          var calls = 0;
          final repository = ZelunaBackendPlaybackRepository(
            baseUrl: 'https://backend.example.com',
            client: MockClient((request) async {
              calls++;
              expect(
                request.url.path,
                '/api/v3/quick-playback/tmdb:$type:$providerId',
              );
              return _jsonResponse([
                {
                  'url': 'https://cdn.example/media.m3u8',
                  'status': 'server_verified',
                  'available': true,
                  'source': 'maccms:fixture',
                },
              ]);
            }),
          );
          final item = AnimeSubject.fromJson({
            ...subject.toJson(),
            'id': explicitKey ? -42 : providerId,
            'source': 'tmdb:$type',
            'stableKey': explicitKey ? 'tmdb:$type:$providerId' : null,
            'platform': type == 'movie' ? 'Movie' : 'TV',
            'categories': const [],
          });
          final lines = await repository.linesForEpisode(item, episode);
          expect(calls, 1);
          expect(lines.single.available, isTrue);
        },
      );
    }
  }

  test('partial stale routes still require a device check', () async {
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: MockClient(
        (_) async => _jsonResponse([
          for (final flag in [true, false])
            {
              'url': 'https://cdn.example/$flag.m3u8',
              'source': 'maccms:cached',
              'available': true,
              'status': 'server_verified',
              'discovery_pending': true,
              if (flag) 'stale': true else 'cache_state': 'stale',
            },
        ]),
      ),
    );
    final lines = await repository.linesForEpisodeMode(
      subject,
      episode,
      expandAll: true,
    );
    expect(lines, hasLength(2));
    for (final line in lines) {
      expect(line.cacheState, 'partial');
      expect(line.requiresClientProbe, isTrue);
      expect(line.clientVerified, isFalse);
    }
  });

  test(
    'partial full response retains routes and explicit non-final cache state',
    () async {
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: MockClient(
          (_) async => _jsonResponse([
            {
              'url': 'https://cdn.example/quick.m3u8',
              'source': 'maccms:iKun',
              'available': true,
              'status': 'server_verified',
              'discovery_pending': true,
              'cache_state': 'fresh',
            },
            {
              'url': '',
              'source': 'maccms:pending',
              'available': false,
              'diagnostic_status': 'not_queried',
              'discovery_pending': true,
              'message': '完整检索仍在后台进行',
            },
          ]),
        ),
      );
      final lines = await repository.linesForEpisodeMode(
        subject,
        episode,
        expandAll: true,
      );
      expect(lines, hasLength(2));
      expect(lines.first.available, isTrue);
      expect(lines.every((line) => line.cacheState == 'partial'), isTrue);
      expect(lines.last.available, isFalse);
      expect(lines.last.message, contains('后台'));
    },
  );

  test(
    'full AniCh inventory preserves all 58 distinct routes before probing',
    () async {
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: MockClient((request) async {
          expect(request.url.path, '/api/v3/playback/bangumi:1');
          return _jsonResponse(
            List.generate(
              58,
              (i) => {
                'url': 'https://cdn.example.com/route-$i/index.m3u8',
                'title': '第1集',
                'source': 'route-$i',
                'provider_id': 'route-$i',
                'provider_name': 'route-$i',
                'tag': 'route-$i',
                'quality': '1080P',
                'format': 'hls',
                'available': false,
                'status': 'client_probe_required',
              },
            ),
          );
        }),
      );
      final lines = await repository.linesForEpisodeMode(
        subject,
        episode,
        expandAll: true,
      );
      expect(lines, hasLength(58));
      expect(lines.map((l) => l.id).toSet(), hasLength(58));
      expect(lines.every((l) => l.requiresClientProbe), isTrue);
    },
  );

  test(
    'unavailable inventory keeps all 58 routes without authorizing playback',
    () async {
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: MockClient(
          (request) async => _jsonResponse(
            List.generate(
              58,
              (i) => {
                'url': 'https://cdn.example.com/opaque-$i',
                'title': 'Route $i',
                'source': 'route-$i',
                'provider_id': 'route-$i',
                'provider_name': 'route-$i',
                'format': 'auto',
                'available': i < 10,
                'status': i < 10 ? 'server_verified' : 'unavailable',
                'inventory_only': i >= 10,
              },
            ),
          ),
        ),
      );
      final lines = await repository.linesForEpisodeMode(
        subject,
        episode,
        expandAll: true,
      );
      expect(lines, hasLength(58));
      expect(lines.map((line) => line.id).toSet(), hasLength(58));
      expect(lines.where((line) => line.available), hasLength(10));
      expect(lines.where((line) => line.requiresClientProbe), isEmpty);
      expect(lines.where((line) => line.serverVerified), hasLength(10));
    },
  );

  test('服务端媒体元数据兼容snake/camel并且缺测保持未知', () async {
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: MockClient(
        (_) async => _jsonResponse([
          {
            'url': 'https://cdn.example/known.mp4',
            'source': 'crawler:fixture',
            'size_bytes': 104857600,
            'size_estimated': false,
            'video_width': 1920,
            'video_height': 1080,
            'bitrate': 4000000,
            'codecs': 'avc1.640028, mp4a.40.2',
            'is_live': false,
            'adaptive': true,
            'startup_latency_ms': 125,
          },
          {
            'url': 'https://cdn.example/legacy.mp4',
            'source': 'crawler:fixture',
            'sizeBytes': '209715200',
            'sizeEstimated': 'true',
            'videoWidth': 1280.0,
            'height': '720',
            'bitrate_bps': '2000000',
            'codecs': ['avc1.4d401f', 'mp4a.40.2'],
            'isLive': 'true',
            'adaptive': 'false',
          },
          {
            'url': 'https://cdn.example/unmeasured.m3u8',
            'source': 'crawler:fixture',
          },
        ]),
      ),
    );
    addTearDown(repository.dispose);
    final lines = await repository.linesForEpisode(subject, episode);
    expect(lines, hasLength(3));
    expect(lines[0].sizeBytes, 104857600);
    expect(lines[0].sizeEstimated, isFalse);
    expect(lines[0].videoWidth, 1920);
    expect(lines[0].videoHeight, 1080);
    expect(lines[0].bitrate, 4000000);
    expect(lines[0].codecs, 'avc1.640028, mp4a.40.2');
    expect(lines[0].adaptive, isTrue);
    expect(lines[0].isLive, isFalse);
    expect(lines[0].latency, const Duration(milliseconds: 125));
    expect(lines[1].sizeBytes, 209715200);
    expect(lines[1].sizeEstimated, isTrue);
    expect(lines[1].videoWidth, 1280);
    expect(lines[1].videoHeight, 720);
    expect(lines[1].bitrate, 2000000);
    expect(lines[1].codecs, 'avc1.4d401f, mp4a.40.2');
    expect(lines[1].isLive, isTrue);
    expect(lines[1].adaptive, isFalse);
    expect(lines[2].sizeBytes, isNull);
    expect(lines[2].videoWidth, isNull);
    expect(lines[2].videoHeight, isNull);
    expect(lines[2].bitrate, isNull);
    expect(lines[2].codecs, isNull);
    expect(lines[2].latency, isNull);
  });

  test('媒体整数边界不截断负数分数布尔和超JSON精度数值', () async {
    final invalid = <Object?>[
      -1,
      -0.1,
      '-1',
      true,
      1.5,
      '1.5',
      'NaN',
      'Infinity',
      '9007199254740992',
      9007199254740992,
      {},
      [],
    ];
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: MockClient(
        (_) async => _jsonResponse([
          for (final value in [...invalid, 0, '0', 9007199254740991])
            {
              'url': 'https://cdn.example/${invalid.indexOf(value)}.mp4',
              'source': 'crawler:fixture',
              'size_bytes': value,
              'size_estimated': true,
              'video_width': value,
              'video_height': value,
              'bitrate': value,
              'startup_latency_ms': value,
              'source_latency_ms': value,
              'codecs': {'value': 'not-a-codec'},
            },
        ]),
      ),
    );
    addTearDown(repository.dispose);
    final lines = await repository.linesForEpisode(subject, episode);
    expect(lines, hasLength(invalid.length + 3));
    for (final line in lines.take(invalid.length)) {
      expect(line.sizeBytes, isNull);
      expect(line.sizeEstimated, isFalse);
      expect(line.videoWidth, isNull);
      expect(line.videoHeight, isNull);
      expect(line.bitrate, isNull);
      expect(line.codecs, isNull);
      expect(line.latency, isNull);
    }
    for (final line in lines.skip(invalid.length).take(2)) {
      expect(line.sizeBytes, 0);
      expect(line.videoWidth, 0);
      expect(line.videoHeight, 0);
      expect(line.bitrate, 0);
      expect(line.latency, isNull);
    }
    expect(lines.last.sizeBytes, 9007199254740991);
  });

  test('聚合后端会保留同一作品的不同站点线路', () async {
    String? requestedStableId;
    final client = MockClient((request) async {
      if (request.url.pathSegments.take(3).join('/') ==
          'api/v3/quick-playback') {
        requestedStableId = request.url.pathSegments.last;
        expect(request.url.queryParameters['title'], subject.title);
        return _jsonResponse([
          {
            'url': 'https://cdn.example.com/ikun/index.m3u8',
            'title': '线路1',
            'quality': '1080P',
            'format': 'hls',
            'source': 'maccms:iKun',
            'headers': {'Referer': 'https://player.example.com/'},
            'cached': true,
            'cache_state': 'fresh',
            'source_latency_ms': 420,
            'startup_profile': 'hls',
            'startup_latency_ms': 180,
          },
          {
            'url': 'https://cdn.example.com/modu/index.m3u8',
            'title': '线路2',
            'quality': '1080P',
            'format': 'hls',
            'source': 'maccms:魔都',
            'headers': const <String, String>{},
            'cached': false,
          },
          {
            'url': '',
            'title': '如意',
            'source': 'maccms:如意',
            'available': false,
            'status': 'not_found',
            'message': '当前站点没有匹配到这部作品',
          },
        ]);
      }
      return http.Response('not found', 404);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com/',
      client: client,
    );
    expect(repository.requestTimeout, const Duration(seconds: 18));

    final lines = await repository.linesForEpisode(subject, episode);

    expect(requestedStableId, 'bangumi:1');
    expect(lines, hasLength(3));
    expect(
      lines.map((line) => line.providerName),
      containsAll(['在线服务 · iKun', '在线服务 · 魔都']),
    );
    expect(lines, everyElement(isA<PlaybackLine>()));
    expect(lines.where((line) => line.available), hasLength(2));
    expect(
      lines,
      everyElement(predicate<PlaybackLine>((line) => !line.publicHttpOnly)),
    );
    expect(lines.first.headers['Referer'], 'https://player.example.com/');
    expect(lines.first.message, '来自在线服务（已缓存）');
    expect(lines.first.cacheState, 'fresh');
    expect(lines.first.startupProfile, PlaybackStartupProfile.hls);
    expect(lines.first.latency, const Duration(milliseconds: 180));
    expect(lines[1].startupProfile, PlaybackStartupProfile.unknown);
    expect(lines.last.available, isFalse);
    expect(lines.last.url, isNull);
    expect(lines.last.message, '当前站点没有匹配到这部作品');
  });

  test('聚合后端会保留请求级来源诊断字段', () async {
    final client = MockClient((request) async {
      expect(request.url.pathSegments.take(3).join('/'), 'api/v3/playback');
      return _jsonResponse([
        {
          'url': '',
          'title': '超时源',
          'source': 'maccms:超时源',
          'provider_id': 'aggregate.maccms',
          'source_name': '超时源',
          'available': false,
          'status': 'search_timeout',
          'diagnostic_status': 'search_timeout',
          'queried': true,
          'aliases_attempted': 2,
          'search_hit_count': 0,
          'best_match_score': null,
          'matched': false,
          'episode_found': null,
          'elapsed_ms': 950,
          'message': '来源搜索超时',
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisodeMode(
      subject,
      episode,
      expandAll: true,
    );

    expect(lines, hasLength(1));
    expect(lines.single.providerId, 'aggregate.maccms');
    expect(lines.single.sourceName, '超时源');
    expect(lines.single.diagnosticStatus, 'search_timeout');
    expect(lines.single.queried, isTrue);
    expect(lines.single.aliasesAttempted, 2);
    expect(lines.single.searchHitCount, 0);
    expect(lines.single.bestMatchScore, isNull);
    expect(lines.single.matched, isFalse);
    expect(lines.single.episodeFound, isNull);
    expect(lines.single.discoveryElapsed, const Duration(milliseconds: 950));
    expect(lines.single.message, '来源搜索超时');
  });

  test('完整查线使用兼容接口，过期前的旧缓存会明确提示后台更新', () async {
    final client = MockClient((request) async {
      expect(request.url.pathSegments.take(3).join('/'), 'api/v3/playback');
      return _jsonResponse([
        {
          'url': 'https://cdn.example.com/stale/index.m3u8',
          'source': 'maccms:iKun',
          'available': true,
          'status': 'server_verified',
          'cached': true,
          'stale': true,
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisodeMode(
      subject,
      episode,
      expandAll: true,
    );

    expect(lines.single.available, isTrue);
    expect(lines.single.message, '来自可用缓存，正在后台更新线路');
    expect(lines.single.cacheState, 'stale');
  });

  test('旧服务没有快速接口时会回退完整播放接口', () async {
    final paths = <String>[];
    final client = MockClient((request) async {
      final path = request.url.pathSegments.take(3).join('/');
      paths.add(path);
      if (path == 'api/v3/quick-playback') {
        return http.Response('not found', 404);
      }
      expect(path, 'api/v3/playback');
      return _jsonResponse([
        {
          'url': 'https://cdn.example.com/fallback/index.m3u8',
          'source': 'maccms:iKun',
          'available': true,
          'status': 'server_verified',
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisode(subject, episode);

    expect(lines.single.available, isTrue);
    expect(paths, ['api/v3/quick-playback', 'api/v3/playback']);
  });

  test('后端线路不会被 Clash Fake-IP 的 drpy 防护误杀', () async {
    final backendClient = MockClient((request) async {
      return _jsonResponse([
        {
          'url': 'http://198.18.0.8/video.mp4',
          'title': 'Fake-IP CDN',
          'format': 'mp4',
          'source': 'maccms:iKun',
        },
      ]);
    });
    final mediaClient = MockClient((request) async {
      expect(request.url.host, '198.18.0.8');
      return http.Response.bytes(
        <int>[0, 0, 0, 24, ...ascii.encode('ftyp'), ...List<int>.filled(16, 0)],
        206,
        headers: const {'content-type': 'video/mp4'},
      );
    });
    addTearDown(backendClient.close);
    addTearDown(mediaClient.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: backendClient,
    );

    final lines = await repository.linesForEpisode(subject, episode);
    final verified = await RulePlaybackResolver(
      client: mediaClient,
    ).verifyPlaybackLine(line: lines.single, enrichMetadata: false);

    expect(lines.single.publicHttpOnly, isFalse);
    expect(verified.available, isTrue);
  });

  test('服务器受限线路会在客户端完成清单和首段验证', () async {
    final expiresAt =
        DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
        1000;
    final backendClient = MockClient((request) async {
      return _jsonResponse([
        {
          'url': 'https://1.1.1.1/index.m3u8',
          'title': '客户端候选',
          'format': 'hls',
          'source': 'crawler:dm706',
          'headers': {'Referer': 'https://source.example/watch/1'},
          'available': false,
          'status': 'client_probe_required',
          'source_name': 'dm706',
          'diagnostic_status': 'client_probe_required',
          'queried': true,
          'aliases_attempted': 1,
          'search_hit_count': 2,
          'best_match_score': 108,
          'matched': true,
          'episode_found': true,
          'elapsed_ms': 410,
          'cache_state': 'cold',
          'error_category': 'server_blocked_client_candidate',
          'source_latency_ms': 730,
          'expires_at': expiresAt,
        },
      ]);
    });
    final mediaClient = MockClient((request) async {
      expect(request.headers['Referer'], 'https://source.example/watch/1');
      if (request.url.path.endsWith('index.m3u8')) {
        return http.Response(
          '#EXTM3U\n#EXTINF:4,\nsegment.ts\n',
          200,
          headers: const {'content-type': 'application/vnd.apple.mpegurl'},
        );
      }
      expect(request.url.path, '/segment.ts');
      final transportStream = List<int>.filled(188 * 2, 0);
      transportStream[0] = 0x47;
      transportStream[188] = 0x47;
      return http.Response.bytes(
        transportStream,
        206,
        headers: const {'content-type': 'video/mp2t'},
      );
    });
    addTearDown(backendClient.close);
    addTearDown(mediaClient.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: backendClient,
    );

    final candidate = (await repository.linesForEpisode(
      subject,
      episode,
    )).single;
    expect(candidate.available, isFalse);
    expect(candidate.serverVerified, isFalse);
    expect(candidate.requiresClientProbe, isTrue);
    expect(candidate.publicHttpOnly, isTrue);
    expect(candidate.cacheState, 'cold');
    expect(candidate.sourceErrorCategory, 'server_blocked_client_candidate');
    expect(candidate.latency, const Duration(milliseconds: 730));
    expect(candidate.expiresAt, isNotNull);

    final verified = await RulePlaybackResolver(
      client: mediaClient,
    ).verifyPlaybackLine(line: candidate, enrichMetadata: false);

    expect(verified.available, isTrue);
    expect(verified.clientVerified, isTrue);
    expect(verified.requiresClientProbe, isFalse);
    expect(verified.serverVerified, isFalse);
    expect(verified.cacheState, 'cold');
    expect(verified.sourceErrorCategory, 'server_blocked_client_candidate');
    expect(verified.sourceName, 'dm706');
    expect(
      verified.diagnosticStatus,
      PlaybackDiscoveryStatus.clientProbeRequired,
    );
    expect(verified.queried, isTrue);
    expect(verified.aliasesAttempted, 1);
    expect(verified.searchHitCount, 2);
    expect(verified.bestMatchScore, 108);
    expect(verified.matched, isTrue);
    expect(verified.episodeFound, isTrue);
    expect(verified.discoveryElapsed, const Duration(milliseconds: 410));
  });

  test('客户端拒绝后端误返回的 HTML 和 embed 播放页', () async {
    final client = MockClient((request) async {
      return _jsonResponse([
        {
          'url': 'https://source.example/player.html?url=video',
          'format': 'hls',
          'source': 'maccms:错误页',
          'status': 'server_verified',
        },
        {
          'url': 'https://source.example/embed/123',
          'format': 'hls',
          'source': 'maccms:嵌入页',
          'available': false,
          'status': 'client_probe_required',
        },
        {
          'url': 'https://cdn.example/media/opaque-token',
          'format': 'auto',
          'source': 'maccms:无扩展直链',
          'status': 'server_verified',
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisode(subject, episode);

    expect(lines, hasLength(1));
    expect(lines.single.url, 'https://cdn.example/media/opaque-token');
    expect(lines.single.serverVerified, isTrue);
  });

  test(
    'public anime mirrors retain the displayed tag and prefer a domestic CDN',
    () async {
      // The deployed API scrubs crawler names. Distinct mirror tags can be
      // served from a single host, even on the very same episode.
      final client = MockClient(
        (request) async => _jsonResponse([
          for (final (tag, group, host, ms) in [
            ('普通', '其他', 'a.byteimg.com', 15),
            ('源C', '聚合线路', 'a.byteimg.com', 94),
            ('源D', '聚合线路', 'a.byteimg.com', 107),
            ('源E', '聚合线路', 'a.byteimg.com.invalid', 7),
          ])
            {
              'source': tag,
              'tag': tag,
              'catalog_source': group,
              'provider_id': tag,
              'provider_name': tag,
              'url': 'https://$host/${Uri.encodeComponent(tag)}.mp4',
              'source_latency_ms': ms,
              'format': 'mp4',
              'status': 'server_verified',
            },
        ]),
      );
      addTearDown(client.close);
      final ranker = LocalRouteRanker.instance..resetForTesting();
      addTearDown(ranker.resetForTesting);
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: client,
      );
      final lines = await repository.linesForEpisode(subject, episode);
      expect(lines.map((l) => l.providerId), ['普通', '源C', '源D', '源E']);
      expect(lines.map(playbackLineProviderLabel), ['普通', '源C', '源D', '源E']);
      expect(lines.map((line) => line.animeMirror), [false, true, true, true]);
      expect(LocalRouteRanker.domesticCdnFamily(lines.last), isNull);
      final player = PlaybackLineController();
      addTearDown(player.dispose);
      expect(rankPlaybackLinesForStartup(lines).first.providerId, '源C');
      expect(player.preferredPlayableLine(lines)?.providerId, '源C');
      // Remembering an automatic fallback after a temporary outage must
      // not demote the recovered primary on the next episode.
      player.preferredProviderId = '普通';
      expect(player.preferredPlayableLine(lines)?.providerId, '源C');
      expect(player.preferredPlayableLine([lines.first])?.providerId, '普通');
      player.preferredProviderId = null;
      ranker.markLineAsAd(lines[1]);
      expect(ranker.isAdDemoted(lines[2]), isFalse);
      expect(player.preferredPlayableLine(lines)?.providerId, '源D');
      ranker.markLineAsAd(lines[2]);
      expect(player.preferredPlayableLine(lines)?.providerId, '普通');
    },
  );

  test(
    'legacy mirror metadata preserves custom route tags and identity',
    () async {
      final client = MockClient(
        (request) async => _jsonResponse([
          for (final (tag, provider, source) in [
            ('源A', 'AniCh', '聚合线路'),
            ('源B-3', 'AniCh · hb-10', '聚合线路 · hb-10'),
            ('源C', '源C', '站点旧名'),
            ('源D-12', '聚合线路', 'AniCh'),
          ])
            {
              'source': 'crawler.anich',
              'tag': tag,
              'source_name': source,
              'provider_id': 'site-$tag',
              'provider_name': provider,
              'line_id': 'id-$tag',
              'url': 'https://a.byteimg.com/${Uri.encodeComponent(tag)}.mp4',
              'format': 'mp4',
              'status': 'server_verified',
            },
        ]),
      );
      addTearDown(client.close);
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: client,
      );
      final lines = await repository.linesForEpisode(subject, episode);
      const tags = ['源A', '源B-3', '源C', '源D-12'];
      expect(lines.map(playbackLineProviderLabel), tags);
      expect(lines.map((l) => l.id), tags.map((t) => 'id-$t'));
      expect(lines.map((l) => l.providerId), tags.map((t) => 'site-$t'));
      expect(lines.first.sourceName, '聚合线路');
    },
  );

  for (final type in ['tv', 'movie']) {
    for (final expanded in [false, true]) {
      test(
        'exclude anime mirrors from $type (expanded=$expanded) including legacy caches',
        () async {
          final client = MockClient(
            (request) async => _jsonResponse([
              for (final (id, family) in [
                ('源A-3', '聚合线路'),
                ('源B', 'crawler.anich'),
                ('crawler:anich:源C', ''),
                ('源D', 'anich'),
                ('普通', '其他'),
              ])
                {
                  'provider_id': id,
                  'catalog_source': family,
                  'provider_name': id,
                  'url': 'https://a.byteimg.com/${Uri.encodeComponent(id)}.mp4',
                  'format': 'mp4',
                  'status': 'server_verified',
                  'cached': true,
                },
            ]),
          );
          addTearDown(client.close);
          final repository = ZelunaBackendPlaybackRepository(
            baseUrl: 'https://backend.example.com',
            client: client,
          );
          final lines = await repository.linesForEpisodeMode(
            subject.copyWith(source: 'tmdb:$type:1', categories: const []),
            episode,
            expandAll: expanded,
          );
          expect(lines.map(playbackLineProviderLabel), ['普通']);
        },
      );
    }
  }

  for (final (source, platform, genres, expected) in [
    ('bangumi', '剧场版', ['国产', '动画电影'], true),
    ('bangumi', '劇場版', <String>[], true),
    ('tmdb:movie:1', '电影', ['动画'], true),
    ('tmdb:movie:1', '电影', ['Animation'], true),
    ('tmdb:movie:1', '电影', ['动画电影'], true),
    ('tmdb:movie:1', '电影', ['16'], true),
    ('tmdb:movie:1', '电影', ['剧情', '动漫改编'], false),
    ('tmdb:movie:1', '电影', ['日本电影'], false),
    ('tmdb:movie:1', '电影', ['华语电影'], false),
    ('tmdb:movie:1', '电影', <String>[], false),
    ('tmdb:tv:1', 'TV', ['国漫'], true),
    ('tmdb:tv:1', 'TV', ['日漫'], true),
    ('tmdb:tv:1', 'TV', ['真人版'], false),
  ]) {
    test(
      'animation source eligibility $source / $platform / $genres',
      () async {
        final queries = <Map<String, String>>[];
        final repository = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example.com',
          client: MockClient((request) async {
            queries.add(request.url.queryParameters);
            return _jsonResponse([
              for (final id in ['源A-3', '独立来源'])
                {
                  'provider_id': id,
                  'catalog_source': id == '独立来源' ? id : '聚合线路',
                  'provider_name': id,
                  'tag': id,
                  'url': 'https://a.byteimg.com/${Uri.encodeComponent(id)}.mp4',
                  'format': 'mp4',
                  'status': 'server_verified',
                  'cached': true,
                },
            ]);
          }),
        );
        addTearDown(repository.dispose);
        final item = AnimeSubject.fromJson({
          ...subject.toJson(),
          'source': source,
          'platform': platform,
          'stableKey': null,
          'title': '动画电影同名作品',
          'categories': [
            for (final genre in genres) {'name': genre},
          ],
        });
        for (final expanded in [false, true]) {
          final lines = await repository.linesForEpisodeMode(
            item,
            episode,
            expandAll: expanded,
            progress: expanded ? PlaybackScanProgress.early() : null,
          );
          expect(
            queries.last['content_type'],
            platform != 'TV'
                ? 'movie'
                : expected
                ? 'anime'
                : 'tv',
          );
          expect(
            queries.last['early_probe'],
            expanded && expected ? '1' : null,
          );
          expect(
            lines.map(playbackLineProviderLabel),
            unorderedEquals([if (expected) '源A-3', '独立来源']),
          );
          for (final line in lines) {
            final mirror = expected && line.providerId == '源A-3';
            expect(line.animePlaybackMirror, mirror);
            expect(line.animeFeatureMirror, mirror && platform != 'TV');
            expect(line.animeEpisodeMirror, mirror && platform == 'TV');
            expect(line.episodeId, episode.id);
          }
        }
      },
    );
  }

  test('兼容 AniCh 风格包装响应并保留 tag、score 与源站地址', () async {
    final encoded = base64Encode(
      utf8.encode('https://media.example/movie.m3u8'),
    );
    final wrapped = '${encoded.substring(0, 3)}0${encoded.substring(3)}';
    final client = MockClient((request) async {
      return _jsonResponse({
        'schema_version': 1,
        'content_type': 'movie',
        'lines': [
          {
            'url': wrapped,
            'tag': 'fc',
            'score': 5,
            'source_name': '樱花线路',
            'source_host': 'm3u8.example',
            'source_address': 'https://origin.example/movie.m3u8',
            'provider_id': 'fc',
            'line_id': 'fc-movie-1',
            'format': 'hls',
            'status': 'server_verified',
          },
        ],
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisode(
      subject.copyWith(source: 'tmdb:movie:1'),
      episode,
    );

    expect(lines, hasLength(1));
    expect(lines.single.providerId, 'fc');
    expect(lines.single.sourceName, '樱花线路');
    expect(lines.single.url, 'https://media.example/movie.m3u8');
    expect(lines.single.message, '在线服务已确认可播');
  });
  test('不受支持的旧来源不会再触发后端或本地规则查源', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      return _jsonResponse(const []);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example.com',
      client: client,
    );

    final lines = await repository.linesForEpisode(
      const AnimeSubject(
        id: 1,
        title: '旧来源',
        originalTitle: '',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2024',
        platform: 'TV',
        language: '',
        region: '',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 1,
        source: 'anich',
      ),
      episode,
    );

    expect(lines, isEmpty);
    expect(requests, 0);
  });

  test('后端地址与开关会持久化且拒绝带账号或参数的地址', () {
    const settings = ExternalServiceSettings(
      playbackBackendEnabled: true,
      playbackBackendEndpoint: 'https://anime.example.com',
      playbackBackendSelfHosted: true,
    );
    final restored = ExternalServiceSettings.fromJson(settings.toJson());

    expect(restored.playbackBackendEnabled, isTrue);
    expect(restored.playbackBackendEndpoint, 'https://anime.example.com');
    expect(restored.playbackBackendSelfHosted, isTrue);
    expect(restored.allowInsecurePlaybackBackend, isFalse);
    final migratedLegacy = ExternalServiceSettings.fromJson({
      'playbackBackendEnabled': true,
      'playbackBackendEndpoint': 'https://legacy-self-hosted.example',
    });
    expect(migratedLegacy.playbackBackendSelfHosted, isTrue);
    expect(migratedLegacy.allowInsecurePlaybackBackend, isFalse);
    expect(
      ZelunaBackendPlaybackRepository.normalizeBaseUrl(
        'https://user:pass@example.com',
      ),
      isNull,
    );
    expect(
      ZelunaBackendPlaybackRepository.normalizeBaseUrl(
        'https://example.com?token=secret',
      ),
      isNull,
    );
    expect(
      ZelunaBackendPlaybackRepository.normalizeBaseUrl(
        'http://backend.example.com',
      ),
      isNull,
    );
    expect(
      ZelunaBackendPlaybackRepository.normalizeBaseUrl(
        'http://192.168.1.20:8080',
        service: NetworkServiceKind.selfHostedPlaybackBackend,
      ),
      isNull,
    );
    expect(
      ZelunaBackendPlaybackRepository.normalizeBaseUrl(
        'http://192.168.1.20:8080',
        service: NetworkServiceKind.selfHostedPlaybackBackend,
        allowInsecureSelfHosted: true,
      ),
      Uri.parse('http://192.168.1.20:8080'),
    );
    const insecureSettings = ExternalServiceSettings(
      playbackBackendEnabled: true,
      playbackBackendEndpoint: 'http://192.168.1.20:8080',
      playbackBackendSelfHosted: true,
      allowInsecurePlaybackBackend: true,
    );
    final restoredInsecure = ExternalServiceSettings.fromJson(
      insecureSettings.toJson(),
    );
    expect(restoredInsecure.playbackBackendSelfHosted, isTrue);
    expect(restoredInsecure.allowInsecurePlaybackBackend, isTrue);
  });
}

http.Response _jsonResponse(Object value) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(value)),
    200,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}
