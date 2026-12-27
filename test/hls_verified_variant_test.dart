import 'dart:async';
import 'dart:convert';

import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/verified_vod_manifests.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _url = 'https://media.example.test/master.m3u8';
const _master = '''#EXTM3U
#EXT-X-VERSION:6
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="Original",URI="audio.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="字幕",URI="subs.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=2000000,AVERAGE-BANDWIDTH=1800000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="sound",SUBTITLES="subs"
ok.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,CODECS="hvc1",AUDIO="sound",SUBTITLES="subs"
# comment retained
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=854x480,AUDIO="sound",SUBTITLES="subs"
low.m3u8
''';

const _media = '''#EXTM3U
#EXT-X-TARGETDURATION:10
#EXTINF:10,
video.ts
#EXTINF:10,
next.ts
#EXT-X-ENDLIST
''';

const _line = PlaybackLine(
  id: 'shared',
  episodeId: 1,
  providerId: 'test',
  providerName: 'test',
  title: 'test',
  quality: '1080P',
  format: 'HLS',
  videoHeight: 1080,
  videoWidth: 1920,
  sizeLabel: 'old size',
  sizeBytes: 600000000,
  url: _url,
  available: true,
);

class _Origin {
  var master = _master;
  var media = _media;
  String? highMedia;
  final requests = <String>[];

  Future<http.Response> send(http.Request request) async {
    final path = request.url.path;
    requests.add(path);
    http.Response playlist(String body) => http.Response.bytes(
      utf8.encode(body),
      200,
      request: request,
      headers: {
        'content-type': 'application/vnd.apple.mpegurl',
        'cache-control': 'no-store',
      },
    );
    switch (path) {
      case '/master.m3u8':
        return playlist(master);
      case '/audio.m3u8':
      case '/subs.m3u8':
      case '/low.m3u8':
      case '/ok.m3u8':
        return playlist(media);
      case '/high.m3u8':
        if (highMedia != null) return playlist(highMedia!);
      case '/init.mp4':
      case '/part.m4s':
        return http.Response.bytes(
          [
            0,
            0,
            0,
            16,
            ...ascii.encode(
              path == '/init.mp4' ? 'ftypisom0000' : 'stypmsdh0000',
            ),
          ],
          206,
          request: request,
          headers: {'content-type': 'video/mp4'},
        );
      case '/video.ts':
        return http.Response.bytes(
          List<int>.filled(188 * 2, 0)
            ..[0] = 0x47
            ..[188] = 0x47,
          206,
          request: request,
          headers: {'content-type': 'video/mp2t'},
        );
    }
    return http.Response('gone', 404, request: request);
  }

  late final resolver = RulePlaybackResolver(client: MockClient(send));
}

