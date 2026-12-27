import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _master =
    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=1920x1080\nmedia.m3u8\n';
const _media =
    '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
    '#EXTINF:10,\nfirst.ts\n#EXTINF:10,\nnext.ts\n#EXT-X-ENDLIST\n';

class _Catalog {
  _Catalog({this.extra = const {}, this.body = _media});
  final Map<String, String> extra;
  final String body;
  final requests = <String>[];
  late final resolver = RulePlaybackResolver(
    drpyRuntime: DrpyRuntime(
      addressLookup: (_) async => [InternetAddress('93.184.216.34')],
    ),
    drpyPublicClient: MockClient((request) async {
      final path = request.url.path;
      requests.add(path);
      if (path.endsWith('.ts')) {
        return http.Response.bytes(
          List.filled(188 * 2, 0)
            ..[0] = 0x47
            ..[188] = 0x47,
          206,
          request: request,
          headers: {'content-type': 'video/mp2t'},
        );
      }
      final date = DateTime.now().toUtc();
      final root = path == '/master.m3u8';
      return http.Response.bytes(
        utf8.encode(root ? _master : body),
        200,
        request: request,
        headers: {
          'content-type': 'application/vnd.apple.mpegurl',
          'cache-control': 'max-age=1800',
          'date': HttpDate.format(date),
          'expires': HttpDate.format(date.add(const Duration(minutes: 30))),
          if (!root) ...extra,
        },
      );
    }),
  );

  Future<PlaybackLine> lookup({
    bool registered = true,
    Map<String, String> headers = const {},
  }) => resolver.verifyPlaybackLine(
    line: PlaybackLine(
      id: 'r',
      episodeId: 1,
      providerId: 'test',
      providerName: 'test',
      title: '01',
      quality: '1080p',
      format: 'hls',
      url: 'https://video.example.test/master.m3u8',
      publicHttpOnly: true,
      available: false,
      requiresClientProbe: true,
      headers: headers,
      sourceInventoryId: registered
          ? 'registered:0123456789abcdef01234567'
          : '',
    ),
    enrichMetadata: false,
  );
}

