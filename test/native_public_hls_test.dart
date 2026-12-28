import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/playback/verified_vod_manifests.dart';
import 'package:anime/src/player/video/media_transport_failure.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:anime/src/player/video/segment_backoff.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('105 policy denials in 29s consume a single origin window', () {
    var now = DateTime.utc(2026, 12, 16);
    final start = now;
    final denied = SegmentBackoff(now: () => now);
    const failure = MediaTransportFailure(
      MediaTransportFailureKind.policy,
      manifest: false,
    );
    final uri = Uri.https('a.example', '/film/1.ts');
    var attempts = 0;
    for (var i = 0; i < 105; i++) {
      now = start.add(Duration(milliseconds: 28207 * i ~/ 104));
      if (denied.isBlocked(uri.resolve('$i.ts'))) continue;
      attempts++;
      denied.record(uri, failure);
    }
    expect(attempts, 1);
    expect(denied.isBlocked(uri.replace(host: 'b.example')), isFalse);
    now = start.add(const Duration(seconds: 31));
    expect(denied.isBlocked(uri), isFalse);
  });

  test('a missing segment and a retry-after are not treated alike', () {
    var now = DateTime.utc(2026, 12, 16);
    final denied = SegmentBackoff(now: () => now);
    final uri = Uri.https('a.example', '/1.ts');
    MediaTransportFailure status(int code) => MediaTransportFailure(
      MediaTransportFailureKind.http,
      manifest: false,
      status: code,
    );
    denied.record(uri, status(404));
    expect(denied.isBlocked(uri), isFalse);
    denied.record(uri, status(503), retryAfter: '120');
    denied.record(uri, status(403));
    now = now.add(const Duration(seconds: 119));
    expect(denied.isBlocked(uri), isTrue);
    now = now.add(const Duration(seconds: 2));
    expect(denied.isBlocked(uri), isFalse);
    denied.record(uri, status(503), retryAfter: 'Wed,');
    expect(denied.isBlocked(uri), isTrue);
    denied.record(
      uri,
      status(429),
      retryAfter: HttpDate.format(now.add(const Duration(minutes: 3))),
    );
    now = now.add(const Duration(minutes: 2));
    expect(denied.isBlocked(uri), isTrue);
  });

  test(
    'only a successful requested read can restore an origin after cooling',
    () {
      var now = DateTime.utc(2026, 12, 16);
      final backoff = SegmentBackoff(now: () => now);
      final a = Uri.https('a.example', '/1.ts');
      final b = a.replace(host: 'b.example');
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.http,
        manifest: false,
        status: 503,
      );
      backoff.record(a, failure, retryAfter: '90');
      expect(backoff.canPrefetch(a), isFalse);
      expect(backoff.canPrefetch(b), isTrue);
      backoff.recordSuccess(a);
      expect(backoff.isBlocked(a), isTrue);
      now = now.add(const Duration(seconds: 91));
      expect(backoff.isBlocked(a), isFalse);
      backoff.recordSuccess(b);
      expect(backoff.canPrefetch(a), isFalse);
      backoff.recordSuccess(a.resolve('2.ts'));
      expect(backoff.canPrefetch(a), isTrue);
    },
  );

  // The public segment reader is only enabled by the Windows media engine.
  if (!Platform.isWindows) return;
  final counts = <String, int>{};
  final failures = <MediaTransportFailure>[];
  late http.Client local;
  setUp(() {
    counts.clear();
    failures.clear();
    local = http.Client();
  });
  tearDown(() => local.close());

  const pageHeaders = {
    'Origin': 'https://site.example.test',
    'Referer': 'https://site.example.test/detail/24',
  };
  const gatedUrl = 'https://cdn.example.test/series.m3u8';
  test(
    'verified public catalogue retains a matching HTTPS Origin upstream only',
    () async {
      final transport = NativeMediaTransport();
      addTearDown(transport.dispose);
      for (final extra in <Map<String, String>>[
        {'Referer': 'https://other.example.test/show'},
        {'Origin': 'https://site.example.test/path'},
        {'Referer': 'https://site.example.test/show?session=1'},
        {
          'Origin': 'http://site.example.test',
          'Referer': 'http://site.example.test/video',
        },
        {'X-AppId': '123'},
        {'X-Api-Key': 'test'},
        {'origin': 'https://site.example.test'},
        {},
      ]) {
        final media = await transport.prepare(
          gatedUrl,
          format: 'HLS',
          headers: {...pageHeaders, ...extra},
          readAheadPublicHls: true,
          serverVerified: true,
        );
        expect(transport.usesPublicWorker, extra.isEmpty);
        if (extra.isEmpty) {
          expect(Uri.parse(media.uri).host, '127.0.0.1');
          expect(media.httpHeaders?.containsKey('Origin'), isFalse);
          expect(media.httpHeaders?.containsKey('Referer'), isFalse);
        }
      }
    },
  );

  test(
    'public catalogue with an Origin relays its key and segments, never accepts an inbound Origin',
    () async {
      const playlist =
          '#EXTM3U\n#EXT-X-TARGETDURATION:7\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="https://keys.example.test/key"\n'
          '#EXTINF:7,\nhttps://media.example.test/a.ts\n'
          '#EXTINF:7,\nhttps://media.example.test/b.ts\n#EXT-X-ENDLIST\n';
      final seen = <String>{};
      final bridge = await NativeMediaBridge.start(
        Uri.parse(gatedUrl),
        headers: pageHeaders,
        manifestOnly: true,
        readAheadPublicHls: true,
        clientFactory: () => MockClient((req) async {
          expect(req.headers['Origin'], pageHeaders['Origin']);
          expect(req.headers['Referer'], pageHeaders['Referer']);
          seen.add(req.url.host);
          if (req.url.path.endsWith('.m3u8')) {
            return http.Response(playlist, 200);
          }
          if (req.url.path == '/key') {
            return http.Response.bytes(List.filled(16, 1), 200);
          }
          return http.Response.bytes(List.filled(376, 71), 200);
        }),
      );
      addTearDown(bridge.dispose);
      expect(
        (await local.get(bridge.uri, headers: pageHeaders)).statusCode,
        404,
      );
      expect(seen, isEmpty);
      final body = (await local.get(bridge.uri)).body;
      expect(body, isNot(contains('.example.test')));
      final key = Uri.parse(
        RegExp('URI="([^"]+)"').firstMatch(body)!.group(1)!,
      );
      expect(key.origin, bridge.uri.origin);
      expect((await local.get(key)).bodyBytes, hasLength(16));
      final first = Uri.parse(
        body.split('\n').firstWhere((l) => l.startsWith('http')),
      );
      expect(first.origin, bridge.uri.origin);
      expect((await local.get(first)).bodyBytes, hasLength(376));
      expect(
        seen,
        containsAll([
          'cdn.example.test',
          'keys.example.test',
          'media.example.test',
        ]),
      );
    },
  );

  test(
    'Origin VOD applies Retry-After to MAP media without probing another segment',
    () async {
      final bridge = await NativeMediaBridge.start(
        Uri.parse(gatedUrl),
        headers: pageHeaders,
        manifestOnly: true,
        readAheadPublicHls: true,
        onFailure: failures.add,
        clientFactory: () => MockClient((request) async {
          final path = request.url.path;
          counts.update(path, (n) => n + 1, ifAbsent: () => 1);
          if (path.endsWith('.m3u8')) {
            return http.Response(
              '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MAP:URI="init.mp4"\n'
              '#EXTINF:1,\na.m4s\n#EXTINF:1,\nb.m4s\n'
              '#EXTINF:1,\nhttps://other.example.test/c.m4s\n#EXT-X-ENDLIST\n',
              200,
            );
          }
          if (path == '/c.m4s') return http.Response.bytes([7], 200);
          return http.Response('', 429, headers: {'retry-after': '120'});
        }),
      );
      addTearDown(bridge.dispose);
      final body = (await local.get(bridge.uri)).body;
      final parts = body
          .split('\n')
          .where((s) => s.startsWith('http:'))
          .map(Uri.parse)
          .toList();
      expect(parts, hasLength(3));
      expect((await local.get(parts[0])).statusCode, greaterThanOrEqualTo(400));
      expect((await local.get(parts[2])).bodyBytes, [7]);
      expect((await local.get(parts[1])).statusCode, 403);
      expect(failures.single.status, 429);
      expect(failures.single.segmentBlocked, isTrue);
      expect(counts, {'/series.m3u8': 1, '/a.m4s': 1, '/c.m4s': 1});
    },
  );

  test(
    'Origin VOD reports requested ranges but not aliased init bytes, keys or text',
    () async {
      final seen = <String?>[];
      final bridge = await NativeMediaBridge.start(
        Uri.parse(gatedUrl),
        headers: pageHeaders,
        manifestOnly: true,
        readAheadPublicHls: true,
        clientFactory: () => MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('.m3u8')) {
            return http.Response(
              '#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
              '#EXT-X-MAP:URI="file.mp4",BYTERANGE="65536@0"\n'
              '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
              '#EXTINF:4,\n#EXT-X-BYTERANGE:65536@65536\nfile.mp4\n'
              '#EXTINF:4,\nrejected.m4s\n#EXT-X-ENDLIST\n',
              200,
            );
          }
          final range = request.headers['range'];
          seen.add(range);
          return http.Response.bytes(
            Uint8List(65536),
            range == null ? 200 : 206,
            headers: {
              'content-type': path == '/rejected.m4s'
                  ? 'text/html'
                  : 'video/mp4',
              if (range != null)
                'content-range': 'bytes ${range.substring(6)}/131072',
            },
          );
        }),
      );
      addTearDown(bridge.dispose);
      final body = (await local.get(bridge.uri)).body;
      final attrs = RegExp(
        'URI="([^"]+)"',
      ).allMatches(body).map((m) => Uri.parse(m[1]!)).toList();
      final parts = body
          .split('\n')
          .where((s) => s.startsWith('http:'))
          .map(Uri.parse)
          .toList();
      const init = 'bytes=0-65535';
      const media = 'bytes=65536-131071';
      await local.get(attrs[0], headers: {'Range': init});
      await local.get(attrs[1]);
      await local.get(parts[1]);
      expect(bridge.deliveredKiB, 0);
      final response = await local.get(parts[0], headers: {'Range': media});
      expect(response.statusCode, 206);
      expect(response.bodyBytes, hasLength(65536));
      expect(bridge.deliveredKiB, 64);
      expect(seen, [init, null, null, media]);
      expect(bridge.deliveries.served, 0);
    },
  );

  test('MAP stays direct without a public Origin relay', () async {
    final bridge = await NativeMediaBridge.start(
      Uri.parse(gatedUrl),
      manifestOnly: true,
      readAheadPublicHls: true,
      clientFactory: () => MockClient((request) async {
        expect(request.url, Uri.parse(gatedUrl));
        return http.Response(
          '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:URI="init.mp4"\n'
          '#EXTINF:4,\na.m4s\n#EXTINF:4,\nb.m4s\n#EXT-X-ENDLIST\n',
          200,
        );
      }),
    );
    addTearDown(bridge.dispose);
    final body = (await local.get(bridge.uri)).body;
    for (final name in ['init.mp4', 'a.m4s', 'b.m4s']) {
      expect(body, contains(Uri.parse(gatedUrl).resolve(name).toString()));
    }
    expect(bridge.deliveredKiB, 0);
  });

  test('Windows opts in only for verified public server playlists', () async {
    final transport = NativeMediaTransport();
    addTearDown(transport.dispose);
    const url = 'https://api.example.test/api/v3/playlist/example';
    for (final (resource, verified, expected) in [
      (url, false, false),
      ('$url?q=extra', true, false),
      (url.replaceFirst('https:', 'http:'), true, false),
      (url, true, true),
    ]) {
      final media = await transport.prepare(
        resource,
        headers: {},
        format: 'HLS',
        readAheadPublicHls: true,
        serverVerified: verified,
      );
      expect(transport.usesPublicWorker, expected);
      expect(
        Uri.parse(media.uri).host,
        expected ? '127.0.0.1' : 'api.example.test',
      );
    }
  });

  test(
    'server cuts are untouched, segments buffered, root fetched on every request',
    () async {
      final source = Uri.parse(
        'https://api.example.test/api/v3/playlist/example',
      );
      const root =
          '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
          '#EXTINF:10,\nhttps://video.example.test/a.ts\n'
          '#EXT-X-CUE-OUT:10\n#EXTINF:10,\nhttps://video.example.test/b.ts\n'
          '#EXT-X-CUE-IN\n#EXTINF:10,\nhttps://video.example.test/c.ts\n'
          '#EXT-X-ENDLIST\n';
      var requests = 0;
      final bridge = await NativeMediaBridge.start(
        source,
        manifestOnly: true,
        readAheadPublicHls: true,
        clientFactory: () => MockClient((req) async {
          if (req.url == source) {
            requests++;
            return http.Response(
              root,
              200,
              headers: {'cache-control': 'no-store'},
            );
          }
          expect(req.url.host, 'video.example.test');
          expect(
            req.headers.values.any((s) => s.contains('/playlist/')),
            isFalse,
          );
          return http.Response.bytes(List.filled(188, 71), 200);
        }),
      );
      addTearDown(bridge.dispose);
      final first = await local.get(bridge.uri);
      final second = await local.get(bridge.uri);
      expect(requests, 2);
      expect(first.headers['cache-control'], 'no-store');
      expect(second.body, first.body);
      expect(second.body, contains('#EXT-X-CUE-OUT'));
      final urls = const LineSplitter()
          .convert(second.body)
          .where((l) => l.startsWith('http'))
          .map(Uri.parse);
      expect(urls, hasLength(3));
      expect(urls.every((u) => u.origin == bridge.uri.origin), isTrue);
      expect((await local.get(urls.first)).bodyBytes, hasLength(188));
    },
  );

  Future<http.Response> openManifest(
    Object Function(int) answer, {
    String name = 'index.m3u8',
    Map<String, String> headers = const {},
    String method = 'GET',
  }) async {
    final target = Uri.parse('https://media.example.test/$name');
    final bridge = await NativeMediaBridge.start(
      target,
      headers: headers,
      manifestOnly: true,
      readAheadPublicHls: true,
      onFailure: failures.add,
      clientFactory: () => MockClient((request) async {
        expect(request.url, target);
        expect(request.method, method);
        final result = answer(
          counts.update(name, (n) => n + 1, ifAbsent: () => 1),
        );
        if (result is http.Response) return result;
        throw result;
      }),
    );
    addTearDown(bridge.dispose);
    return method == 'GET' ? local.get(bridge.uri) : local.head(bridge.uri);
  }

  test(
    'one lost connection before playlist headers does not reopen the player',
    () async {
      final response = await openManifest(
        (n) => n == 1
            ? const HandshakeException('Connection terminated during handshake')
            : http.Response('#EXTM3U\n#EXTINF:5,\na.ts\n#EXT-X-ENDLIST\n', 200),
      );
      expect(response.statusCode, 200);
      expect(response.body, contains('#EXT-X-ENDLIST'));
      expect(counts.values.single, 2);
      expect(failures, isEmpty);
    },
  );

  test(
    'a persistent playlist disconnect reports exactly one terminal failure',
    () async {
      final response = await openManifest(
        (_) => const SocketException('disconnected'),
      );
      expect(response.statusCode, 502);
      expect(counts.values.single, 2);
      expect(failures.single.kind, MediaTransportFailureKind.connection);
      expect(failures.single.manifest, isTrue);
    },
  );

  for (final (reason, failure) in <(String, Object)>[
    ('certificate', const HandshakeException('CERTIFICATE_VERIFY_FAILED')),
    (
      'protocol',
      const HandshakeException(
        'Connection terminated during handshake',
        OSError('TLS', 1),
      ),
    ),
    ('policy', const NetworkSecurityException('denied')),
    ('limit', http.Response('', 429)),
    (
      'server instruction',
      http.Response('', 503, headers: {'Retry-After': '30'}),
    ),
    ('wrong body', http.Response('not a manifest', 200)),
  ]) {
    test('playlist does not retry $reason', () async {
      final response = await openManifest((_) => failure);
      expect(response.statusCode, 502);
      expect(counts.values.single, 1);
      expect(failures, hasLength(1));
    });
  }
  for (final (name, method, headers) in <(String, String, Map<String, String>)>[
    ('index.m3u8?x=1', 'GET', const {}),
    ('index.m3u8', 'HEAD', const {}),
    ('index.m3u8', 'GET', const {'X-Media-Client': 'one'}),
    ('api/v3/playlist/test.m3u8', 'GET', const {}),
  ]) {
    test(
      'no playlist reconnect for $method $name custom=${headers.isNotEmpty}',
      () async {
        await openManifest(
          (_) => const SocketException('disconnected'),
          name: name,
          method: method,
          headers: headers,
        );
        expect(counts.values.single, 1);
      },
    );
  }

  test(
    'the worker takes only its own response and still rewrites media',
    () async {
      final root = Uri.parse('https://media.example.test/series.m3u8');
      final headers = effectiveMediaRequestHeaders(const {});
      final start = VerifiedVodManifests.fromProbe(
        root: root,
        headers: headers,
        started: DateTime.now(),
        response: http.StreamedResponse(
          const Stream.empty(),
          200,
          request: http.Request('GET', root)..headers.addAll(headers),
        ),
        bytes: utf8.encode(
          '#EXTM3U\n#EXTINF:8,\n1.ts\n#EXTINF:8,\n2.ts\n#EXT-X-ENDLIST\n',
        ),
      );
      expect(start, isNotNull);
      expect(start!.move(root.resolve('wrong.m3u8'), headers), isNull);
      expect(start.move(root, {'Cookie': 'fake'}), isNull);
      final transport = NativeMediaTransport();
      addTearDown(transport.dispose);
      final media = await transport.prepare(
        root.toString(),
        headers: headers,
        readAheadPublicHls: true,
        verifiedVod: start,
      );
      expect(transport.usesPublicWorker, isTrue);
      expect(start.move(root, headers), isNull);
      final uri = Uri.parse(media.uri);
      expect((await local.get(uri.replace(query: 'foreign'))).statusCode, 404);
      const range = {'Range': 'bytes=0-'};
      final response = await local.get(uri, headers: range);
      expect(response.statusCode, 200);
      expect(response.headers['cache-control'], 'no-store');
      expect(
        response.headers['content-length'],
        '${response.bodyBytes.length}',
      );
      // Windows opens the root again when handing the stream from its
      // format probe to the HLS demuxer. No network access is possible here.
      final repeat = await local.get(uri, headers: range);
      expect(repeat.statusCode, 200);
      expect(repeat.bodyBytes, response.bodyBytes);
      expect(repeat.headers['content-length'], '${response.bodyBytes.length}');
      expect(repeat.headers['cache-control'], 'no-store');
      expect(response.body, isNot(contains(root.host)));
      expect(
        response.body.split('\n').where((s) => s.startsWith(uri.origin)),
        hasLength(2),
      );
      for (var i = 0; i < 30 && !transport.repeatedRootServed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(transport.reusedManifests, 1);
      expect(transport.repeatedRootServed, isTrue);
    },
  );

  Future<List<Uri>> segments(
    FutureOr<http.Response> Function(String path, int attempt) serve, {
    void Function(Uri)? onPlaylist,
  }) async {
    final bridge = await NativeMediaBridge.start(
      Uri.parse('https://media.example.test/series.m3u8'),
      manifestOnly: true,
      readAheadPublicHls: true,
      onFailure: failures.add,
      clientFactory: () => MockClient((request) async {
        final path = request.url.path;
        if (path == '/series.m3u8') {
          return http.Response(
            '#EXTM3U\n#EXT-X-TARGETDURATION:8\n'
            '${List.generate(8, (i) => '#EXTINF:8,\n$i.ts\n').join()}'
            '#EXT-X-ENDLIST\n',
            200,
          );
        }
        final attempt = counts.update(path, (n) => n + 1, ifAbsent: () => 1);
        return serve(path, attempt);
      }),
    );
    addTearDown(bridge.dispose);
    onPlaylist?.call(bridge.uri);
    final body = (await local.get(bridge.uri)).body;
    final parts = body.split('\n').where((line) => line.startsWith('http:'));
    expect(parts, hasLength(8));
    return parts.map(Uri.parse).toList();
  }

  test(
    'a decoder with ample reserve never sees a damaged segment prefix',
    () async {
      final head = Completer<void>();
      final finish = Completer<void>();
      Stream<List<int>> broken() async* {
        await finish.future;
        yield Uint8List(49152)..first = 99;
        throw const SocketException('read interrupted');
      }

      final bridge = await NativeMediaBridge.start(
        Uri.parse('https://media.example.test/film.m3u8'),
        manifestOnly: true,
        readAheadPublicHls: true,
        onFailure: failures.add,
        clientFactory: () => MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('.m3u8')) {
            final list = utf8.encode(
              '#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\n0.ts\n'
              '#EXTINF:5,\n1.ts\n#EXTINF:5,\n2.ts\n#EXT-X-ENDLIST\n',
            );
            return http.StreamedResponse(Stream.value(list), 200);
          }
          final path = request.url.path;
          final count = counts.update(path, (n) => n + 1, ifAbsent: () => 1);
          if (path == '/1.ts' && count == 1) {
            head.complete();
            return http.StreamedResponse(broken(), 200, contentLength: 65536);
          }
          final valid = Uint8List(65536)..first = 42;
          return http.StreamedResponse(
            Stream.value(valid),
            200,
            contentLength: valid.length,
          );
        }),
      );
      addTearDown(bridge.dispose);
      final manifest = (await local.get(bridge.uri)).body;
      final parts = const LineSplitter()
          .convert(manifest)
          .where((s) => s.startsWith('http:'))
          .map(Uri.parse)
          .toList();
      expect((await local.get(parts[0])).bodyBytes.first, 42);
      await head.future.timeout(const Duration(seconds: 3));
      bridge.updateBufferedAhead(const Duration(seconds: 155));
      final second = local.get(parts[1]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      finish.complete();
      final reply = await second.timeout(const Duration(seconds: 5));
      expect(reply.statusCode, 200);
      expect(reply.bodyBytes, hasLength(65536));
      expect(reply.bodyBytes.first, 42);
      expect(counts['/1.ts'], 2);
      expect(failures, isEmpty);
    },
  );

  for (final renditions in [1, 4]) {
    test(
      'decoder probes $renditions HLS video renditions before selecting one',
      () async {
        final primed = Completer<void>();
        final bridge = await NativeMediaBridge.start(
          Uri.parse(gatedUrl),
          manifestOnly: true,
          readAheadPublicHls: true,
          headers: pageHeaders,
          onFailure: failures.add,
          clientFactory: () => MockClient((request) async {
            final path = request.url.path;
            expect(request.headers['Origin'], pageHeaders['Origin']);
            if (path == '/series.m3u8') {
              return http.Response(
                [
                  '#EXTM3U',
                  '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="audio",URI="audio.m3u8"',
                  for (var i = 0; i < renditions; i++) ...[
                    '#EXT-X-STREAM-INF:BANDWIDTH=1${i}0000,AUDIO="a"',
                    'v$i.m3u8',
                  ],
                ].join('\n'),
                200,
              );
            }
            if (path.endsWith('.m3u8')) {
              final track = path.split('.').first;
              return http.Response(
                [
                  '#EXTM3U',
                  for (var i = 0; i < 5; i++) ...['#EXTINF:4,', '$track-$i.ts'],
                  '#EXT-X-ENDLIST',
                ].join('\n'),
                200,
              );
            }
            counts.update(path, (n) => n + 1, ifAbsent: () => 1);
            if (path == '/v2-1.ts') return http.Response('', 429);
            if (path == '/v0-2.ts' && !primed.isCompleted) primed.complete();
            return http.Response.bytes([42], 200);
          }),
        );
        addTearDown(bridge.dispose);
        Future<List<Uri>> urls(Uri uri) async =>
            RegExp(r'http://127\.0\.0\.1:[^"\s]+')
                .allMatches((await local.get(uri)).body)
                .map((m) => Uri.parse(m[0]!))
                .toList();
        final master = await urls(bridge.uri);
        expect(master, hasLength(renditions + 1));
        final tracks = [for (final child in master) await urls(child)];
        final selected = tracks[1];
        if (renditions == 1) {
          await local.get(selected.first);
        } else {
          // Windows mpv probes every child. A denied second segment on an
          // unused variant must not put the chosen route into origin backoff.
          for (final parts in tracks) {
            expect((await local.get(parts.first)).statusCode, 200);
          }
          await local.get(selected.first);
          expect(
            counts.keys,
            unorderedEquals([
              '/audio-0.ts',
              for (var i = 0; i < renditions; i++) '/v$i-0.ts',
            ]),
          );
          expect((await local.get(selected[1])).statusCode, 200);
        }
        await primed.future.timeout(const Duration(seconds: 2));
        expect(counts['/v0-2.ts'], 1);
        expect(failures, isEmpty);
      },
    );
  }

  test(
    'resume primes the target and preceding keyframe after header read',
    () async {
      final requests = <String>[];
      final primed = Completer<void>();
      final bridge = await NativeMediaBridge.start(
        Uri.parse('https://media.example.test/movie.m3u8'),
        manifestOnly: true,
        readAheadPublicHls: true,
        resumePosition: const Duration(milliseconds: 212733),
        onFailure: failures.add,
        clientFactory: () => MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('.m3u8')) {
            return http.Response(
              [
                '#EXTM3U',
                for (var i = 0; i < 30; i++) ...['#EXTINF:10.1,', '$i.ts'],
                '#EXT-X-ENDLIST',
              ].join('\n'),
              200,
            );
          }
          requests.add(path);
          if (requests.length == 3) primed.complete();
          return http.Response.bytes([42], 200);
        }),
      );
      addTearDown(bridge.dispose);
      final manifest = (await local.get(bridge.uri)).body;
      final parts = const LineSplitter()
          .convert(manifest)
          .where((s) => s.startsWith('http:'))
          .map(Uri.parse)
          .toList();
      expect(requests, isEmpty);
      await local.get(parts.first);
      await primed.future.timeout(const Duration(seconds: 3));
      expect(requests, unorderedEquals(['/0.ts', '/20.ts', '/21.ts']));
      for (final i in [20, 21]) {
        expect((await local.get(parts[i])).bodyBytes.first, 42);
        expect(requests.where((r) => r == '/$i.ts'), hasLength(1));
      }
      expect(failures, isEmpty);
    },
  );

  test(
    'bounded read-ahead finishes a large VOD segment before demand',
    () async {
      const chunkSize = 64 * 1024;
      const sizes = [1, 96, 192];
      final sent = List<int>.filled(3, 0);
      final finished = Completer<void>();
      Stream<List<int>> body(int i) async* {
        final chunk = Uint8List(chunkSize)..first = i;
        for (var n = 0; n < sizes[i]; n++) {
          sent[i]++;
          yield chunk;
        }
        if (i == 1 && !finished.isCompleted) finished.complete();
      }

      final bridge = await NativeMediaBridge.start(
        Uri.parse('https://media.example.test/large.m3u8'),
        manifestOnly: true,
        readAheadPublicHls: true,
        onFailure: failures.add,
        clientFactory: () => MockClient.streaming((request, _) async {
          if (request.url.path == '/large.m3u8') {
            final list = utf8.encode(
              '#EXTM3U\n#EXTINF:8,\n0.ts\n#EXTINF:8,\n1.ts\n'
              '#EXTINF:8,\n2.ts\n#EXT-X-ENDLIST\n',
            );
            return http.StreamedResponse(Stream.value(list), 200);
          }
          final i = int.parse(request.url.pathSegments.last[0]);
          return http.StreamedResponse(
            body(i),
            200,
            contentLength: sizes[i] * chunkSize,
          );
        }),
      );
      addTearDown(bridge.dispose);
      final manifest = (await local.get(bridge.uri)).body;
      final parts = const LineSplitter()
          .convert(manifest)
          .where((s) => s.startsWith('http:'))
          .map(Uri.parse)
          .toList();
      expect((await local.get(parts[0])).bodyBytes, hasLength(chunkSize));
      await finished.future.timeout(const Duration(seconds: 3));
      expect(sent[1], sizes[1]);
      expect(sent[2], lessThanOrEqualTo(33));
      for (final i in [1, 2]) {
        final received = (await local.get(parts[i])).bodyBytes;
        expect(received, hasLength(chunkSize * sizes[i]));
        expect(received.first, i);
        expect(sent[i], sizes[i]);
      }
      expect(failures, isEmpty);
    },
  );

  test(
    'a transient failure before the first byte keeps the same segment',
    () async {
      final parts = await segments((path, attempt) {
        if (path == '/0.ts' && attempt == 1) return http.Response('', 503);
        if (path == '/1.ts' && attempt == 1) throw TimeoutException('idle');
        return http.Response('content $path', 200);
      });
      for (final i in [0, 1, 2]) {
        expect((await local.get(parts[i])).body, 'content /$i.ts');
      }
      expect(counts['/0.ts'], 2);
      expect(counts['/1.ts'], 2);
      expect(counts['/2.ts'], 1);
      expect(failures, isEmpty);
    },
  );

  for (final status in [404, 502]) {
    test(
      'one $status segment does not permanently disable read ahead',
      () async {
        final primed = Completer<void>();
        final parts = await segments((path, attempt) {
          if (path == '/0.ts') return http.Response('', status);
          if (path == '/3.ts') primed.complete();
          return http.Response(path, 200);
        });
        expect((await local.get(parts[0])).statusCode, status);
        expect(counts['/0.ts'], status == 404 ? 1 : 2);
        expect(failures.single.status, status);
        for (final i in [1, 2]) {
          expect((await local.get(parts[i])).body, '/$i.ts');
        }
        await primed.future.timeout(const Duration(seconds: 2));
        expect(counts['/3.ts'], 1);
      },
    );
  }

  test(
    'range failures report a cooling origin just like ordinary reads',
    () async {
      final parts = await segments((path, attempt) => http.Response('', 429));
      final result = await local.get(
        parts.first,
        headers: {'Range': 'bytes=512-'},
      );
      expect(result.statusCode, greaterThanOrEqualTo(400));
      expect(failures.single.segmentBlocked, isTrue);
      expect(failures.single.status, 429);
      expect(counts, {'/0.ts': 1});
    },
  );

  for (final status in [429, 503]) {
    test(
      'an HTTP $status on a partial segment resume suspends its origin',
      () async {
        var resumes = 0;
        final bridge = await NativeMediaBridge.start(
          Uri.parse('https://media.example.test/movie.m3u8'),
          manifestOnly: true,
          readAheadPublicHls: true,
          onFailure: failures.add,
          clientFactory: () => MockClient.streaming((request, _) async {
            if (request.url.path == '/movie.m3u8') {
              return http.StreamedResponse(
                Stream.value(
                  utf8.encode(
                    '#EXTM3U\n#EXTINF:6,\n1.ts\n#EXTINF:6,\n2.ts\n#EXT-X-ENDLIST\n',
                  ),
                ),
                200,
              );
            }
            if (request.headers.containsKey('if-range')) {
              resumes++;
              expect(request.headers['range'], 'bytes=32-63');
              return http.StreamedResponse(
                const Stream.empty(),
                status,
                request: request,
                headers: {if (status == 503) 'retry-after': '90'},
              );
            }
            return http.StreamedResponse(
              Stream.value(Uint8List(32)),
              200,
              request: request,
              headers: {'etag': '"movie"', 'accept-ranges': 'bytes'},
              contentLength: 64,
            );
          }),
        );
        addTearDown(bridge.dispose);
        final manifest = (await local.get(bridge.uri)).body;
        final url = Uri.parse(
          manifest.split('\n').firstWhere((s) => s.startsWith('http')),
        );
        try {
          final result = await local
              .get(url)
              .timeout(const Duration(seconds: 4));
          expect(result.statusCode, greaterThanOrEqualTo(400));
        } on http.ClientException {
          // The relay may have already sent the initial bytes to the decoder.
        }
        expect(resumes, 1);
        expect(failures.single.status, status);
        expect(failures.single.kind, MediaTransportFailureKind.http);
        expect(failures.single.segmentBlocked, isTrue);
      },
    );
  }

  test(
    'reloading the manifest keeps rejected segments on the same relay',
    () async {
      late Uri playlist;
      final parts = await segments(
        (path, attempt) => http.Response('', 403),
        onPlaylist: (uri) => playlist = uri,
      );
      expect((await local.get(parts.first)).statusCode, 403);
      final refreshed = (await local.get(playlist)).body;
      final paths = refreshed.split('\n').where((s) => s.startsWith('http'));
      expect(paths, orderedEquals(parts.map((p) => p.toString())));
      expect(counts, {'/0.ts': 1});
    },
  );

  test(
    'a decoder catching the queue twice earns one extra slot until a seek',
    () async {
      final waiting = <int, Completer<void>>{
        for (final n in [1, 2]) n: Completer<void>(),
      };
      final filled = Completer<void>();
      final parts = await segments((path, attempt) async {
        final i = int.parse(path.substring(1, 2));
        if (waiting.containsKey(i)) await waiting[i]!.future;
        if (i == 5 && !filled.isCompleted) filled.complete();
        return http.Response(path, 200);
      });
      expect((await local.get(parts[0])).body, '/0.ts');
      expect(counts['/3.ts'], isNull);
      for (var i = 1; i <= 2; i++) {
        final current = local.get(parts[i]);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        waiting[i]!.complete();
        expect((await current).body, '/$i.ts');
      }
      await filled.future.timeout(const Duration(seconds: 1));
      expect(counts['/6.ts'], isNull);
      expect((await local.get(parts[0])).body, '/0.ts');
      expect(counts['/3.ts'], 1);
      expect(failures, isEmpty);
    },
  );

  test('a healthy decoder keeps the original two-segment queue', () async {
    final parts = await segments((path, attempt) => http.Response(path, 200));
    for (var i = 0; i < 3; i++) {
      expect((await local.get(parts[i])).body, '/$i.ts');
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    expect(
      counts.keys,
      unorderedEquals(['/0.ts', '/1.ts', '/2.ts', '/3.ts', '/4.ts']),
    );
  });

  test(
    'a failed queued segment spends its retry delay before demand',
    () async {
      final failed = Completer<void>();
      final demand = Stopwatch();
      Duration? wait;
      final parts = await segments((path, attempt) {
        if (path == '/1.ts') {
          if (attempt == 1) {
            failed.complete();
            return http.Response('', 502);
          }
          wait = demand.elapsed;
        }
        return http.Response(path, 200);
      });
      expect((await local.get(parts.first)).body, '/0.ts');
      await failed.future;
      await Future<void>.delayed(const Duration(milliseconds: 480));
      expect(counts['/1.ts'], 1);
      demand.start();
      expect((await local.get(parts[1])).body, '/1.ts');
      expect(counts['/1.ts'], 2);
      expect(wait, lessThan(const Duration(milliseconds: 280)));
      expect(failures, isEmpty);
    },
  );

  test('a slow first attempt still backs off after failure', () async {
    final failed = Stopwatch();
    Duration? wait;
    final parts = await segments((path, attempt) async {
      if (path == '/0.ts') {
        if (attempt == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 360));
          failed.start();
          return http.Response('', 502);
        }
        wait = failed.elapsed;
      }
      return http.Response(path, 200);
    });
    expect((await local.get(parts.first)).body, '/0.ts');
    expect(wait, greaterThanOrEqualTo(const Duration(milliseconds: 300)));
    expect(counts['/0.ts'], 2);
    expect(failures, isEmpty);
  });

  test(
    'one socket EOF before handshake can recover on a new connection',
    () async {
      final parts = await segments((path, attempt) {
        if (path == '/1.ts' && attempt == 1) {
          throw const HandshakeException(
            'Connection terminated during handshake',
          );
        }
        return http.Response(path, 200);
      });
      expect((await local.get(parts[0])).body, '/0.ts');
      expect((await local.get(parts[1])).body, '/1.ts');
      expect(counts['/1.ts'], 2);
      expect(failures, isEmpty);
    },
  );

  for (final (name, kind, response) in [
    ('denied', MediaTransportFailureKind.http, () => http.Response('', 403)),
    (
      'rate limit',
      MediaTransportFailureKind.http,
      () => http.Response('', 429),
    ),
    (
      'retry-after',
      MediaTransportFailureKind.http,
      () => http.Response('', 503, headers: {'retry-after': '60'}),
    ),
    (
      'policy',
      MediaTransportFailureKind.policy,
      () => throw const NetworkSecurityException('denied'),
    ),
    (
      'certificate',
      MediaTransportFailureKind.tls,
      () => throw HandshakeException('invalid certificate'),
    ),
    (
      'TLS with a diagnostic',
      MediaTransportFailureKind.tls,
      () => throw const HandshakeException(
        'Connection terminated during handshake',
        OSError('certificate verify failed'),
      ),
    ),
    (
      'certificate exception',
      MediaTransportFailureKind.tls,
      () => throw const CertificateException(
        'Connection terminated during handshake',
      ),
    ),
  ]) {
    test('a prefetched $name failure is never retried', () async {
      final parts = await segments((path, attempt) {
        if (path == '/1.ts') return response();
        return http.Response(path, 200);
      });
      expect((await local.get(parts[0])).body, '/0.ts');
      expect((await local.get(parts[1])).statusCode, greaterThanOrEqualTo(400));
      expect(counts['/1.ts'], 1);
      expect(failures.single.kind, kind);
      expect(failures.single.segmentBlocked, isTrue);
    });
  }
}
