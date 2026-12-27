import 'dart:convert';

import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _entry = PlaybackLine(
  id: 'fixture',
  episodeId: 1,
  providerId: 'fixture',
  providerName: 'fixture',
  title: '01',
  quality: '1080p',
  format: 'hls',
  url: 'https://media.example/start.m3u8',
  available: false,
  requiresClientProbe: true,
);

const _master =
    '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1920x1080\nfirst.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080\nnext.m3u8\n';

http.Response _manifest(String body) => http.Response.bytes(
  utf8.encode(body),
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

http.Response _part(String? range) => http.Response.bytes(
  List.filled(376, 0)
    ..[0] = 0x47
    ..[188] = 0x47,
  206,
  headers: {'content-type': 'video/mp2t', 'content-range': ?range},
);

void main() {
  for (final value in ['0', '-1', 'NaN', 'Infinity']) {
    test('probe retains the first segment with duration $value', () async {
      final calls = <String>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          final path = request.url.path;
          calls.add(path);
          return switch (path) {
            '/start.m3u8' => _manifest(
              '#EXTM3U\n#EXTINF:$value,\nfirst.ts\n'
              '#EXTINF:6,\nsecond.ts\n#EXT-X-ENDLIST\n',
            ),
            '/first.ts' => http.Response('', 404),
            '/second.ts' => _part('bytes 0-375/376'),
            _ => throw StateError('unexpected $path'),
          };
        }),
      );
      addTearDown(resolver.clearCaches);
      final line = await resolver.verifyPlaybackLine(
        line: _entry,
        enrichMetadata: false,
      );
      expect(calls, contains('/first.ts'));
      expect(calls, isNot(contains('/second.ts')));
      expect(line.available, isFalse);
    });
  }

  for (final (label, offset, header, expected)
      in <(String, int?, String?, bool)>[
        ('middle of file', null, 'bytes 188-563/752', false),
        ('no header', null, null, true),
        ('unknown total', null, 'BYTES 0-375/*', true),
        ('valid prefix', null, 'bytes 0-375/752', true),
        ('padded zero', null, 'bytes 000-375/752', true),
        ('declared offset', 188, 'bytes 188-563/752', true),
        ('missing offset', 188, null, false),
        ('wrong offset', 188, 'bytes 0-375/752', false),
      ]) {
    test('HLS opening checks the response offset ($label)', () async {
      final calls = <String?>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path.endsWith('.m3u8')) {
            final tag = offset == null ? '' : '#EXT-X-BYTERANGE:376@$offset\n';
            return _manifest(
              '#EXTM3U\n#EXTINF:12,\n${tag}start.ts\n#EXT-X-ENDLIST\n',
            );
          }
          calls.add(request.headers['range']);
          return _part(header);
        }),
      );
      addTearDown(resolver.clearCaches);
      final line = await resolver.verifyPlaybackLine(line: _entry);
      expect(calls, [
        offset == null ? 'bytes=0-2048' : 'bytes=$offset-${offset + 375}',
      ]);
      expect(line.available, expected);
      expect(line.clientVerified, expected);
    });
  }

  for (final init in [false, true]) {
    test(
      'HLS tries the intact rendition after a shifted response (map=$init)',
      () async {
        final calls = <String>[];
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            final path = request.url.path;
            calls.add(path);
            return switch (path) {
              '/start.m3u8' => _manifest(_master),
              '/first.m3u8' => _manifest(
                '#EXTM3U\n'
                '${init ? '#EXT-X-MAP:URI="init.ts"\n' : ''}'
                '#EXTINF:12,\nfirst.ts\n#EXT-X-ENDLIST\n',
              ),
              '/next.m3u8' => _manifest(
                '#EXTM3U\n#EXTINF:12,\nnext.ts\n#EXT-X-ENDLIST\n',
              ),
              '/init.ts' => _part('bytes 188-563/752'),
              '/first.ts' => _part(init ? null : 'bytes 188-563/752'),
              '/next.ts' => _part('bytes 0-375/376'),
              _ => http.Response('', 404),
            };
          }),
        );
        addTearDown(resolver.clearCaches);
        final line = await resolver.verifyPlaybackLine(
          line: _entry,
          enrichMetadata: false,
        );
        expect(calls, [
          '/start.m3u8',
          '/first.m3u8',
          init ? '/init.ts' : '/first.ts',
          '/next.m3u8',
          '/next.ts',
        ]);
        expect(line.available && line.clientVerified, isTrue);
        expect(line.url, _entry.url);
        expect(line.videoHeight, 1080);
        expect(line.bitrate, 2500000);
        final plan = resolver.vodForNativeOpen(line);
        String? select(String text) => plan?.selectVariants(
          Uri.parse(line.url!),
          effectiveMediaRequestHeaders(line.headers),
          utf8.encode(text),
          text,
        );
        expect(select(_master), contains('next.m3u8'));
        expect(select(_master), isNot(contains('first.m3u8')));
        expect(select('$_master\n'), isNull);
      },
    );
  }
}
