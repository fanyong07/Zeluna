import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _line = PlaybackLine(
  id: 'card',
  episodeId: 1,
  providerId: 'test',
  providerName: 'test',
  title: 'test',
  quality: '',
  format: 'HLS',
  url: 'https://media.invalid/movie.m3u8',
  available: true,
);
const _master = '''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360
low.m3u8
''';

http.Response _media() => http.Response.bytes(
  List.filled(376, 0)
    ..[0] = 0x47
    ..[188] = 0x47,
  206,
  headers: {'content-type': 'video/mp2t'},
);

void main() {
  test(
    'cancelled queued probes finish before the occupied slot is released',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var sent = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          if (++sent == 1) entered.complete();
          await release.future;
          return http.Response('gone', 404);
        }),
      );
      Future<PlaybackLine> start(RulePlaybackCancellationToken token) =>
          resolver.verifyPlaybackLine(
            line: _line,
            forceRefresh: true,
            cancellationToken: token,
          );
      final active = start(RulePlaybackCancellationToken());
      await entered.future;
      final token = RulePlaybackCancellationToken();
      var retired = 0;
      final work = [
        for (var i = 0; i < 100; i++)
          start(token).whenComplete(() => retired++),
      ];
      final next = start(RulePlaybackCancellationToken());
      await Future<void>.delayed(Duration.zero);
      token.cancel();
      await Future<void>.delayed(Duration.zero);
      final beforeRelease = retired;
      final admitted = sent;
      release.complete();
      await Future.wait([active, ...work, next]);
      expect(beforeRelease, 100);
      expect(admitted, 1);
      expect(sent, 2);
    },
  );

  test(
    'a verification result keeps the original request when its caller reuses a map',
    () async {
      final input = {'X-Feed': 'one'};
      final sent = Completer<String?>();
      final finish = Completer<void>();
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          sent.complete(request.headers['X-Feed']);
          await finish.future;
          return _media();
        }),
      );
      final pending = resolver.verifyPlaybackLine(
        line: PlaybackLine(
          id: 'mutable',
          episodeId: 1,
          providerId: 'test',
          providerName: 'test',
          title: 'test',
          quality: '',
          format: 'TS',
          url: 'https://media.invalid/header.ts',
          headers: input,
          available: false,
        ),
      );
      expect(await sent.future, 'one');
      input['X-Feed'] = 'two';
      finish.complete();
      final verified = await pending;
      expect(verified.clientVerified, isTrue);
      expect(verified.headers['X-Feed'], 'one');
      input.clear();
      expect(verified.headers['X-Feed'], 'one');
      expect(() => verified.headers.clear(), throwsUnsupportedError);
    },
  );

  for (final firstFull in [true, false]) {
    for (final changed in [false, true]) {
      test(
        'opposite probes stay independent and retire contradictions (firstFull=$firstFull changed=$changed)',
        () async {
          var reads = 0;
          var deny = false;
          final resolver = RulePlaybackResolver(
            client: MockClient((_) async {
              reads++;
              return deny ? http.Response('gone', 403) : _media();
            }),
          );
          const line = PlaybackLine(
            id: 'video',
            episodeId: 1,
            providerId: 'test',
            providerName: 'test',
            title: 'test',
            quality: '',
            format: 'TS',
            url: 'https://media.invalid/video.ts',
            available: true,
          );
          Future<PlaybackLine> verify(bool full) =>
              resolver.verifyPlaybackLine(line: line, enrichMetadata: full);
          expect((await verify(firstFull)).available, isTrue);
          deny = changed;
          expect((await verify(!firstFull)).available, !changed);
          expect(reads, 2);
          expect((await verify(firstFull)).available, !changed);
          expect(reads, changed ? 3 : 2);
          expect((await verify(!firstFull)).available, !changed);
          expect(reads, changed ? 3 : 2);
        },
      );
    }
  }
  test(
    'a quick master cannot hide a fallback with a different caption risk',
    () async {
      var high = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          final path = request.url.path;
          if (path == '/movie.m3u8') return http.Response(_master, 200);
          if (path == '/high.m3u8' && ++high == 2) {
            throw TimeoutException('late');
          }
          if (path.endsWith('.m3u8')) {
            final media = path == '/low.m3u8'
                ? 'https://ffzy-play123.invalid/open.ts'
                : 'open.ts';
            return http.Response(
              '#EXTM3U\n#EXTINF:8,\n$media\n#EXT-X-ENDLIST\n',
              200,
            );
          }
          return _media();
        }),
      );
      final quick = await resolver.verifyPlaybackLine(
        line: _line,
        enrichMetadata: false,
      );
      expect(quick.videoHeight, 1080);
      expect(quick.sizeBytes, isNull);
      final full = await resolver.verifyPlaybackLine(line: _line);
      expect(full.videoHeight, 360);
      expect(full.sizeBytes, 500000);
      expect(full.captionEvidence, RouteAdRisk.burnedIn);
      final retry = await resolver.verifyPlaybackLine(
        line: _line,
        enrichMetadata: false,
      );
      expect(high, 3);
      expect(retry.videoHeight, 1080);
      expect(retry.captionEvidence, RouteAdRisk.unknown);
      // This fresh high segment does not retire a lower rendition's risk.
      final ranker = LocalRouteRanker.instance;
      expect(ranker.adRisk(retry), RouteAdRisk.burnedIn);
      final again = await resolver.verifyPlaybackLine(line: _line);
      expect(again.videoHeight, 360);
      expect(high, 3);
    },
  );
  for (final sameMode in [true, false]) {
    test(
      'a late older check cannot overwrite a forced refusal (sameMode=$sameMode)',
      () async {
        final started = Completer<void>();
        final release = Completer<void>();
        var roots = 0;
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            if (request.url.path.endsWith('.ts')) return _media();
            if (++roots > 1) return http.Response('gone', 404);
            started.complete();
            await release.future;
            return http.Response(
              '#EXTM3U\n#EXTINF:8,\nopen.ts\n#EXT-X-ENDLIST\n',
              200,
            );
          }),
        );
        Future<PlaybackLine> quick() =>
            resolver.verifyPlaybackLine(line: _line, enrichMetadata: false);
        final stale = quick();
        await started.future;
        final newer = await resolver.verifyPlaybackLine(
          line: _line,
          enrichMetadata: !sameMode,
          forceRefresh: true,
        );
        release.complete();
        expect(newer.sourceErrorCategory, 'http_404');
        await stale;
        final next = await quick();
        expect(next.available, isFalse);
        expect(next.sourceErrorCategory, 'http_404');
        expect(roots, sameMode ? 2 : 3);
      },
    );
  }
}