void main() {
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final redirect in [false, true]) {
      test(
        '$platform keeps a public rule address refusal separate from bad media (redirect=$redirect)',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          var sent = 0;
          final resolver = RulePlaybackResolver(
            drpyRuntime: DrpyRuntime(
              addressLookup: (host) async => [
                InternetAddress('93.184.216.34'),
                if (!redirect || host == 'next.example.test')
                  InternetAddress('198.18.0.2'),
              ],
            ),
            drpyPublicClient: MockClient((request) async {
              sent++;
              return http.Response(
                '',
                302,
                headers: {'location': 'https://next.example.test/video.ts'},
              );
            }),
          );
          addTearDown(resolver.clearCaches);
          final result = await resolver.verifyPlaybackLine(
            line: const PlaybackLine(
              id: 'policy',
              episodeId: 1,
              providerId: 'test',
              providerName: 'test',
              title: '01',
              quality: '',
              format: 'ts',
              url: 'https://media.example.test/video.ts',
              publicHttpOnly: true,
              available: false,
              requiresClientProbe: true,
            ),
          );
          expect(sent, redirect ? 1 : 0);
          expect(result.available, isFalse);
          expect(result.clientVerified, isFalse);
          expect(result.url, isNull);
          expect(result.requiresClientProbe, isFalse);
          expect(result.sourceErrorCategory, 'policy');
          expect(result.message, contains('网络策略'));
          expect(result.message, isNot(contains('198.18')));
          expect(result.message, isNot(contains('example.test')));
        },
      );
    }
  }

  test(
    'verified catalogue transfers root and rendition exactly once to its own strict Windows worker',
    () async {
      final site = _Catalog();
      addTearDown(site.resolver.clearCaches);
      final line = await site.lookup();
      expect(
        line.available && line.clientVerified && line.publicHttpOnly,
        isTrue,
      );
      expect(site.requests, ['/master.m3u8', '/media.m3u8', '/first.ts']);
      final plan = site.resolver.takeVerifiedVod(line);
      expect(plan, isNotNull);
      expect(site.resolver.takeVerifiedVod(line), isNull);
      if (!Platform.isWindows) return;
      final transport = NativeMediaTransport();
      addTearDown(transport.dispose);
      final media = await transport.prepare(
        line.url!,
        headers: line.headers,
        publicHttpOnly: true,
        readAheadPublicHls: true,
        verifiedVod: plan,
      );
      final root = Uri.parse(media.uri);
      final first = await http.get(root);
      expect(first.statusCode, 200);
      expect((await http.get(root)).bodyBytes, first.bodyBytes);
      final child = Uri.parse(const LineSplitter().convert(first.body).last);
      expect(child.origin, root.origin);
      final rendition = await http.get(child);
      expect(rendition.statusCode, 200);
      expect(rendition.body, isNot(contains('example.test')));
      expect(rendition.body, contains('#EXT-X-ENDLIST'));
      expect(site.requests.length, 3);
    },
  );

  test(
    'a measured line keeps its single HLS handoff through inventory replacement',
    () async {
      final site = _Catalog();
      addTearDown(site.resolver.clearCaches);
      final measured = await site.lookup();
      final task = measured.withEvidence(
        outcome: ClientProbeOutcome.retryable,
        aliasesAttempted: 4,
      );
      final visible = mergePlaybackLineSnapshot(
        currentLines: [task],
        snapshotLines: [measured],
        authoritative: true,
      ).single;
      expect(visible.aliasesAttempted, 4);
      expect(visible.clientVerified, isTrue);
      expect(site.resolver.vodForNativeOpen(task), isNull);
      expect(site.resolver.takeVerifiedVod(visible), isNotNull);
      expect(site.resolver.takeVerifiedVod(measured), isNull);
      expect(site.resolver.takeVerifiedVod(visible), isNull);
    },
  );

  test(
    'media enrichment retains its own proof, never the donor or a second body',
    () async {
      final site = _Catalog();
      final peer = _Catalog();
      addTearDown(site.resolver.clearCaches);
      addTearDown(peer.resolver.clearCaches);
      final line = await site.lookup();
      final donor = (await peer.lookup()).withEvidence(videoWidth: 1728);
      final enriched = mergePlaybackLineMediaMetadata(
        current: line,
        metadata: donor,
      ).withEvidence(latency: const Duration(milliseconds: 91));
      expect(enriched.videoWidth, 1728);
      expect(peer.resolver.vodForNativeOpen(enriched), isNull);
      expect(site.resolver.takeVerifiedVod(enriched), isNotNull);
      expect(site.resolver.takeVerifiedVod(line), isNull);
      expect(peer.resolver.takeVerifiedVod(donor), isNotNull);
    },
  );

  test(
    'new probe, rendition, live, rejection and scope cannot inherit an earlier HLS body',
    () async {
      final site = _Catalog();
      addTearDown(site.resolver.clearCaches);
      final line = await site.lookup();
      for (final other in [
        line.withEvidence(outcome: ClientProbeOutcome.passed),
        line.withEvidence(outcome: ClientProbeOutcome.retryable),
        line.withEvidence(outcome: ClientProbeOutcome.rejected),
        line.withEvidence(replaceRendition: true),
        line.withEvidence(isLive: true),
        line.withEvidence(format: 'mp4'),
        line.withEvidence(cacheState: 'stale'),
        line.withEvidence(expiresAt: DateTime.utc(2000)),
      ]) {
        expect(site.resolver.vodForNativeOpen(other), isNull);
      }
      final copy = line.withEvidence(quality: 'HD');
      site.resolver.clearCaches();
      expect(site.resolver.vodForNativeOpen(copy), isNull);
      expect(site.resolver.vodForNativeOpen(line), isNull);
    },
  );

  test('next opening and actual open share one strict line identity', () async {
    final site = _Catalog();
    addTearDown(site.resolver.clearCaches);
    final line = await site.lookup();
    expect(line.adaptive, isTrue);
    final prep = site.resolver.vodForNativeOpen(line, openingOnly: true);
    expect(prep?.supportsOpening, isTrue);
    expect(site.resolver.takeVerifiedVod(line), isNull);
    final next = site.resolver.vodForNativeOpen(line);
    expect(next?.identity, same(prep!.identity));
    expect(next?.opening, isNull);
    expect(next?.supportsOpening, isTrue);
    expect(site.requests, ['/master.m3u8', '/media.m3u8', '/first.ts']);
    site.resolver.clearCaches();
    expect(site.resolver.vodForNativeOpen(line, openingOnly: true), isNull);
  });

  test('skipped openings preserve the ordinary one-shot probe', () async {
    for (final body in [
      _media.replaceFirst('#EXTINF:10,\nnext.ts\n', ''),
      _media.replaceFirst('#EXTINF', '#EXT-X-DISCONTINUITY\n#EXTINF'),
    ]) {
      final site = _Catalog(body: body);
      addTearDown(site.resolver.clearCaches);
      final line = await site.lookup();
      expect(line.clientVerified, isTrue);
      expect(site.resolver.vodForNativeOpen(line, openingOnly: true), isNull);
      expect(site.resolver.takeVerifiedVod(line), isNotNull);
    }
  });

  test(
    'strict handoff cannot cross policy or survive a cleared scope',
    () async {
      final site = _Catalog();
      addTearDown(site.resolver.clearCaches);
      final line = await site.lookup();
      final start = site.resolver.vodForNativeOpen(line);
      expect(start, isNotNull);
      expect(start!.move(Uri.parse(line.url!), line.headers), isNull);
      site.resolver.clearCaches();
      expect(site.resolver.vodForNativeOpen(line), isNull);
    },
  );

  test(
    'an unrelated public rule does not receive a catalogue capability',
    () async {
      final site = _Catalog();
      addTearDown(site.resolver.clearCaches);
      final result = await site.lookup(registered: false);
      expect(result.clientVerified, isTrue);
      expect(site.resolver.vodForNativeOpen(result), isNull);
    },
  );

  test('a live child cannot cross the verified VOD handoff', () async {
    final site = _Catalog(body: _media.replaceFirst('#EXT-X-ENDLIST', ''));
    addTearDown(site.resolver.clearCaches);
    final line = await site.lookup();
    expect(line.clientVerified, isTrue);
    expect(site.resolver.vodForNativeOpen(line), isNull);
  });

  for (final (i, extra) in <Map<String, String>>[
    {'cache-control': 'no-store'},
    {'cache-control': 'max-age=1800, private'},
    {'cache-control': 'max-age=1800, no-cache'},
    {'cache-control': 'max-age=1800, max-age=3600'},
    {'cache-control': 'max-age=1800, custom=1'},
    {'cache-control': 'max-age=3'},
    {'age': '1799'},
    {'age': '-1'},
    {'age': 'bad'},
    {'date': 'Sun, 06 Nov 1994 08:49:37 GMT'},
    {'date': 'bad'},
    {'expires': 'Thu, 01 Jan 1970 00:00:00 GMT'},
    {'vary': 'Origin'},
    {'set-cookie': 'fixture=1'},
  ].indexed) {
    test('a restricted or stale child rejects the whole handoff #$i', () async {
      final site = _Catalog(extra: extra);
      addTearDown(site.resolver.clearCaches);
      final line = await site.lookup();
      expect(line.clientVerified, isTrue);
      expect(site.resolver.vodForNativeOpen(line), isNull);
    });
  }
}
