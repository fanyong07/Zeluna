import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/verified_vod_manifests.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final _root = Uri.parse('https://video.example.test/master.m3u8');
final _headers = effectiveMediaRequestHeaders(const {}, catalogHls: true);
const _master =
    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080\n'
    'hd/index.m3u8\n';
const _media =
    '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
    '#EXTINF:10,\nscene01.ts\n#EXTINF:10,\nscene02.ts\n'
    '#EXT-X-DISCONTINUITY\n#EXTINF:5,\n/ads/promo.ts\n'
    '#EXT-X-DISCONTINUITY\n#EXTINF:10,\nscene03.ts\n'
    '#EXTINF:10,\nscene04.ts\n#EXT-X-ENDLIST\n';

class _Site {
  final requests = <String>[];
  String media = _media;
  String policy = 'public';

  Future<http.Response> send(http.Request request) async {
    final path = request.url.path;
    requests.add(path);
    if (path.endsWith('.ts')) {
      return http.Response.bytes(
        List.filled(376, 0)
          ..[0] = 0x47
          ..[188] = 0x47,
        206,
        request: request,
        headers: {'content-type': 'video/mp2t'},
      );
    }
    return http.Response(
      request.url == _root ? _master : media,
      200,
      request: request,
      headers: {
        'content-type': 'application/vnd.apple.mpegurl',
        'cache-control': request.url == _root ? 'public' : policy,
      },
    );
  }

  Future<VerifiedVodManifests?> verify() async {
    final resolver = RulePlaybackResolver(
      drpyRuntime: DrpyRuntime(
        addressLookup: (_) async => [InternetAddress('93.184.216.34')],
      ),
      drpyPublicClient: MockClient(send),
    );
    addTearDown(resolver.clearCaches);
    final line = await resolver.verifyPlaybackLine(
      line: PlaybackLine(
        id: 'fixture',
        episodeId: 1,
        providerId: 'test',
        providerName: 'test',
        title: '01',
        quality: '1080p',
        format: 'hls',
        url: _root.toString(),
        publicHttpOnly: true,
        available: false,
        requiresClientProbe: true,
        sourceInventoryId: 'registered:0123456789abcdef01234567',
      ),
      enrichMetadata: false,
    );
    expect(line.clientVerified, isTrue);
    expect(line.videoHeight, 1080);
    final plan = resolver.vodForNativeOpen(line);
    expect(resolver.takeVerifiedVod(line), isNull);
    return plan;
  }

  Future<Uri> open(
    VerifiedVodManifests plan, {
    bool strict = true,
    Map<String, String>? headers,
  }) async {
    final bridge = await NativeMediaBridge.start(
      _root,
      headers: headers ?? _headers,
      publicHttpOnly: strict,
      manifestOnly: true,
      verifiedVod: plan,
      clientFactory: () => MockClient(send),
    );
    addTearDown(bridge.dispose);
    return bridge.uri;
  }
}

// A valid prefix response warms the connection. Its bytes deliberately do
// not match a known break, so every entry must remain in the playlist.
class _OpeningSite extends _Site {
  _OpeningSite({double first = 4.0}) {
    final text = StringBuffer('#EXTM3U\n#EXT-X-TARGETDURATION:8\n');
    for (final (i, n) in [10, 5, 21, 4, 25].indexed) {
      text.writeln('#EXT-X-DISCONTINUITY');
      for (var j = 0; j < n; j++) {
        final seconds = switch (i) {
          1 => [5.567, 2.933, 5.700, 3.333, 1.533][j],
          3 => [6.667, 2.133, 3.233, 5.433][j],
          _ => i == 0 && j == 0 ? first : 4.0,
        };
        text.writeln('#EXTINF:$seconds,');
        text.writeln(i == 0 && j < 2 ? 'first.ts' : 's-$i-$j.ts');
      }
    }
    media = (text..writeln('#EXT-X-ENDLIST')).toString();
  }

  final warmed = <int>{};
  final gets = <int>[];
  final missing = <bool>[];
  int status = 206;
  bool validProof = true;
  bool closing = false;
  bool html = false;
  Completer<void>? pending;
  final started = Completer<void>();
  String interval = 'bytes 0-375/376';