void main() {
  test(
    'the exact fresh master rejects failed video and preserves separate audio, subtitle, and alternate',
    () async {
      final origin = _Origin();
      final line = await origin.resolver.verifyPlaybackLine(line: _line);
      final headers = effectiveMediaRequestHeaders(line.headers);
      final plan = origin.resolver.vodForNativeOpen(line, allowBody: false);
      expect(plan, isNotNull);
      final source = Uri.parse(_url);
      expect(plan!.take(source, headers), isNull);
      expect(plan.move(source, {'User-Agent': 'different'}), isNull);
      final bridge = await NativeMediaBridge.start(
        source,
        headers: headers,
        manifestOnly: true,
        verifiedVod: plan,
        clientFactory: () => MockClient(origin.send),
      );
      addTearDown(bridge.dispose);
      expect(plan.move(source, headers), isNull);
      final local = http.Client();
      addTearDown(local.close);
      Future<String> get(Uri uri) async {
        expect(uri.origin, bridge.uri.origin);
        final response = await local.get(uri, headers: {'Range': 'bytes=0-'});
        expect(response.statusCode, 200);
        return utf8.decode(response.bodyBytes);
      }

      origin.requests.clear();
      final text = await get(bridge.uri);
      expect(text, isNot(contains('1920x1080')));
      expect(text, contains('1280x720'));
      expect(text, contains('854x480'));
      expect(text, contains('# comment retained'));
      expect(
        text,
        contains(
          'CODECS="avc1.4d401f,mp4a.40.2",AUDIO="sound",SUBTITLES="subs"',
        ),
      );
      expect(text, contains('GROUP-ID="subs",NAME="字幕"'));
      expect(await get(bridge.uri), text);
      final tracks = RegExp(
        r'URI="([^"]+)"',
      ).allMatches(text).map((m) => Uri.parse(m[1]!)).toList();
      expect(tracks, hasLength(2));
      for (final track in tracks) {
        await get(track);
      }
      final video = const LineSplitter()
          .convert(text)
          .where((s) => s.startsWith(bridge.uri.origin))
          .map(Uri.parse)
          .toList();
      expect(video, hasLength(2));
      expect(
        await get(video.first),
        contains('https://media.example.test/video.ts'),
      );
      await get(video.last);
      expect(origin.requests, [
        '/master.m3u8',
        '/master.m3u8',
        '/audio.m3u8',
        '/subs.m3u8',
        '/ok.m3u8',
        '/low.m3u8',
      ]);
      // Even a one-byte change can describe recovered or reordered renditions.
      origin.master = origin.master.replaceFirst('5000000', '5000001');
      expect(await get(bridge.uri), contains('1920x1080'));
    },
  );

  test(
    'a fallback decision never outlives its resolver, account, or VOD scope',
    () async {
      final origin = _Origin();
      final line = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(_Origin().resolver.vodForNativeOpen(line), isNull);
      expect(origin.resolver.takeVerifiedVod(line), isNull);
      expect(
        origin.resolver.vodForNativeOpen(line, allowBody: false),
        isNotNull,
      );
      origin.resolver.clearCaches();
      expect(origin.resolver.vodForNativeOpen(line), isNull);
      origin.media = _media.replaceFirst('#EXT-X-ENDLIST', '');
      final live = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(live.isLive, isTrue);
      expect(live.vodSeconds, isNull);
      expect(origin.resolver.vodForNativeOpen(live), isNull);
    },
  );

  test(
    'a bad opening URI is not repaired by a playable later segment',
    () async {
      final origin = _Origin()
        ..media = _media
            .replaceFirst('video.ts', 'data:,bad')
            .replaceFirst('next.ts', 'video.ts');
      final line = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(line.available, isFalse);
      expect(origin.requests, isNot(contains('/video.ts')));
    },
  );

  for (final peak in [5000000, 6400000]) {
    test(
      'a smaller leading stream with peak $peak cannot win over a healthy 1080p stream',
      () async {
        final origin = _Origin()
          ..highMedia = _media
          ..master = _master.replaceFirst(
            'BANDWIDTH=2000000',
            'BANDWIDTH=$peak',
          );
        final line = await origin.resolver.verifyPlaybackLine(line: _line);
        expect(line.videoHeight, 1080);
        final plan = origin.resolver.vodForNativeOpen(line, allowBody: false);
        expect(plan, isNotNull);
        final changes = <bool>[];
        final bridge = await NativeMediaBridge.start(
          Uri.parse(_url),
          manifestOnly: true,
          headers: effectiveMediaRequestHeaders(line.headers),
          verifiedVod: plan,
          clientFactory: () => MockClient(origin.send),
          onVariantOrder: (order) =>
              order.apply(current: true, update: changes.add),
        );
        addTearDown(bridge.dispose);
        final text = utf8.decode((await http.get(bridge.uri)).bodyBytes);
        expect(text.indexOf('1920x1080'), lessThan(text.indexOf('1280x720')));
        expect(text, contains('BANDWIDTH=$peak,AVERAGE-BANDWIDTH=1800000'));
        expect(text, contains('854x480'));
        expect(text, contains('TYPE=AUDIO'));
        expect(text, contains('TYPE=SUBTITLES'));
        expect(text, contains('# comment retained'));
        expect(RegExp('#EXT-X-STREAM-INF:').allMatches(text), hasLength(3));
        expect(changes, [true]);
        await http.get(bridge.uri);
        expect(changes, [true]);
        origin.master = origin.master.replaceFirst('Original', 'New');
        final fresh = utf8.decode((await http.get(bridge.uri)).bodyBytes);
        expect(fresh.indexOf('1280x720'), lessThan(fresh.indexOf('1920x1080')));
        expect(changes, [true, false]);
      },
    );
  }

  test(
    'a timed-out order or a replaced open cannot affect the next episode',
    () async {
      final changes = <bool>[];
      final order = VerifiedHlsOrder(true);
      order.apply(current: false, update: changes.add);
      expect(changes, isEmpty);
      await Future<void>.delayed(
        VerifiedHlsOrder.budget + const Duration(milliseconds: 10),
      );
      order.apply(current: true, update: changes.add);
      expect(changes, isEmpty);
      VerifiedHlsOrder(false).apply(current: true, update: changes.add);
      expect(changes, [false]);
    },
  );

  test('signed and credentialed opens never receive a variant plan', () {
    VerifiedVodRoot? choice(Uri uri, Map<String, String> headers) =>
        VerifiedVodRoot.forSelection(uri, headers, utf8.encode(_master), {
          6,
          8,
        }, validFor: const Duration(seconds: 1));
    final uri = Uri.parse(_url);
    expect(choice(uri.replace(query: 'private'), {}), isNull);
    expect(choice(uri, {'X-Private': 'fixture'}), isNull);
    expect(
      choice(uri, {'Referer': 'https://example.test/show?private'}),
      isNull,
    );
  });

  test(
    'duplicate video URLs with different track groups cost one failed probe',
    () async {
      final origin = _Origin();
      final index = _master.indexOf('#EXT-X-STREAM-INF:BANDWIDTH=5000000');
      final end = _master.indexOf('#EXT-X-STREAM-INF:BANDWIDTH=1000000');
      final duplicate = _master
          .substring(index, end)
          .replaceFirst('AUDIO="sound"', 'AUDIO="other"');
      origin.master = _master.replaceFirst(
        '#EXT-X-VERSION:6',
        '''#EXT-X-VERSION:6
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="other",NAME="Alternate",URI="second.m3u8"
${duplicate * 2}''',
      );
      final line = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(line.available, isTrue);
      expect(line.videoHeight, 720);
      expect(origin.requests, [
        '/master.m3u8',
        '/high.m3u8',
        '/ok.m3u8',
        '/video.ts',
      ]);
      final plan = origin.resolver.vodForNativeOpen(line)!;
      final text = plan.selectVariants(
        Uri.parse(_url),
        effectiveMediaRequestHeaders(line.headers),
        utf8.encode(origin.master),
        origin.master,
      );
      expect(text, isNotNull);
      expect(text, isNot(contains('high.m3u8')));
      expect(text, contains('NAME="Alternate"'));
      expect(text, contains('AUDIO="sound",SUBTITLES="subs"'));
      expect(text, contains('low.m3u8'));
    },
  );

  test(
    'an optional timeout never exhausts the only playable rendition',
    () async {
      final origin = _Origin()
        ..highMedia = _media
        ..media = _media.replaceFirst('video.ts', 'missing.ts');
      var highReads = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path == '/high.m3u8' && ++highReads == 1) {
            throw TimeoutException('temporary');
          }
          return origin.send(request);
        }),
      );
      final line = await resolver.verifyPlaybackLine(line: _line);
      expect(line.available, isTrue);
      expect(line.videoHeight, 1080);
      expect(highReads, 2);
      expect(line.sizeBytes, isNull);
    },
  );

  test(
    'an opaque variant may need the full bounded manifest allowance',
    () async {
      final origin = _Origin()
        ..master = _master.replaceFirst('high.m3u8', 'high');
      final requests = <String?>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path != '/high') return origin.send(request);
          requests.add(request.headers['range']);
          final body = _media.replaceFirst(
            '#EXTM3U',
            '#EXTM3U\n# ${'x' * 70000}',
          );
          return http.Response(
            body,
            200,
            request: request,
            headers: {'content-type': 'application/octet-stream'},
          );
        }),
      );
      final line = await resolver.verifyPlaybackLine(line: _line);
      expect(line.videoHeight, 1080);
      expect(requests, ['bytes=0-524287']);
    },
  );

  for (final mode in [
    'ok',
    'implicit',
    'missing',
    'bad-offset',
    'ignored',
    'whole',
    'whole-bad',
    'rejected',
  ]) {
    test(
      'a single-file fMP4 probes the opening media range after its init ($mode)',
      () async {
        final origin = _Origin()
          ..highMedia =
              '#EXTM3U\n'
              '#EXT-X-MAP:URI="single.mp4",BYTERANGE="1024@0"\n'
              '#EXTINF:10,\n#EXT-X-BYTERANGE:4096${mode == 'implicit' ? '' : '@1024'}\n'
              'single.mp4\n#EXT-X-ENDLIST\n';
        final requests = <String?>[];
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            if (request.url.path != '/single.mp4') return origin.send(request);
            final range = request.headers['range'];
            requests.add(range);
            final init = range?.startsWith('bytes=0-') ?? true;
            if (!init && (mode == 'missing' || mode == 'rejected')) {
              return http.Response(
                'absent',
                mode == 'missing' ? 404 : 416,
                request: request,
              );
            }
            final wrong = init || mode == 'bad-offset' || mode == 'ignored';
            final body = [
              0,
              0,
              0,
              16,
              ...ascii.encode(wrong ? 'ftypisom0000' : 'stypmsdh0000'),
              ...List.filled((wrong ? 1024 : 2049) - 16, 0),
            ];
            if (mode.startsWith('whole')) {
              return http.Response.bytes(
                [
                  ...body.take(1024),
                  0,
                  0,
                  0,
                  16,
                  ...ascii.encode(
                    mode == 'whole' ? 'stypmsdh0000' : 'xxxxxxxxxxxx',
                  ),
                  ...List.filled(4096 - 16, 0),
                ],
                200,
                request: request,
                headers: {'content-type': 'video/mp4'},
              );
            }
            final partial = init || mode != 'ignored';
            return http.Response.bytes(
              body,
              partial ? 206 : 200,
              request: request,
              headers: {
                'content-type': 'video/mp4',
                if (partial)
                  'content-range': wrong
                      ? 'bytes 0-1023/5120'
                      : 'bytes 1024-3072/5120',
              },
            );
          }),
        );
        final line = await resolver.verifyPlaybackLine(line: _line);
        final valid = mode == 'ok' || mode == 'implicit' || mode == 'whole';
        expect(line.videoHeight, valid ? 1080 : 720);
        expect(requests, [
          'bytes=0-1023',
          if (!mode.startsWith('whole')) 'bytes=1024-3072',
        ]);
        if (valid) expect(line.sizeBytes, 4096);
      },
    );
  }

  test('a playlist cannot stand in for actual media bytes', () async {
    final origin = _Origin()
      ..highMedia = _media.replaceFirst('video.ts', 'ok.m3u8');
    final line = await origin.resolver.verifyPlaybackLine(line: _line);
    expect(line.videoHeight, 720);
    expect(origin.requests.last, '/video.ts');
  });

  for (final available in [false, true]) {
    test(
      'opening fragment needs its initialization file (available=$available)',
      () async {
        final init = available ? 'init.mp4' : 'gone.mp4';
        final origin = _Origin()
          ..highMedia =
              '''#EXTM3U
#EXT-X-MAP:URI="$init"
#EXTINF:10,
part.m4s
#EXT-X-ENDLIST
''';
        final line = await origin.resolver.verifyPlaybackLine(line: _line);
        expect(line.available, isTrue);
        expect(line.videoHeight, available ? 1080 : 720);
        expect(origin.requests, [
          '/master.m3u8',
          '/high.m3u8',
          '/$init',
          if (available) '/part.m4s' else ...['/ok.m3u8', '/video.ts'],
        ]);
      },
    );
  }

  test(
    'an unlabelled surviving stream never inherits the failed resolution',
    () async {
      final origin = _Origin()
        ..master = _master
            .replaceFirst(',RESOLUTION=1280x720', '')
            .replaceFirst(',RESOLUTION=854x480', '');
      final line = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(line.videoHeight, isNull);
      expect(line.videoWidth, isNull);
      expect(line.quality, '分辨率未知');
    },
  );

  for (final full in [true, false]) {
    test(
      'selected stream supplies every measured field even when high video is dead (full=$full)',
      () async {
        final origin = _Origin()
          ..highMedia = '#EXTM3U\n#EXTINF:1400,\nmissing.ts\n#EXT-X-ENDLIST\n';
        final line = await origin.resolver.verifyPlaybackLine(
          line: _line,
          enrichMetadata: full,
        );
        expect(line.available, isTrue);
        expect(line.url, _url);
        expect(line.id, _line.id);
        expect(
          (line.videoWidth, line.videoHeight, line.quality),
          (1280, 720, '720P'),
        );
        expect(
          (line.bitrate, line.codecs, line.vodSeconds),
          (1800000, 'avc1.4d401f,mp4a.40.2', 20),
        );
        expect(line.sizeBytes, full ? 4500000 : null);
        expect(line.sizeLabel, isNot('old size'));
        expect(origin.requests, [
          '/master.m3u8',
          '/high.m3u8',
          '/missing.ts',
          '/ok.m3u8',
          '/video.ts',
        ]);
      },
    );
  }

  test(
    'an explicit refresh may use a recovered high stream, without double-fetching a 404',
    () async {
      final origin = _Origin();
      final low = await origin.resolver.verifyPlaybackLine(line: _line);
      expect(origin.requests.where((x) => x == '/high.m3u8'), hasLength(1));
      expect(origin.resolver.vodForNativeOpen(low), isNotNull);
      origin.highMedia = _media;
      final high = await origin.resolver.verifyPlaybackLine(
        line: low,
        forceRefresh: true,
      );
      expect(high.videoHeight, 1080);
      expect(high.quality, '1080P');
      expect(origin.resolver.vodForNativeOpen(high), isNull);
      expect(origin.resolver.vodForNativeOpen(low), isNull);
    },
  );
}
