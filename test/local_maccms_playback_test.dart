import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/data/local_maccms_playback.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart'
    show mergePlaybackLines;
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _id = 'registered:0123456789abcdef01234567';
const _source = PlaybackLine(
  id: 'source',
  episodeId: 101,
  providerId: 'maccms:test',
  providerName: '测试采集',
  sourceName: '测试采集',
  sourceInventoryId: _id,
  clientQuerySupported: true,
  title: '测试采集',
  quality: '',
  format: '',
);
const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '第1集',
  airdate: null,
  duration: '',
  description: '',
);
const _descriptor = {
  'inventory_source_id': _id,
  'protocol': 'maccms-json',
  'endpoint': 'https://source.example/api.php',
};
AnimeSubject _subject(String platform) => AnimeSubject(
  id: 1,
  title: '测试作品',
  originalTitle: 'Test Show',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2024',
  platform: platform,
  language: '',
  region: '',
  status: '',
  categories: const [],
  tags: const [],
  totalEpisodes: platform == '电影' ? 1 : 12,
  source: platform == '电影'
      ? 'tmdb:movie:1'
      : platform == '电视剧'
      ? 'tmdb:series:1'
      : 'bangumi',
);
Map<String, dynamic> _item(
  String type, {
  String title = '测试作品',
  String year = '2024',
  String? routes,
}) => {
  'vod_id': 1,
  'vod_name': title,
  'vod_year': year,
  'type_name': type,
  'vod_play_from': 'direct',
  'vod_play_url':
      routes ??
      r'第01集$https://cdn.example/one.mp4#第02集$https://cdn.example/two.mp4',
};
http.Response _json(List<Map<String, dynamic>> items) => http.Response(
  jsonEncode({'list': items}),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);
RulePlaybackResolver _verifier(
  List<Uri> requests, {
  bool valid = true,
  int fullSize = 412 * 1024 * 1024,
}) => RulePlaybackResolver(
  drpyRuntime: DrpyRuntime(
    addressLookup: (_) async => [InternetAddress('93.184.216.34')],
  ),
  drpyPublicClient: MockClient((request) async {
    requests.add(request.url);
    if (!valid) {
      return http.Response(
        '<html>captcha</html>',
        200,
        headers: {'content-type': 'text/html'},
      );
    }
    final bytes = List<int>.filled(8192, 0)
      ..setRange(0, 12, [0, 0, 0, 24, 102, 116, 121, 112, 105, 115, 111, 109]);
    return http.Response.bytes(
      bytes,
      206,
      headers: {
        'content-type': 'video/mp4',
        'content-range': 'bytes 0-8191/$fullSize',
      },
    );
  }),
);