  Future<List<Uri>> playlist({bool resume = false}) async {
    final verified = (await verify())!;
    expect(verified.hasVerifiedRendition, isTrue);
    var serial = 0;
    final bridge = await NativeMediaBridge.start(
      _root,
      headers: _headers,
      publicHttpOnly: true,
      manifestOnly: true,
      reuseOpeningConnection: true,
      resumePosition: resume ? const Duration(seconds: 6) : Duration.zero,
      verifiedVod: verified,
      onFailure: (failure) => missing.add(failure.openingMissing),
      clientFactory: () {
        final id = ++serial;
        return MockClient((request) async {
          if (request.headers['range'] == 'bytes=0-8191') {
            if (!validProof) return http.Response('', 404);
            warmed.add(id);
            return http.Response.bytes(
              List.filled(8192, 0),
              206,
              request: request,
              headers: {
                'content-range': 'bytes 0-8191/9999',
                if (closing) 'connection': 'close',
              },
            );
          }
          expect(request.url, _root.resolve('hd/first.ts'));
          gets.add(id);
          if (gets.length == 1) {
            started.complete();
            await pending?.future;
          }
          return http.Response.bytes(
            html
                ? utf8.encode('<html>Forbidden</html>')
                : List.filled(376, 0x47),
            status,
            request: request,
            headers: {
              if (status == 206) 'content-range': interval,
              'content-type': 'video/mp2t',
              'cache-control': 'no-store',
            },
          );
        });
      },
    );
    addTearDown(bridge.dispose);
    final root = await http.get(bridge.uri);
    final child = Uri.parse(const LineSplitter().convert(root.body).last);
    expect(child.origin, bridge.uri.origin);
    final media = await http.get(child);
    expect(media.statusCode, 200);
    return const LineSplitter()
        .convert(media.body)
        .where((s) => !s.startsWith('#'))
        .map(Uri.parse)
        .toList();
  }
}

