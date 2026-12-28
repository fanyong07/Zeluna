import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _limit = 512 * 1024;
const _manifestRange = 'bytes=0-524287';
const _sniffRange = 'bytes=0-2048';
const _opening = '#EXTM3U\n#EXTINF:10,\nopening.ts\n';

PlaybackLine _line(String path, {bool public = false}) => PlaybackLine(
  id: 'probe',
  episodeId: 1,
  providerId: 'test',
  providerName: 'test',
  title: 'test',
  quality: '',
  format: 'auto',
  url: 'https://media.example.test/$path',
  available: false,
  requiresClientProbe: true,
  publicHttpOnly: public,
);

http.Response _segment() => http.Response.bytes(
  List<int>.filled(376, 0)
    ..[0] = 0x47
    ..[188] = 0x47,
  200,
  headers: {'content-type': 'video/mp2t'},
);

http.Response _partial(List<int> prefix, int total, {String? mime}) =>
    http.Response.bytes(
      prefix,
      206,
      headers: {
        'content-type': mime ?? 'application/octet-stream',
        'content-range': 'bytes 0-${prefix.length - 1}/$total',
        'content-length': '${prefix.length}',
      },
    );

void main() {
  for (final outcome in ['public', 'private', 'cancelled']) {
    test(
      'check each redirected destination once before sending ($outcome)',
      () async {
        final token = RulePlaybackCancellationToken();
        final paths = <String>[];
        var redirectChecks = 0;
        final resolver = RulePlaybackResolver(
          drpyRuntime: DrpyRuntime(
            addressLookup: (host) async {
              if (host == 'mirror.example.test') {
                redirectChecks++;
                if (outcome == 'private') return [InternetAddress.loopbackIPv4];
                if (outcome == 'cancelled') token.cancel();
              }
              return [InternetAddress('93.184.216.34')];
            },
          ),
          client: MockClient((request) async {
            paths.add(request.url.path);
            return switch (request.url.path) {
              '/root.m3u8' => http.Response(
                '',
                302,
                headers: {'location': 'https://mirror.example.test/child.m3u8'},
              ),
              '/child.m3u8' => http.Response(
                '#EXTM3U\n#EXTINF:10,\nhttps://cdn.example.test/opening.ts\n#EXT-X-ENDLIST\n',
                200,
              ),
              _ => _segment(),
            };
          }),
        );
        final checked = await resolver.verifyPlaybackLine(
          line: _line('root.m3u8', public: true),
          cancellationToken: token,
        );
        expect(checked.clientVerified, outcome == 'public');
        expect(paths, [
          '/root.m3u8',
          if (outcome == 'public') ...['/child.m3u8', '/opening.ts'],
        ]);
        expect(redirectChecks, 1);
      },
    );
  }

  for (final size in [_limit, 4096]) {
    test(
      'known HLS requests the bounded prefix once ($size received)',
      () async {
        final requests = <(String, String?)>[];
        var manifestBytes = 0;
        final prefix = ascii.encode('$_opening#'.padRight(size, 'x'));
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            final path = request.url.path;
            requests.add((path, request.headers['range']));
            if (path == '/opening.ts') return _segment();
            manifestBytes += prefix.length;
            return _partial(prefix, _limit + 1200);
          }),
        );
        final checked = await resolver.verifyPlaybackLine(
          line: _line('long.M3U8?episode=1'),
          enrichMetadata: false,
        );
        expect(checked.clientVerified, isTrue);
        expect(checked.vodSeconds, isNull);
        expect(checked.sizeBytes, isNull);
        expect(resolver.takeVerifiedVod(checked), isNull);
        expect(manifestBytes, size);
        expect(requests, [
          ('/long.M3U8', _manifestRange),
          ('/opening.ts', _sniffRange),
        ]);
      },
    );
  }

  test('an incomplete DASH prefix cannot prove a playable resource', () async {
    final requests = <String?>[];
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        requests.add(request.headers['range']);
        return _partial(ascii.encode('<MPD><Period>'), _limit + 1);
      }),
    );
    final checked = await resolver.verifyPlaybackLine(line: _line('movie.mpd'));
    expect(checked.available, isFalse);
    expect(checked.clientVerified, isFalse);
    expect(requests, [_manifestRange]);
  });

  test(
    'a range rejection gets just one unbounded GET with bounded reads',
    () async {
      final ranges = <String?>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path == '/opening.ts') return http.Response('', 404);
          final range = request.headers['range'];
          ranges.add(range);
          if (range != null) return http.Response('', 416);
          return http.Response('$_opening#'.padRight(_limit + 1, 'x'), 200);
        }),
      );
      final checked = await resolver.verifyPlaybackLine(
        line: _line('long.m3u8'),
      );
      expect(checked.available, isFalse);
      expect(checked.sourceErrorCategory, 'hls_segment_failed');
      expect(ranges, [_manifestRange, null]);
    },
  );

  for (final mime in [
    'application/octet-stream',
    'application/vnd.apple.mpegurl',
  ]) {
    test('an opaque HLS prefix retains its real expansion ($mime)', () async {
      final ranges = <String?>[];
      final body = ascii.encode(
        '#EXTM3U\n# ${'x' * 4096}\n#EXTINF:10,\nopening.ts\n#EXT-X-ENDLIST\n',
      );
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path == '/opening.ts') return _segment();
          final range = request.headers['range'];
          ranges.add(range);
          return _partial(
            range == _sniffRange ? body.sublist(0, 2049) : body,
            body.length,
            mime: mime,
          );
        }),
      );
      final checked = await resolver.verifyPlaybackLine(line: _line('opaque'));
      expect(checked.clientVerified, isTrue);
      expect(checked.vodSeconds, 10);
      expect(ranges, [_sniffRange, _manifestRange]);
    });
  }

  test(
    'an opaque response already at the manifest ceiling needs no replay',
    () async {
      final ranges = <String?>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.path == '/opening.ts') return _segment();
          ranges.add(request.headers['range']);
          return http.Response(
            '$_opening#'.padRight(_limit + 1, 'x'),
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }),
      );
      final checked = await resolver.verifyPlaybackLine(line: _line('opaque'));
      expect(checked.clientVerified, isTrue);
      expect(checked.vodSeconds, isNull);
      expect(ranges, [_sniffRange]);
    },
  );

  test(
    'a cancelled request never dispatches a retry to a late client',
    () async {
      final token = RulePlaybackCancellationToken();
      final ranges = <String?>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          ranges.add(request.headers['range']);
          token.cancel();
          return http.Response('', 416);
        }),
      );
      final original = _line('long.m3u8');
      final checked = await resolver.verifyPlaybackLine(
        line: original,
        cancellationToken: token,
      );
      expect(checked, same(original));
      expect(ranges, [_manifestRange]);
    },
  );
}
