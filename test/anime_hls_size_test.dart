import 'dart:async';
import 'dart:convert';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/media_probe_budget.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _line = PlaybackLine(
  id: 'version',
  episodeId: 17,
  providerId: 'catalog',
  providerName: 'catalog',
  title: 'episode',
  quality: 'auto',
  format: 'HLS',
  url: 'https://media.example/root.m3u8',
  headers: {'X-Fixture-Token': 'test'},
  available: true,
);

RulePlaybackCancellationToken _measure({bool panel = false}) =>
    RulePlaybackCancellationToken(
      probeBudget: MediaProbeBudget(limit: panel ? 8 : 4, panelOpen: panel),
      measureAnimeSize: true,
    );

String _vod(
  List<num> lengths, {
  String prefix = '',
  String suffix = '#EXT-X-ENDLIST',
}) => [
  '#EXTM3U',
  if (prefix.isNotEmpty) prefix,
  for (final (i, seconds) in lengths.indexed) ...['#EXTINF:$seconds,', '$i.ts'],
  suffix,
].join('\n');

http.Response _playlist(String text) => http.Response.bytes(
  utf8.encode(text),
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

// Only the requested prefix goes over the mock transport. The total length
// belongs to the complete fragment, not these three transport packets.
http.Response _segment(int bytes, {String? range}) => http.Response.bytes(
  List.generate(188 * 3, (i) => i % 188 == 0 ? 0x47 : 0),
  206,
  headers: {
    'content-type': 'video/mp2t',
    'content-range': range ?? 'bytes 0-563/$bytes',
  },
);

class _Fixture {
  _Fixture(this.manifest, this.sizes);

  String manifest;
  final List<int> sizes;
  final paths = <String>[];
  final replies = <String, FutureOr<http.Response> Function(http.Request)>{};
  final ranges = <String?>[];

  late final resolver = RulePlaybackResolver(
    client: MockClient((request) async {
      final path = request.url.path;
      paths.add(path);
      if (replies[path] case final handler?) return handler(request);
      if (path == '/root.m3u8') return _playlist(manifest);
      ranges.add(request.headers['range']);
      final i = int.tryParse(request.url.pathSegments.last.split('.').first);
      if (i == null || i >= sizes.length) return http.Response('missing', 404);
      return _segment(sizes[i]);
    }),
  );

  Future<PlaybackLine> check({
    bool panel = false,
    bool quick = false,
    bool refresh = false,
    RulePlaybackCancellationToken? token,
    PlaybackLine line = _line,
  }) => resolver.verifyPlaybackLine(
    line: line,
    cancellationToken: token ?? _measure(panel: panel),
    enrichMetadata: !quick,
    forceRefresh: refresh,
  );
}

void main() {
  test(
    'the opening bytes and the time midpoint are weighted by duration',
    () async {
      final fixture = _Fixture(_vod([2, 2, 2, 10, 2]), [
        200000,
        180000,
        185000,
        1300000,
        260000,
      ]);
      final line = await fixture.check();
      expect(line.available, isTrue);
      // The halfway point in time is in slot 3, not the middle index 2.
      expect(fixture.paths, ['/root.m3u8', '/0.ts', '/3.ts']);
      expect(fixture.ranges, everyElement('bytes=0-2048'));
      expect(line.sizeBytes, ((200000 + 1300000) / 12 * 18).round());
      expect(line.sizeEstimated, isTrue);
      expect(line.latency, isNotNull);
    },
  );

  test('a playback check cannot spend the extra sample budget', () async {
    final fixture = _Fixture(_vod([4, 4, 4]), [500000, 600000, 700000]);
    final quick = await fixture.check(quick: true);
    expect(quick.sizeBytes, isNull);
    expect(fixture.paths, ['/root.m3u8', '/0.ts']);
    fixture.paths.clear();
    await fixture.resolver.verifyPlaybackLine(line: _line);
    expect(fixture.paths, ['/root.m3u8', '/0.ts']);
    fixture.paths.clear();
    expect((await fixture.check()).sizeBytes, 1650000);
    expect(fixture.paths, contains('/1.ts'));
  });

  test(
    'fixed and variable rate VOD samples stay within the error budget',
    () async {
      final error = <double>[];
      for (final sizes in [
        List.filled(8, 600000),
        [400000, 450000, 480000, 700000, 520000, 400000, 430000, 440000],
        [300000, 450000, 520000, 660000, 900000, 550000, 600000, 780000],
        [950000, 510000, 410000, 730000, 380000, 840000, 700000, 540000],
      ]) {
        final fixture = _Fixture(_vod(List.filled(sizes.length, 6)), sizes);
        final bytes = (await fixture.check(panel: true)).sizeBytes;
        final actual = sizes.reduce((a, b) => a + b);
        expect(bytes, isNotNull);
        error.add((bytes! - actual).abs() / actual);
        expect(
          fixture.paths.length,
          sizes.first == 600000 || sizes.first == 400000 ? 3 : 4,
        );
      }
      error.sort();
      expect((error[1] + error[2]) / 2, lessThanOrEqualTo(0.15));
    },
  );

  test(
    'widely varying segments need a third independent sample and a panel',
    () async {
      final fixture = _Fixture(_vod(List.filled(8, 6)), [
        300000,
        0,
        0,
        0,
        900000,
        0,
        600000,
        0,
      ]);
      final background = await fixture.check();
      expect(background.sizeBytes, isNull);
      expect(background.available, isTrue);
      expect(background.needsAnimeHlsPanelSample, isTrue);
      expect(background.withEvidence().needsAnimeHlsPanelSample, isTrue);
      expect(
        background.withEvidence(sizeBytes: 1000).needsAnimeHlsPanelSample,
        isFalse,
      );
      expect(fixture.paths, ['/root.m3u8', '/0.ts', '/4.ts']);
      fixture.paths.clear();
      final panel = await fixture.check(panel: true, refresh: true);
      expect(panel.sizeBytes, 4800000);
      expect(panel.needsAnimeHlsPanelSample, isFalse);
      expect(fixture.paths, ['/root.m3u8', '/0.ts', '/4.ts', '/6.ts']);
    },
  );

  test(
    'weak links do not add a sample and an extreme outlier is never trusted',
    () async {
      final sizes = [200000, 250000, 500000, 2000000];
      for (final limit in [2, 8]) {
        final fixture = _Fixture(_vod(List.filled(4, 6)), sizes);
        final line = await fixture.check(
          token: RulePlaybackCancellationToken(
            probeBudget: MediaProbeBudget(limit: limit, panelOpen: true),
            measureAnimeSize: true,
          ),
        );
        expect(line.available, isTrue);
        expect(line.sizeBytes, isNull);
        expect(line.needsAnimeHlsPanelSample, limit == 2);
        expect(fixture.paths, [
          '/root.m3u8',
          '/0.ts',
          '/2.ts',
          if (limit == 8) '/3.ts',
        ]);
      }
      // With an outlier already in the first two points, a third point
      // cannot make this sample set trustworthy.
      final early = _Fixture(_vod([6, 6, 6]), [200000, 2000000, 220000]);
      final tooFar = await early.check(panel: true);
      expect(tooFar.sizeBytes, isNull);
      expect(tooFar.needsAnimeHlsPanelSample, isFalse);
      expect(early.paths, ['/root.m3u8', '/0.ts', '/1.ts']);
    },
  );

  test('skip initialization, cues and gaps in the estimate only', () async {
    final fixture = _Fixture(
      '''#EXTM3U
#EXT-X-MAP:URI="init.ts"
#EXTINF:5,
0.ts
#EXT-X-CUE-OUT:20
#EXTINF:20,
1.ts
#EXT-X-CUE-IN
#EXTINF:5,
2.ts
#EXT-X-GAP
#EXTINF:10,
3.ts
#EXTINF:5,
4.ts
#EXT-X-ENDLIST''',
      [500000, 8800000, 600000, 700000, 1000000],
    );
    fixture.replies['/init.ts'] = (_) => _segment(9600);
    final line = await fixture.check();
    expect(line.sizeBytes, 1650000);
    expect(line.vodSeconds, 45);
    expect(fixture.paths, ['/root.m3u8', '/init.ts', '/0.ts', '/2.ts']);
  });

  test(
    'whole byte ranges win and a shared object is never extrapolated',
    () async {
      final fixture = _Fixture(
        '''#EXTM3U
#EXTINF:5,
#EXT-X-BYTERANGE:65536@0
0.ts
#EXTINF:4,
#EXT-X-BYTERANGE:62001
0.ts
#EXT-X-ENDLIST''',
        [4000000],
      );
      final full = await fixture.check();
      expect(full.sizeBytes, 65536 + 62001);
      expect(fixture.paths, ['/root.m3u8', '/0.ts']);
      final complete = fixture.manifest;
      for (final invalid in ['', '#EXT-X-BYTERANGE:62001@-1\n']) {
        fixture.manifest = complete.replaceAll(
          '#EXT-X-BYTERANGE:62001\n',
          invalid,
        );
        expect((await fixture.check(refresh: true)).sizeBytes, isNull);
      }
    },
  );

  test('one media resource uses its known size without a second GET', () async {
    final fixture = _Fixture(_vod([13]), [3000000]);
    expect((await fixture.check()).sizeBytes, 3000000);
    expect(fixture.paths, ['/root.m3u8', '/0.ts']);
  });

  test(
    'a new low-confidence or live measurement clears a previous estimate',
    () async {
      final old = _line.withEvidence(
        sizeBytes: 7000000,
        sizeLabel: '约 6.7 MB',
        sizeEstimated: true,
      );
      for (final suffix in ['#EXT-X-ENDLIST', '']) {
        final fixture = _Fixture(_vod([5, 5], suffix: suffix), [
          200000,
          300000,
        ]);
        if (suffix.isNotEmpty) {
          fixture.replies['/1.ts'] = (_) => http.Response('', 404);
        }
        final quick = await fixture.check(line: old, quick: true);
        expect(quick.sizeBytes, old.sizeBytes);
        final measured = await fixture.check(line: quick);
        expect(measured.available, isTrue);
        expect(measured.sizeBytes, isNull);
        expect(measured.sizeEstimated, isFalse);
        expect(measured.sizeLabel, isNot(old.sizeLabel));
      }
    },
  );

  test(
    'a known file size wins over an estimate or an unavailable sample',
    () async {
      final actual = _line.withEvidence(sizeBytes: 710000, sizeLabel: '0.7 MB');
      final fixture = _Fixture(_vod([5, 5]), [200000, 210000]);
      for (final missing in [false, true]) {
        if (missing) {
          fixture.replies['/1.ts'] = (_) => http.Response('', 404);
        }
        final measured = await fixture.check(line: actual, refresh: true);
        expect(measured.sizeBytes, actual.sizeBytes);
        expect(measured.sizeEstimated, isFalse);
        expect(measured.sizeLabel, actual.sizeLabel);
      }
    },
  );

  test(
    'a labelled ad opening is checked for playback but excluded from size',
    () async {
      final fixture = _Fixture(
        _vod([20, 5, 5, 5]).replaceFirst('#EXTINF:20,', '#EXTINF:20,广告'),
        [3200000, 500000, 600000, 700000],
      );
      final line = await fixture.check();
      expect(line.sizeBytes, 1650000);
      expect(fixture.paths, ['/root.m3u8', '/0.ts', '/1.ts', '/2.ts']);
    },
  );

  test(
    'a redirected rendition keeps its final relative path and stripped headers',
    () async {
      final fixture = _Fixture(
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nchild.m3u8',
        [],
      );
      final seen = <String, bool>{};
      fixture.replies['/child.m3u8'] = (request) {
        seen['child'] = request.headers.containsKey('x-fixture-token');
        return http.Response(
          '',
          302,
          headers: {'location': 'https://cdn.example/series/list.m3u8'},
        );
      };
      fixture.replies['/series/list.m3u8'] = (request) {
        seen['redirect'] = request.headers.containsKey('x-fixture-token');
        return _playlist(_vod([5, 5]));
      };
      for (final i in [0, 1]) {
        fixture.replies['/series/$i.ts'] = (request) {
          seen[request.url.toString()] = request.headers.containsKey(
            'x-fixture-token',
          );
          return _segment(200000);
        };
      }
      expect((await fixture.check()).sizeBytes, 400000);
      expect(seen, {
        'child': true,
        'redirect': false,
        'https://cdn.example/series/0.ts': false,
        'https://cdn.example/series/1.ts': false,
      });
    },
  );

  test(
    'only an explicit average of the selected rendition can cover a missed sample',
    () async {
      for (final avg in ['', ',AVERAGE-BANDWIDTH=1600000']) {
        final fixture = _Fixture(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000$avg\nchild.m3u8',
          [600000],
        );
        fixture.replies['/child.m3u8'] = (_) => _playlist(_vod([6, 6, 6]));
        final line = await fixture.check();
        expect(line.available, isTrue);
        expect(line.sizeBytes, avg.isEmpty ? null : 3600000);
      }
    },
  );

  test(
    'when Range is ignored a size-only GET stops at the requested prefix',
    () async {
      var readMore = false;
      Stream<List<int>> ignoredRange() async* {
        yield List.generate(2049, (i) => i % 188 == 0 ? 0x47 : 0);
        readMore = true;
        yield List.filled(200000 - 2049, 0);
      }

      final resolver = RulePlaybackResolver(
        client: MockClient.streaming((request, _) async {
          if (request.url.path == '/1.ts') {
            return http.StreamedResponse(
              ignoredRange(),
              200,
              headers: {
                'content-type': 'video/mp2t',
                'content-length': '200000',
              },
            );
          }
          final response = request.url.path == '/0.ts'
              ? _segment(200000)
              : _playlist(_vod([5, 5]));
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            headers: response.headers,
          );
        }),
      );
      final line = await resolver.verifyPlaybackLine(
        line: _line,
        cancellationToken: _measure(),
      );
      expect(line.sizeBytes, 400000);
      expect(readMore, isFalse);
    },
  );

  test(
    'live, partial, changing or malformed playlists do not produce a guess',
    () async {
      for (final manifest in [
        _vod([10, 10], suffix: ''),
        _vod([10, 10], prefix: '#EXT-X-SKIP:SKIPPED-SEGMENTS=2'),
        _vod([10, 10], prefix: '#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES'),
        _vod([10, 10], prefix: '#EXT-X-RENDITION-REPORT:URI="b.m3u8"'),
        _vod([10, 10], prefix: '#EXT-X-PART:DURATION=1,URI="p.ts"'),
        _vod([10, double.nan]),
        _vod([10, 0]),
        _vod([10, 10], prefix: '#EXT-X-CUE-OUT'),
      ]) {
        final fixture = _Fixture(manifest, [200000, 400000]);
        final line = await fixture.check(panel: true);
        expect(line.available, isTrue);
        expect(line.sizeBytes, isNull);
        expect(line.needsAnimeHlsPanelSample, isFalse);
        // The normal live-window check verifies the latest playable fragment.
        expect(fixture.paths, ['/root.m3u8', line.isLive ? '/1.ts' : '/0.ts']);
      }
    },
  );

  test(
    'a failed or untrustworthy second sample never fails playback',
    () async {
      for (final failure in <FutureOr<http.Response> Function(http.Request)>[
        (_) => http.Response('', 404),
        (_) => http.Response('', 416),
        (_) => http.Response('<html>error</html>', 200),
        (_) => _segment(200000, range: 'bytes 0-563/*'),
        (_) => _segment(200000, range: 'bytes 0-563/32'),
        (_) => _segment(200000, range: 'bytes 0-2048/200000'),
        (_) => _segment(200000, range: 'bytes 99-662/200000'),
        (_) => throw TimeoutException('fixture'),
      ]) {
        final fixture = _Fixture(_vod([4, 4, 4]), [900000, 0, 0]);
        fixture.replies['/1.ts'] = failure;
        final line = await fixture.check(panel: true);
        expect(line.available, isTrue);
        expect(line.clientVerified, isTrue);
        expect(line.sizeBytes, isNull);
        expect(line.needsAnimeHlsPanelSample, isFalse);
        expect(fixture.paths, ['/root.m3u8', '/0.ts', '/1.ts']);
      }
    },
  );

  test('a stalled middle sample is aborted by its own deadline', () async {
    final aborted = Completer<void>();
    final clock = Stopwatch()..start();
    late Duration beforeMiddle;
    final resolver = RulePlaybackResolver(
      client: MockClient.streaming((request, _) async {
        if (request.url.path == '/1.ts') {
          beforeMiddle = clock.elapsed;
          await (request as http.AbortableRequest).abortTrigger;
          aborted.complete();
          throw http.RequestAbortedException(request.url);
        }
        final response = request.url.path == '/0.ts'
            ? _segment(200000)
            : _playlist(_vod([5, 5, 5]));
        return http.StreamedResponse(
          Stream.value(response.bodyBytes),
          response.statusCode,
          headers: response.headers,
        );
      }),
    );
    final line = await resolver.verifyPlaybackLine(
      line: _line,
      cancellationToken: _measure(),
    );
    await aborted.future.timeout(const Duration(seconds: 1));
    expect(line.available, isTrue);
    expect(line.sizeBytes, isNull);
    expect(line.latency, lessThanOrEqualTo(beforeMiddle));
    expect(line.probeFirstChunkTime, lessThanOrEqualTo(line.latency!));
  });

  test(
    'a failed opening segment cannot be replaced by a working midpoint',
    () async {
      final fixture = _Fixture(_vod([10, 10, 10]), [300000, 400000, 500000]);
      fixture.replies['/0.ts'] = (_) => http.Response('', 404);
      final line = await fixture.check();
      expect(line.available, isFalse);
      expect(fixture.paths, ['/root.m3u8', '/0.ts']);
    },
  );

  test(
    'a refreshed master estimates only the successfully verified rendition',
    () async {
      final fixture = _Fixture(
        '''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=10000000,RESOLUTION=1920x1080
high/stream.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1280x720
low/stream.m3u8''',
        [400000, 500000, 600000],
      );
      fixture.replies['/high/stream.m3u8'] = (_) => http.Response('', 404);
      fixture.replies['/low/stream.m3u8'] = (_) =>
          _playlist(_vod([10, 10, 10]));
      final low = await fixture.check();
      expect(low.videoHeight, 720);
      expect(low.sizeBytes, 1350000);
      expect(fixture.paths, contains('/low/1.ts'));
      fixture.paths.clear();
      fixture.sizes[0] = 1000000;
      fixture.sizes[1] = 1100000;
      fixture.replies['/high/stream.m3u8'] = (_) =>
          _playlist(_vod([10, 10, 10]));
      final high = await fixture.check(line: low, refresh: true);
      expect(high.videoHeight, 1080);
      expect(high.sizeBytes, 3150000);
      expect(fixture.paths, [
        '/root.m3u8',
        '/high/stream.m3u8',
        '/high/0.ts',
        '/high/1.ts',
      ]);
    },
  );

  test(
    'cancellation during middle sampling prevents the third request and publication',
    () async {
      final fixture = _Fixture(_vod(List.filled(4, 6)), [
        300000,
        0,
        900000,
        600000,
      ]);
      final token = _measure(panel: true);
      fixture.replies['/2.ts'] = (_) {
        token.cancel();
        return _segment(900000);
      };
      final result = await fixture.check(token: token);
      expect(result.clientVerified, isFalse);
      expect(fixture.paths, ['/root.m3u8', '/0.ts', '/2.ts']);
    },
  );
}