void main() {
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  });
  const range = {'Range': 'bytes=0-'};
  group('opening connection', () {
    test('only the first occurrence reuses an idle client on demand', () async {
      final site = _OpeningSite();
      final entries = await site.playlist();
      expect(entries, hasLength(65));
      expect(site.warmed, isNotEmpty);
      expect(site.gets, isEmpty);
      expect(entries.first.host, '127.0.0.1');
      expect(entries[1], _root.resolve('hd/first.ts'));
      expect(entries.skip(1).every((e) => e.origin == _root.origin), isTrue);
      final result = await http.get(entries.first, headers: range);
      expect(result.statusCode, 206);
      expect(result.bodyBytes, hasLength(376));
      expect(site.gets, hasLength(1));
      expect(site.warmed, contains(site.gets.single));
      site.status = 200;
      expect((await http.get(entries.first)).statusCode, 200);
      expect(site.gets, hasLength(2));
      expect(site.missing, isEmpty);
    });

    test('short segment, failed prefix and resume stay direct', () async {
      for (final (site, resume) in [
        (_OpeningSite(first: 3), false),
        (_OpeningSite()..validProof = false, false),
        (_OpeningSite()..closing = true, false),
        (_OpeningSite(), true),
      ]) {
        final entries = await site.playlist(resume: resume);
        expect(entries.first, _root.resolve('hd/first.ts'));
        expect(site.gets, isEmpty);
      }
    });

    test('a replacement GET still needs the opening bytes', () async {
      final held = Completer<void>();
      final site = _OpeningSite()
        ..pending = held
        ..status = 404;
      final first = (await site.playlist()).first;
      expect(first.host, '127.0.0.1');
      final client = http.Client();
      final abandoned = client.get(first, headers: range);
      abandoned.ignore();
      try {
        await site.started.future;
        client.close();
        final retry = await http.get(first, headers: range);
        expect(retry.statusCode, 404);
        expect(site.missing, [true]);
      } finally {
        held.complete();
        client.close();
      }
    });

    test('a missing or malformed first response fences this open', () async {
      for (final site in [
        _OpeningSite()..status = 404,
        _OpeningSite()
          ..status = 200
          ..html = true,
        _OpeningSite()..interval = 'bytes 376-751/752',
      ]) {
        final first = (await site.playlist()).first;
        expect(first.host, '127.0.0.1');
        final result = await http.get(first, headers: range);
        expect(result.statusCode, greaterThanOrEqualTo(400));
        expect(site.missing, [true]);
        expect(site.gets, hasLength(1));
      }
    });
  });
  test(
    'duration hint follows only a complete verified media handoff',
    () async {
      final site = _Site();
      final plan = (await site.verify())!;
      expect(plan.leadSeconds, 10);
      expect(plan.supportsOpening, isFalse);
      final moved = plan.move(_root, _headers, publicHttpOnly: true)!;
      expect(plan.leadSeconds, 0);
      expect(moved.leadSeconds, 10);
      expect(moved.take(_root, _headers), isNotNull);
      expect(moved.take(_root.resolve('hd/index.m3u8'), _headers), isNotNull);
      expect(moved.leadSeconds, 0);
      expect(plan.identity.recheck(_root, _headers)!.leadSeconds, 0);
    },
  );

  test(
    'Android hands off both playlists and keeps cleaned segments direct',
    () async {
      final site = _Site();
      final plan = (await site.verify())!;
      expect(site.requests, [
        '/master.m3u8',
        '/hd/index.m3u8',
        '/hd/scene01.ts',
      ]);
      site.requests.clear();
      final root = await site.open(plan);
      expect(plan.move(_root, _headers, publicHttpOnly: true), isNull);
      final first = await http.get(root, headers: range);
      expect(first.headers['cache-control'], 'no-store');
      expect(first.body, contains('1920x1080'));
      expect((await http.get(root, headers: range)).body, first.body);
      final child = Uri.parse(const LineSplitter().convert(first.body).last);
      expect(child.origin, root.origin);
      final rendition = await http.get(child, headers: range);
      expect(rendition.body, isNot(contains('promo')));
      expect(
        rendition.body,
        contains(_root.resolve('hd/scene03.ts').toString()),
      );
      expect(site.requests, isEmpty);
      await http.get(child, headers: range);
      expect(site.requests, ['/hd/index.m3u8']);
    },
  );

  test('a fresh master lookup discards the previous child', () async {
    final site = _Site();
    final root = await site.open((await site.verify())!);
    site.requests.clear();
    await http.get(root, headers: range);
    site.media = _media.replaceFirst('scene01.ts', 'updated.ts');
    final fresh = await http.get(root);
    final child = Uri.parse(const LineSplitter().convert(fresh.body).last);
    expect((await http.get(child)).body, contains('updated.ts'));
    expect(site.requests, ['/master.m3u8', '/hd/index.m3u8']);
  });

  test(
    'changed headers, trust or conditional reads cannot adopt a body',
    () async {
      final site = _Site();
      final plan = (await site.verify())!;
      site.requests.clear();
      await http.get(await site.open(plan, strict: false));
      await http.get(
        await site.open(plan, headers: {..._headers, 'User-Agent': 'other'}),
      );
      final root = await site.open(plan);
      await http.get(root, headers: {'If-Range': '"other"', ...range});
      await http.get(root, headers: range);
      expect(site.requests, List.filled(4, '/master.m3u8'));
    },
  );

  for (final segment in ['scene01.ts', 'scene04.ts']) {
    test('only the master survives a query on $segment', () async {
      final site = _Site()
        ..media = _media.replaceFirst(segment, '$segment?v=probe');
      final plan = await site.verify();
      expect(plan, isNotNull);
      expect(plan!.supportsOpening, isFalse);
      expect(plan.opening, isNull);
      expect(plan.leadSeconds, 0);
      expect(plan.identity.openingSeconds, 0);
      expect(plan.take(_root.resolve('hd/index.m3u8'), _headers), isNull);
      site.requests.clear();
      final root = await site.open(plan);
      final first = await http.get(root, headers: range);
      expect(first.body, isNot(contains('?')));
      expect(first.body, contains('1920x1080'));
      expect((await http.get(root, headers: range)).body, first.body);
      expect(site.requests, isEmpty);
      site.media = _media.replaceFirst(segment, '$segment?v=current');
      final child = Uri.parse(const LineSplitter().convert(first.body).last);
      expect(child.origin, root.origin);
      final fresh = await http.get(child, headers: range);
      expect(site.requests, ['/hd/index.m3u8']);
      expect(fresh.body, isNot(contains('probe')));
      expect(fresh.body, isNot(contains('/ads/')));
      final uri = Uri.parse(
        const LineSplitter()
            .convert(fresh.body)
            .singleWhere((line) => line.contains(segment)),
      );
      expect(uri, _root.resolve('hd/$segment?v=current'));
      // Stand in for the native decoder, which reads segments directly.
      final decoder = MockClient(site.send);
      addTearDown(decoder.close);
      await decoder.get(uri);
      expect(site.requests, ['/hd/index.m3u8', '/hd/$segment']);
      await http.get(root, headers: range);
      expect(site.requests.last, '/master.m3u8');
    });
  }

  test('the original master is the only reusable data', () {
    VerifiedVodManifests? probe({
      String master = _master,
      String child = 'hd/index.m3u8',
      bool signedRoot = false,
      bool strict = true,
      bool expired = false,
      bool redirected = false,
      bool credentials = false,
      bool direct = false,
    }) {
      final root = signedRoot ? _root.replace(query: 'v=one') : _root;
      final media = direct ? root : root.resolve(child);
      final headers = {
        ..._headers,
        if (credentials) 'Authorization': 'fixture',
      };
      http.StreamedResponse response(Uri uri) => http.StreamedResponse(
        const Stream.empty(),
        200,
        request: http.Request('GET', uri)..headers.addAll(headers),
        isRedirect: redirected && uri == media,
      );
      final queried = utf8.encode(
        _media.replaceFirst('scene01.ts', 'scene01.ts?v=probe'),
      );
      return VerifiedVodManifests.fromProbe(
        root: root,
        headers: headers,
        started: expired ? DateTime.utc(2000) : DateTime.now(),
        publicHttpOnly: strict,
        response: response(root),
        bytes: direct
            ? queried
            : utf8.encode(master.replaceFirst('hd/index.m3u8', child)),
        verifiedSegment: media.resolve('scene01.ts?v=probe'),
        child: direct
            ? null
            : (uri: media, response: response(media), bytes: queried),
      );
    }

    final plan = probe()!;
    expect(plan.take(_root, _headers), _master);
    expect(plan.bodyExpiry, isNull);
    expect(plan.takeOpeningSegment(), isNull);
    expect(probe(signedRoot: true), isNull);
    expect(probe(child: 'hd/index.m3u8?v=one'), isNull);
    expect(probe(child: 'https://other.example.test/index.m3u8'), isNull);
    expect(
      probe(master: '$_master#EXT-X-STREAM-INF:BANDWIDTH=1\nlo.m3u8\n'),
      isNull,
    );
    expect(
      probe(master: _master.replaceFirst('BANDWIDTH', 'NAME="x?q",BANDWIDTH')),
      isNull,
    );
    expect(probe(strict: false), isNull);
    expect(probe(expired: true), isNull);
    expect(probe(redirected: true), isNull);
    expect(probe(credentials: true), isNull);
    expect(probe(direct: true), isNull);
  });

  test(
    'master-only reuse never relaxes origin, freshness or VOD checks',
    () async {
      final queried = _media.replaceFirst('scene04.ts', 'scene04.ts?v=probe');
      for (final policy in ['no-store', 'private', 'max-age=0']) {
        for (final body in [_media, queried]) {
          final site = _Site()
            ..policy = policy
            ..media = body;
          expect(await site.verify(), isNull);
        }
      }
      for (final bad in [
        'https://other.example.test/scene04.ts?v=probe',
        'http://video.example.test/scene04.ts?v=probe',
        'https://user@video.example.test/scene04.ts?v=probe',
        'scene04.ts?v=probe#fragment',
        'another.m3u8?v=probe',
        '/api/v3/playlist/scene04.ts?v=probe',
      ]) {
        final site = _Site()
          ..media = _media
              .replaceFirst('scene01.ts', 'scene01.ts?v=probe')
              .replaceFirst('scene04.ts', bad);
        expect(await site.verify(), isNull);
      }
      final live = _Site()..media = queried.replaceFirst('#EXT-X-ENDLIST', '');
      expect(await live.verify(), isNull);
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(await (_Site()..media = queried).verify(), isNull);
    },
  );
}
