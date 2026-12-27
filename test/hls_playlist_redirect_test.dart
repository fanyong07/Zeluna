import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _entry = 'https://media.example/entry/master.m3u8';
const _master =
    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=1280x720\n'
    'sub/playlist.m3u8\n';
const _playlist =
    '#EXTM3U\n#EXT-X-TARGETDURATION:12\n'
    '#EXT-X-KEY:METHOD=AES-128,URI="../opening.bin"\n'
    '#EXTINF:12,\nstart.ts?part=one\n#EXT-X-ENDLIST\n';
const _headers = {
  'X-AppId': 'fixture',
  'X-Playback-Token': 'fixture',
  'Referer': 'https://media.example/watch/',
};

class _Site {
  _Site(this.serve) {
    final client = MockClient((request) async {
      requests.add(request);
      return serve(request.url);
    });
    resolver = RulePlaybackResolver(
      client: client,
      drpyPublicClient: client,
      drpyRuntime: DrpyRuntime(
        addressLookup: (host) async => host == 'unresolved.example'
            ? []
            : [InternetAddress('93.184.216.34')],
      ),
    );
    addTearDown(resolver.clearCaches);
  }

  final http.Response Function(Uri) serve;
  final requests = <http.Request>[];
  late final RulePlaybackResolver resolver;

  Future<PlaybackLine> probe({
    bool publicOnly = false,
    bool refresh = false,
    bool enrich = false,
  }) => resolver.verifyPlaybackLine(
    line: PlaybackLine(
      id: 'fixture',
      episodeId: 1,
      providerId: 'test',
      providerName: 'test',
      title: '01',
      quality: '1080p',
      format: 'hls',
      url: _entry,
      publicHttpOnly: publicOnly,
      available: false,
      requiresClientProbe: true,
      headers: publicOnly ? const {} : _headers,
      sourceInventoryId: publicOnly
          ? 'registered:0123456789abcdef01234567'
          : '',
    ),
    enrichMetadata: enrich,
    forceRefresh: refresh,
  );

  void checkOrigin(PlaybackLine line, {bool publicOnly = false}) {
    expect(line.available && line.clientVerified, isTrue);
    expect(line.url, _entry);
    expect(line.headers, publicOnly ? const <String, String>{} : _headers);
    expect(line.publicHttpOnly, publicOnly);
    expect(resolver.vodForNativeOpen(line), isNull);
  }
}

http.Response _move(String to, [int status = 302]) =>
    http.Response('', status, headers: {'location': to});

http.Response _list(String text) => http.Response.bytes(
  utf8.encode(text),
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

http.Response _resource(Uri url, {int length = 16}) =>
    switch (url.pathSegments.last) {
      'opening.bin' => http.Response.bytes(List.filled(length, 0), 206),
      'start.ts' => http.Response.bytes(
        List.generate(512, (index) => (index * 73) & 255),
        206,
      ),
      _ => http.Response('', 404),
    };

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final status in [301, 302, 303, 307, 308]) {
    test(
      'HTTP $status resolves both playlists from their own final locations',
      () async {
        final site = _Site(
          (url) => switch (url.path) {
            '/entry/master.m3u8' => _move('../a/master.m3u8', status),
            '/a/master.m3u8' => _list(_master),
            '/a/sub/playlist.m3u8' => _move(
              '../../b/sub/list.m3u8?trial',
              status,
            ),
            '/b/sub/list.m3u8' => _list(_playlist),
            _ => _resource(url),
          },
        );
        final line = await site.probe(enrich: status.isOdd);
        expect(site.requests.map((r) => r.url.path), [
          '/entry/master.m3u8',
          '/a/master.m3u8',
          '/a/sub/playlist.m3u8',
          '/b/sub/list.m3u8',
          '/b/opening.bin',
          '/b/sub/start.ts',
        ]);
        expect(site.requests[4].url.hasQuery, isFalse);
        expect(site.requests.last.url.query, 'part=one');
        for (final request in site.requests) {
          for (final e in _headers.entries) {
            expect(request.headers[e.key], e.value);
          }
        }
        site.checkOrigin(line);
        expect(line.videoWidth, 1280);
        expect(line.videoHeight, 720);
      },
    );
  }

  for (final movedChild in [false, true]) {
    test(
      'temporary catalogue redirect is probed afresh, child=$movedChild',
      () async {
        var generation = 0;
        final site = _Site((url) {
          if (url.toString() == _entry && movedChild) return _list(_master);
          if (url.path.startsWith('/entry/')) {
            return _move('/v$generation/sub/list.m3u8');
          }
          if (url.path.endsWith('.m3u8')) return _list(_playlist);
          return _resource(url);
        });
        for (generation = 1; generation <= 2; generation++) {
          site.requests.clear();
          final line = await site.probe(
            publicOnly: true,
            refresh: generation > 1,
          );
          site.checkOrigin(line, publicOnly: true);
          expect(site.requests.map((r) => r.url.path), [
            '/entry/master.m3u8',
            if (movedChild) '/entry/sub/playlist.m3u8',
            '/v$generation/sub/list.m3u8',
            '/v$generation/opening.bin',
            '/v$generation/sub/start.ts',
          ]);
        }
      },
    );
  }

  for (final next in ['mirror.example', 'media.example:8443']) {
    test(
      'origin-bound headers stay stripped after a bounce via $next',
      () async {
        final site = _Site(
          (url) => switch (url.path) {
            '/entry/master.m3u8' => _move('https://$next/relay.m3u8'),
            '/relay.m3u8' => _move('https://media.example/v/sub/list.m3u8'),
            '/v/sub/list.m3u8' => _list(_playlist),
            _ => _resource(url),
          },
        );
        final line = await site.probe();
        site.checkOrigin(line);
        expect(site.requests.length, 5);
        for (final r in site.requests.skip(1)) {
          expect(r.headers['x-appid'], isNull);
          expect(r.headers['x-playback-token'], isNull);
          expect(r.headers['referer'], _headers['Referer']);
        }
      },
    );
  }

  test('a usable stale directory cannot mask a bad opening response', () async {
    final site = _Site(
      (url) => switch (url.path) {
        '/entry/master.m3u8' => _move('/v/sub/list.m3u8'),
        '/v/sub/list.m3u8' => _list(_playlist),
        _ => _resource(url, length: url.path == '/v/opening.bin' ? 33 : 16),
      },
    );
    final line = await site.probe();
    expect(line.available, isFalse);
    expect(site.requests.last.url.path, '/v/opening.bin');
    expect(site.requests.length, 3);
  });

  test(
    'the public-only resolver still checks each hop before sending',
    () async {
      final site = _Site(
        (url) => _move('https://unresolved.example/next.m3u8'),
      );
      final line = await site.probe(publicOnly: true);
      expect(line.available, isFalse);
      expect(site.requests.length, 1);
    },
  );
}