void main() {
  group('registered source respects selected season and chapter', () {
    Future<void> check(
      List<String> labels, {
      String title = '测试作品 第一季',
      String original = 'Test Show',
      String? candidate,
      int? season,
      int number = 1,
      int? local,
      int? expected,
      bool detail = false,
      String? episodeTitle,
    }) async {
      final subject = AnimeSubject.fromJson({
        ..._subject('TV').toJson(),
        'title': title,
        'originalTitle': original,
      });
      final episode = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'number': number,
        'title': episodeTitle ?? '第${local ?? number}集',
        'seasonEpisodeNumber': local,
        'seasonNumber': season,
      });
      final probes = <Uri>[];
      final routes = [
        for (final (i, label) in labels.indexed)
          '$label\$https://cdn.example/slot-$i.mp4',
      ].join('#');
      final adapter = LocalMacCmsPlayback(
        client: MockClient(
          (r) async => _json([
            _item(
              '日本动漫',
              title: candidate ?? title,
              routes: detail && !r.url.queryParameters.containsKey('ids')
                  ? ''
                  : routes,
            ),
          ]),
        ),
        verifier: _verifier(probes),
      );
      final lines = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: subject,
        episode: episode,
      );
      expect(probes.map((p) => p.path).toSet(), {
        if (expected != null) '/slot-$expected.mp4',
      });
      expect(lines.single.episodeId, episode.id);
      expect(lines.single.available, expected != null);
      if (expected == null) {
        expect(
          lines.single.diagnosticStatus,
          anyOf(
            PlaybackDiscoveryStatus.searchMiss,
            PlaybackDiscoveryStatus.matchedNoEpisode,
          ),
        );
      }
    }

    test('single contradictory season never reaches the verifier', () async {
      await check(['S02E01']);
      await check(['第二季 第1集'], detail: true);
      await check(['S01E01'], title: '测试作品', original: 'Test Show S02');
    });
    test('selected episode disambiguates catalogue aliases', () async {
      const original = 'Test Show S02';
      await check(['第1集'], original: original, season: 2);
      await check(['第1集'], original: original, episodeTitle: 'S02E01');
      await check(
        ['第1集'],
        original: original,
        season: 2,
        candidate: original,
        expected: 0,
      );
    });
    test(
      'one exact chapter wins and adjacent chapters never substitute',
      () async {
        await check(['S02E01', 'S01E01'], expected: 1);
        await check(['S02E01', 'S01E02']);
        await check(['第1集'], expected: 0);
      },
    );
    test('unknown season is not silently treated as the first', () async {
      await check(['S02E01'], title: '测试作品', expected: 0);
      await check(['S01E01', 'S02E01'], title: '测试作品');
      await check(['S01E01', 'S02E01'], original: 'Test Show S02');
    });
    test(
      'season-qualified ordinals are local, bare ones may be global',
      () async {
        const title = '测试作品 第二季';
        await check(['S02E27'], title: title, number: 27, local: 2);
        await check(
          ['S02E27', 'S02E02'],
          title: title,
          number: 27,
          local: 2,
          expected: 1,
        );
        await check(
          ['第2集', '第27集'],
          title: title,
          number: 27,
          local: 2,
          expected: 1,
        );
      },
    );
  });

  test(
    'registered split catalog never opens local 13 as absolute 13',
    () async {
      final subject = AnimeSubject.fromJson({
        ..._subject('TV').toJson(),
        'title': '测试作品 第2部分',
        'totalEpisodes': 13,
      });
      for (final start in [1, 13]) {
        final probes = <Uri>[];
        final rows = [
          for (var i = 0; i < 13; i++)
            '第${i + start}集\$https://cdn.example.com/slot-$i.mp4',
        ];
        final adapter = LocalMacCmsPlayback(
          client: MockClient(
            (_) async => _json([
              _item('日本动漫', title: subject.title, routes: rows.join('#')),
            ]),
          ),
          verifier: _verifier(probes, fullSize: 412 * 1024 * 1024),
        );
        final result = await adapter.lookup(
          descriptor: _descriptor,
          source: _source,
          subject: subject,
          episode: AnimeEpisode.fromJson({
            ..._episode.toJson(),
            'number': 13,
            'seasonEpisodeNumber': 1,
          }),
        );
        expect(probes.map((p) => p.path).toSet(), {'/slot-0.mp4'});
        expect(result.any((line) => line.available), isTrue);
      }
    },
  );

  for (final (bytes, playable) in [
    (614400, false),
    (412 * 1024 * 1024, true),
  ]) {
    test(
      'registered sequel uses relative episode and probes complete file length $bytes',
      () async {
        final probes = <Uri>[];
        final adapter = LocalMacCmsPlayback(
          client: MockClient((_) async => _json([_item('日本动漫')])),
          verifier: _verifier(probes, fullSize: bytes),
        );
        final sequel = AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'number': 27,
          'seasonEpisodeNumber': 2,
        });
        final result = await adapter.lookup(
          descriptor: _descriptor,
          source: _source,
          subject: _subject('TV'),
          episode: sequel,
        );
        expect(probes, isNotEmpty);
        expect(probes.every((uri) => uri.path == '/two.mp4'), isTrue);
        expect(result.any((l) => l.available), playable);
        if (!playable) expect(result.where((l) => l.url != null), isEmpty);
      },
    );
  }
  test(
    'backend routes sharing labels and URLs retain registered identities',
    () async {
      final repository = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode([
              for (final id in [_id, 'registered:111111111111111111111111'])
                {
                  'inventory_source_id': id,
                  'provider_id': 'shared',
                  'line_id': 'shared-line',
                  'source': 'maccms:shared',
                  'url': 'https://cdn.example/shared.mp4',
                  'available': false,
                  'status': 'client_probe_required',
                },
            ]),
            200,
          ),
        ),
      );
      final result = await repository.linesForEpisodeMode(
        _subject('TV'),
        _episode,
        expandAll: true,
      );
      expect(result, hasLength(2));
      expect(result.map((l) => l.id).toSet(), hasLength(2));
      expect(mergePlaybackLines(result), hasLength(2));
    },
  );

  test('same media in different registered routes is never hidden', () {
    PlaybackLine route(String id, String inventoryId) => PlaybackLine(
      id: id,
      episodeId: 101,
      providerId: 'shared',
      providerName: '共享媒体',
      title: id,
      quality: '',
      format: 'mp4',
      url: 'https://cdn.example/shared.mp4',
      sourceInventoryId: inventoryId,
    );
    final lines = [
      route('a', _id),
      route('b', _id),
      route('c', 'registered:111111111111111111111111'),
    ];
    expect(mergePlaybackLines(lines), hasLength(3));
    expect(mergePlaybackLines([...lines, ...lines]), hasLength(3));
  });

  test('single-source total deadline stops later probing', () async {
    final response = Completer<http.Response>();
    final probes = <Uri>[];
    final adapter = LocalMacCmsPlayback(
      client: MockClient((_) => response.future),
      verifier: _verifier(probes),
      lookupBudget: const Duration(milliseconds: 15),
    );
    final result = await adapter.lookup(
      descriptor: _descriptor,
      source: _source,
      subject: _subject('电视剧'),
      episode: _episode,
    );
    expect(
      result.single.diagnosticStatus,
      PlaybackDiscoveryStatus.searchTimeout,
    );
    response.complete(_json([_item('国产剧')]));
    await Future<void>.delayed(Duration.zero);
    expect(probes, isEmpty);
  });
  for (final pair in [
    ('TV', '日本动漫'),
    ('电视剧', '国产剧'),
    ('电影', '动作片'),
    ('电影', '动画电影'),
  ]) {
    test('device search and real media probe: ${pair.$1}/${pair.$2}', () async {
      final requests = <Uri>[];
      final probes = <Uri>[];
      final adapter = LocalMacCmsPlayback(
        client: MockClient((r) async {
          requests.add(r.url);
          return _json([
            _item(
              pair.$2,
              routes: pair.$1 == '电影'
                  ? r'正片$https://cdn.example/movie.mp4'
                  : null,
            ),
          ]);
        }),
        verifier: _verifier(probes),
      );
      final result = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: _subject(pair.$1),
        episode: _episode,
      );
      expect(requests, hasLength(1));
      expect(requests.single.host, 'source.example');
      expect(requests.single.queryParameters['wd'], '测试作品');
      expect(probes, isNotEmpty);
      expect(probes.every((p) => p.host == 'cdn.example'), isTrue);
      expect(result, hasLength(1));
      expect(result.single.available, isTrue);
      expect(result.single.clientVerified, isTrue);
      expect(result.single.requiresClientProbe, isFalse);
      expect(result.single.queryLocation, 'local');
      expect(result.single.sourceInventoryId, _id);
    });
  }
  for (final bad in [
    _item('国产剧', title: '另一部作品'),
    _item('国产剧', year: '2023'),
    _item('动作片'),
    _item('日本动漫'),
  ]) {
    test('no wrong-work/category/year probe: $bad', () async {
      final probes = <Uri>[];
      final adapter = LocalMacCmsPlayback(
        client: MockClient((_) async => _json([bad])),
        verifier: _verifier(probes),
      );
      final result = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: _subject('电视剧'),
        episode: _episode,
      );
      expect(
        result.single.diagnosticStatus,
        PlaybackDiscoveryStatus.searchMiss,
      );
      expect(result.single.available, isFalse);
      expect(probes, isEmpty);
    });
  }
  test('candidate and HTML 200 are not playback success', () async {
    final adapter = LocalMacCmsPlayback(
      client: MockClient((_) async => _json([_item('国产剧')])),
      verifier: _verifier([], valid: false),
    );
    final result = await adapter.lookup(
      descriptor: _descriptor,
      source: _source,
      subject: _subject('电视剧'),
      episode: _episode,
    );
    expect(result.single.available, isFalse);
    expect(
      result.single.diagnosticStatus,
      PlaybackDiscoveryStatus.routeUnavailable,
    );
    expect(result.single.queryLocation, 'local');
  });
  for (final status in [200, 302, 403, 429]) {
    test('invalid response $status stays local and unavailable', () async {
      var count = 0;
      final adapter = LocalMacCmsPlayback(
        client: MockClient((_) async {
          count++;
          return http.Response(
            '<html>blocked</html>',
            status,
            headers: {'location': 'https://other.example/api'},
          );
        }),
      );
      final result = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: _subject('TV'),
        episode: _episode,
      );
      expect(count, 1);
      expect(result.single.available, isFalse);
      expect(
        result.single.diagnosticStatus,
        PlaybackDiscoveryStatus.searchError,
      );
    });
  }
  for (final endpoint in [
    'http://source.example/api',
    'https://127.0.0.1/api',
    'https://10.0.0.1/api',
    'https://user:fixture@source.example/api',
    'https://source.example:8443/api',
    'https://source.example/api?token=fixture',
    'https://source.example/api#x',
  ]) {
    test('unsafe descriptor rejected before request: $endpoint', () async {
      var count = 0;
      final adapter = LocalMacCmsPlayback(
        client: MockClient((_) async {
          count++;
          return _json([]);
        }),
      );
      await expectLater(
        adapter.lookup(
          descriptor: {..._descriptor, 'endpoint': endpoint},
          source: _source,
          subject: _subject('TV'),
          episode: _episode,
        ),
        throwsStateError,
      );
      expect(count, 0);
    });
  }
  test('private media is not probed', () async {
    final probes = <Uri>[];
    final adapter = LocalMacCmsPlayback(
      client: MockClient(
        (_) async =>
            _json([_item('国产剧', routes: r'第1集$http://127.0.0.1/one.mp4')]),
      ),
      verifier: _verifier(probes),
    );
    final result = await adapter.lookup(
      descriptor: _descriptor,
      source: _source,
      subject: _subject('电视剧'),
      episode: _episode,
    );
    expect(result.single.available, isFalse);
    expect(probes, isEmpty);
  });
  test(
    'MacCMS skips a namesake and retains a matching Japanese drama',
    () async {
      final probes = <Uri>[];
      final adapter = LocalMacCmsPlayback(
        client: MockClient(
          (_) async => _json([
            _item('短剧'),
            _item('国产剧'),
            _item('日剧', routes: r'第01集$https://cdn.example/full.mp4'),
          ]),
        ),
        verifier: _verifier(probes),
      );
      final subject = AnimeSubject.fromJson({
        ..._subject('电视剧').toJson(),
        'region': 'JP',
      });
      final result = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: subject,
        episode: AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'duration': '45',
          'stableKey': 'v1|tmdb:tv:1|episode:1',
        }),
      );
      expect(result.single.available, isTrue);
      expect(probes.map((u) => u.path).toSet(), {'/full.mp4'});
    },
  );

  test(
    'MacCMS detail cannot replace the selected ID with a same-title entry',
    () async {
      final probes = <Uri>[];
      final adapter = LocalMacCmsPlayback(
        client: MockClient(
          (r) async => _json(
            r.url.queryParameters.containsKey('ids')
                ? [
                    {..._item('日剧'), 'vod_id': 2},
                  ]
                : [_item('日剧', routes: '')],
          ),
        ),
        verifier: _verifier(probes),
      );
      final result = await adapter.lookup(
        descriptor: _descriptor,
        source: _source,
        subject: _subject('电视剧'),
        episode: _episode,
      );
      expect(result.single.available, isFalse);
      expect(probes, isEmpty);
    },
  );

  test('detail-only result uses selected endpoint and exact episode', () async {
    final requests = <Uri>[];
    final probes = <Uri>[];
    final adapter = LocalMacCmsPlayback(
      client: MockClient((r) async {
        requests.add(r.url);
        return _json([
          _item(
            '国产剧',
            routes: r.url.queryParameters.containsKey('ids')
                ? r'第02集$https://cdn.example/two.mp4'
                : '',
          ),
        ]);
      }),
      verifier: _verifier(probes),
    );
    final result = await adapter.lookup(
      descriptor: _descriptor,
      source: _source,
      subject: _subject('电视剧'),
      episode: _episode,
    );
    expect(requests, hasLength(2));
    expect(requests.last.queryParameters['ids'], '1');
    expect(
      result.single.diagnosticStatus,
      PlaybackDiscoveryStatus.matchedNoEpisode,
    );
    expect(probes, isEmpty);
  });
  test('cancelled request publishes no result or later probe', () async {
    final response = Completer<http.Response>();
    final token = RulePlaybackCancellationToken();
    final probes = <Uri>[];
    final adapter = LocalMacCmsPlayback(
      client: MockClient((_) => response.future),
      verifier: _verifier(probes),
    );
    final pending = adapter.lookup(
      descriptor: _descriptor,
      source: _source,
      subject: _subject('电视剧'),
      episode: _episode,
      cancellationToken: token,
    );
    token.cancel();
    response.complete(_json([_item('国产剧')]));
    expect(await pending, isEmpty);
    expect(probes, isEmpty);
  });
  test('descriptor request is metadata-only and ID-bound', () async {
    final requests = <Uri>[];
    final repository = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example',
      client: MockClient((r) async {
        requests.add(r.url);
        return http.Response(jsonEncode(_descriptor), 200);
      }),
    );
    expect(await repository.localSourceDescriptor(_id), _descriptor);
    expect(requests.single.path, '/api/v3/playback-source/$_id');
    expect(requests.single.hasQuery, isFalse);
    await expectLater(
      repository.localSourceDescriptor('bad/id'),
      throwsStateError,
    );
    expect(requests, hasLength(1));
  });
}
