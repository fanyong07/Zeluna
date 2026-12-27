import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/media_transport_failure.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String _list(String track) => [
  '#EXTM3U',
  '#EXT-X-TARGETDURATION:6',
  for (var i = 0; i < 8; i++) '#EXTINF:6,\n$track$i.ts',
  '#EXT-X-ENDLIST',
].join('\n');

void main() {
  if (!Platform.isWindows) return;
  late http.Client local;
  final failures = <MediaTransportFailure>[];
  final counts = <String, int>{};
  setUp(() {
    counts.clear();
    failures.clear();
    local = http.Client();
  });
  tearDown(() => local.close());
  Future<List<Uri>> children(Uri uri) async {
    final response = await local.get(uri);
    expect(response.statusCode, 200);
    return const LineSplitter()
        .convert(response.body)
        .where((l) => l.startsWith('http:'))
        .map(Uri.parse)
        .toList();
  }

  Future<NativeMediaBridge> bridge(
    Future<http.StreamedResponse> Function(http.BaseRequest) onSegment, {
    bool master = false,
    bool query = false,
    Duration resume = Duration.zero,
  }) async {
    final relay = await NativeMediaBridge.start(
      Uri.https('media.example.test', master ? '/master.m3u8' : '/v.m3u8'),
      manifestOnly: true,
      readAheadPublicHls: true,
      resumePosition: resume,
      onFailure: failures.add,
      clientFactory: () => MockClient.streaming((request, _) async {
        final path = request.url.path;
        if (path.endsWith('.m3u8')) {
          final text = path == '/master.m3u8'
              ? '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="stereo",NAME="Original",URI="a.m3u8"\n'
                    '#EXT-X-STREAM-INF:BANDWIDTH=500000,AUDIO="stereo"\nv.m3u8\n'
              : query
              ? _list(path[1]).replaceAll('0.ts', '0.ts?part=0')
              : _list(path[1]);
          return http.StreamedResponse(Stream.value(utf8.encode(text)), 200);
        }
        counts.update(path, (n) => n + 1, ifAbsent: () => 1);
        return onSegment(request);
      }),
    );
    addTearDown(relay.dispose);
    return relay;
  }

  http.StreamedResponse normal() => http.StreamedResponse(
    Stream.value(Uint8List(512)),
    200,
    contentLength: 512,
  );
  test(
    '1200 VOD occurrences preserve identity through a cold and repeated bridge read',
    () async {
      final text = [
        '#EXTM3U',
        '#EXT-X-TARGETDURATION:6',
        for (var i = 0; i < 1200; i++) '#EXTINF:6,\nseg${i % 1199}.ts',
        '#EXT-X-ENDLIST',
      ].join('\n');
      final cold = <int>[];
      final repeat = <int>[];
      final root = Uri.https('media.example.test', '/show/index.m3u8');
      var upstream = 0;
      for (var i = 0; i < 12; i++) {
        final relay = await NativeMediaBridge.start(
          root,
          manifestOnly: true,
          readAheadPublicHls: true,
          headers: const {
            'User-Agent': 'Zeluna-test',
            'Referer': 'https://catalog.example.test/',
          },
          clientFactory: () => MockClient((request) async {
            expect(request.url, root);
            upstream++;
            return http.Response(
              text,
              200,
              headers: {'cache-control': 'no-store'},
            );
          }),
        );
        try {
          final sw = Stopwatch()..start();
          final first = await local.get(relay.uri);
          if (i >= 3) cold.add(sw.elapsedMicroseconds);
          sw.reset();
          final second = await local.get(relay.uri);
          if (i >= 3) repeat.add(sw.elapsedMicroseconds);
          expect(first.statusCode, 200);
          expect(second.body == first.body, isTrue);
          final paths = const LineSplitter()
              .convert(first.body)
              .where((s) => s.startsWith(relay.uri.origin))
              .toSet();
          expect(
            paths.length,
            1200,
            reason: 'the first and last segment share a URL, not an occurrence',
          );
        } finally {
          await relay.dispose();
        }
      }
      expect(
        upstream,
        24,
        reason: 'each no-store root is fetched independently',
      );
      cold.sort();
      repeat.sort();
      // ignore: avoid_print
      print('bridge_1200 median_us=${cold[4]} repeated_us=${repeat[4]}');
    },
  );
  for (final waiting in ['headers', 'body']) {
    test(
      'requested HLS $waiting can recover before the first byte timeout',
      () async {
        final slow = Completer<void>();
        final started = Completer<void>();
        final calls = <Map<String, String>>[];
        final path = waiting == 'headers' ? '/v0.ts' : '/v1.ts';
        final relay = await bridge((request) async {
          if (request.url.path != path) return normal();
          calls.add({...request.headers});
          if (calls.length == 1) {
            started.complete();
            if (waiting == 'headers') await slow.future;
            return http.StreamedResponse(
              Stream.fromFuture(slow.future.then((_) => [1, 2])),
              200,
              contentLength: 2,
            );
          }
          return http.StreamedResponse(
            Stream.value([3, 4]),
            200,
            contentLength: 2,
          );
        });
        final parts = await children(relay.uri);
        const headers = {'Range': 'bytes=0-'};
        if (waiting == 'body') {
          await local.get(parts.first, headers: headers);
          await started.future.timeout(const Duration(seconds: 1));
        }
        try {
          final result = await local
              .get(parts[waiting == 'headers' ? 0 : 1], headers: headers)
              .timeout(const Duration(milliseconds: 3500));
          expect(result.bodyBytes, [3, 4]);
          expect(calls, hasLength(2));
          expect(calls.last, calls.first);
          expect(
            calls.last.entries
                .singleWhere((e) => e.key.toLowerCase() == 'range')
                .value,
            'bytes=0-',
          );
          expect(failures, isEmpty);
        } finally {
          slow.complete();
        }
      },
    );
  }

  for (final status in [503, 429, 200, 404, 206, 401, 500, 204]) {
    test(
      'a slow HLS read and its one spare respect the first authoritative result ($status)',
      () async {
        final release = Completer<void>();
        final relay = await bridge((r) async {
          if (r.url.path != '/v0.ts') return normal();
          if (counts['/v0.ts'] == 1) {
            await release.future;
            return http.StreamedResponse(
              Stream.value([8]),
              200,
              contentLength: 1,
            );
          }
          if (status == 200) {
            release.complete();
            await Future<void>.delayed(const Duration(milliseconds: 150));
            return normal();
          }
          Timer(const Duration(milliseconds: 80), () {
            if (!release.isCompleted) release.complete();
          });
          if (status == 206) {
            return http.StreamedResponse(
              Stream.value([7, 7]),
              206,
              contentLength: 2,
              headers: {'content-range': 'bytes 8-9/10'},
            );
          }
          return http.StreamedResponse(
            const Stream.empty(),
            status,
            headers: {if (status == 500) 'retry-after': '15'},
          );
        });
        final parts = await children(relay.uri);
        try {
          final result = await local
              .get(parts.first)
              .timeout(const Duration(milliseconds: 3500));
          expect(counts['/v0.ts'], 2);
          if (const {429, 401, 500}.contains(status)) {
            expect(result.statusCode, status == 500 ? 502 : status);
            expect(failures.single.segmentBlocked, isTrue);
            expect(counts['/v1.ts'], isNull);
          } else {
            expect(result.bodyBytes, [8]);
            expect(failures, isEmpty);
          }
        } finally {
          if (!release.isCompleted) release.complete();
        }
      },
    );
  }

  test(
    'a silent prefetched GET is timed from its start but never raced until claimed',
    () async {
      final slow = Completer<void>();
      final pending = Completer<void>();
      final relay = await bridge((request) async {
        if (request.url.path == '/v1.ts' && counts['/v1.ts'] == 1) {
          pending.complete();
          await slow.future;
        }
        return normal();
      });
      final parts = await children(relay.uri);
      try {
        await local.get(parts.first);
        await pending.future.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 2200));
        expect(
          counts['/v1.ts'],
          1,
          reason: 'no demand for the next segment yet',
        );
        final hit = await local
            .get(parts[1])
            .timeout(const Duration(seconds: 1));
        expect(hit.bodyBytes, hasLength(512));
        expect(counts['/v1.ts'], 2);
        expect(failures, isEmpty);
      } finally {
        slow.complete();
      }
    },
  );

  for (final mode in [
    'reset',
    'raced',
    'timeout',
    'resume',
    'seek',
    'separate',
    'http',
  ]) {
    test(
      'an unavailable opening cannot become the next segment ($mode)',
      () async {
        final index = mode == 'seek' ? 3 : 0;
        final path = '/v$index.ts';
        final lost = Completer<void>();
        final relay = await bridge(
          (r) async {
            if (r.url.path != path) return normal();
            if (mode == 'raced') {
              if (counts[path] == 1) {
                await lost.future;
              } else {
                lost.complete();
              }
            }
            if (mode == 'timeout') throw TimeoutException('fixture');
            if (mode == 'http' && counts[path] == 1) {
              return http.StreamedResponse(const Stream.empty(), 503);
            }
            throw const SocketException('reset');
          },
          master: mode == 'separate',
          resume: mode == 'resume'
              ? const Duration(seconds: 30)
              : Duration.zero,
        );
        var parts = await children(relay.uri);
        if (mode == 'separate') parts = await children(parts.single);
        try {
          final result = await local
              .get(parts[index])
              .timeout(const Duration(seconds: 4));
          expect(result.statusCode, 502);
          expect(counts[path], 2);
          final terminal = ['reset', 'raced', 'timeout'].contains(mode);
          expect(
            failures.single.safeFields['opening_missing'] == true,
            terminal,
          );
          expect(failures.single.segmentBlocked, isFalse);
          final next = await local
              .get(parts[index + 1])
              .timeout(const Duration(seconds: 4));
          if (terminal) {
            expect(next.statusCode, greaterThanOrEqualTo(400));
            expect(counts, {path: 2});
            expect(relay.deliveries.served, 0);
          } else {
            expect(next.statusCode, 200);
          }
          expect(failures, hasLength(1));
        } finally {
          if (!lost.isCompleted) lost.complete();
        }
      },
    );
  }

  test('a second transient error cannot create a third request', () async {
    final slow = Completer<void>();
    final relay = await bridge((request) async {
      if (counts['/v0.ts'] == 1) {
        await slow.future;
      } else if (!slow.isCompleted) {
        slow.complete();
      }
      return http.StreamedResponse(const Stream.empty(), 503);
    });
    final parts = await children(relay.uri);
    try {
      expect(
        (await local
                .get(parts.first)
                .timeout(const Duration(milliseconds: 3500)))
            .statusCode,
        502,
      );
      expect(counts, {'/v0.ts': 2});
      expect(failures.single.status, 503);
    } finally {
      if (!slow.isCompleted) slow.complete();
    }
  });

  test(
    'only the current starving public demand may open a second reader',
    () async {
      final hold = Completer<void>();
      final pending = Completer<void>();
      final relay = await bridge((r) async {
        if (r.url.path == '/v0.ts') {
          if (!pending.isCompleted) pending.complete();
          await hold.future;
        }
        return normal();
      });
      final parts = await children(relay.uri);
      final abandoned = local.get(parts.first);
      await pending.future.timeout(const Duration(seconds: 1));
      final sought = await local.get(parts[4]);
      expect(sought.statusCode, 200);
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      hold.complete();
      await abandoned;
      expect(counts['/v0.ts'], 1);
      expect(failures, isEmpty);
    },
  );

  for (final mode in [
    'reserve',
    'private',
    'retry-after',
    'query',
    'partial',
  ]) {
    test('no first-byte duplicate on $mode', () async {
      final relay = await bridge((r) async {
        if (!r.url.path.endsWith('0.ts')) return normal();
        final later = Future<void>.delayed(const Duration(milliseconds: 2250));
        if (mode == 'reserve' || mode == 'query') await later;
        return http.StreamedResponse(
          () async* {
            if (mode == 'partial') yield [1];
            await later;
            yield [2];
          }(),
          200,
          headers: {
            if (mode == 'private') 'cache-control': 'private, no-store',
            if (mode == 'retry-after') 'retry-after': '60',
          },
        );
      }, query: mode == 'query');
      final parts = await children(relay.uri);
      if (mode == 'reserve') {
        relay.updateBufferedAhead(const Duration(minutes: 1));
      }
      final data = await local.get(parts.first);
      expect(data.bodyBytes, mode == 'partial' ? [1, 2] : [2]);
      expect(counts['/v0.ts'], 1);
      expect(failures, isEmpty);
    });
  }

  test(
    'a late response from before a seek cannot prime abandoned segments',
    () async {
      final opened = Completer<void>();
      final release = Completer<void>();
      final primed = Completer<void>();
      final relay = await bridge((request) async {
        final path = request.url.path;
        if (path == '/v0.ts') {
          opened.complete();
          await release.future;
        }
        if (path == '/v5.ts' && !primed.isCompleted) primed.complete();
        if (path == '/v1.ts') {
          return http.StreamedResponse(const Stream.empty(), 429);
        }
        return normal();
      });
      final parts = await children(relay.uri);
      final initial = local.get(parts[0]);
      await opened.future.timeout(const Duration(seconds: 2));
      expect((await local.get(parts[4])).statusCode, 200);
      await primed.future.timeout(const Duration(seconds: 2));
      release.complete();
      expect((await initial).statusCode, 200);
      expect((await local.get(parts[5])).statusCode, 200);
      expect(counts['/v1.ts'], isNull);
      expect(counts['/v5.ts'], 1);
      expect(failures, isEmpty);
    },
  );

  test(
    'a seek cannot evade the origin cooldown of an unclaimed segment',
    () async {
      final denied = Completer<void>();
      final relay = await bridge((request) async {
        if (request.url.path == '/v1.ts') {
          denied.complete();
          return http.StreamedResponse(
            const Stream.empty(),
            429,
            headers: {'retry-after': '60'},
          );
        }
        return normal();
      });
      final segments = await children(relay.uri);
      expect((await local.get(segments.first)).statusCode, 200);
      await denied.future.timeout(const Duration(seconds: 2));
      expect(failures, isEmpty, reason: 'the requested segment succeeded');
      final afterSeek = await local.get(segments[5]);
      expect(counts['/v5.ts'], isNull);
      expect(afterSeek.statusCode, greaterThanOrEqualTo(400));
      expect(failures.single.status, 429);
      expect(failures.single.segmentBlocked, isTrue);
    },
  );
  test('alternate audio and video demand keeps both next chunks warm', () async {
    final relay = await bridge((_) async => normal(), master: true);
    final root = (await local.get(relay.uri)).body;
    final video = await children(
      Uri.parse(root.split('\n').firstWhere((s) => s.startsWith('http:'))),
    );
    final audio = await children(
      Uri.parse(RegExp('URI="([^"]+)"').firstMatch(root)![1]!),
    );
    for (var i = 0; i < 5; i++) {
      for (final track in [video, audio]) {
        expect((await local.get(track[i])).bodyBytes.length, 512);
      }
    }
    // ignore: avoid_print
    print(
      'alternating_tracks demand=10 upstream=${counts.values.reduce((a, b) => a + b)} unique=${counts.length}',
    );
    expect(counts.values, everyElement(1));
    expect(counts.keys.length, inInclusiveRange(12, 13));
    expect(relay.deliveries.served, 10);
    expect(relay.deliveries.complete, 8);
    expect(failures, isEmpty);
  });
  test('an outstanding GET and a prefix are not complete cache hits', () async {
    final waiting = Completer<void>();
    final pending = Completer<void>();
    final prefix = Completer<void>();
    Stream<List<int>> body() async* {
      for (var i = 0; i < 33; i++) {
        if (i == 31) prefix.complete();
        yield Uint8List(64 * 1024);
      }
    }

    final relay = await bridge((request) async {
      if (request.url.path == '/v1.ts') {
        pending.complete();
        await waiting.future;
      } else if (request.url.path == '/v2.ts') {
        return http.StreamedResponse(body(), 200);
      }
      return normal();
    });
    final parts = await children(relay.uri);
    await local.get(parts.first);
    await Future.wait([
      pending.future,
      prefix.future,
    ]).timeout(const Duration(seconds: 3));
    final read = local.get(parts[1]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    waiting.complete();
    expect((await read).bodyBytes.length, 512);
    expect((await local.get(parts[2])).bodyBytes.length, 33 * 64 * 1024);
    expect(relay.deliveries.served, 3);
    expect(relay.deliveries.complete, 0);
    expect(relay.deliveries.prefix, 1);
    expect(relay.deliveries.waiting, 1);
    expect(failures, isEmpty);
  });
  test(
    'a totally silent reader is compared before the socket timeout',
    () async {
      const size = 640 * 1024;
      const prefix = 64 * 1024;
      final bytes = Uint8List.fromList(List.generate(size, (i) => i % 251));
      final stalled = StreamController<List<int>>();
      addTearDown(stalled.close);
      final offsets = <int>[];
      final relay = await bridge((request) async {
        if (request.url.path != '/v0.ts') return normal();
        const tag = '"same-episode"';
        final range = request.headers['range'];
        if (range == null) {
          stalled.add(Uint8List.sublistView(bytes, 0, prefix));
          return http.StreamedResponse(
            stalled.stream,
            200,
            request: request,
            contentLength: size,
            headers: {'etag': tag, 'accept-ranges': 'bytes'},
          );
        }
        final start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)![1]!);
        offsets.add(start);
        expect(request.headers['if-range'], tag);
        return http.StreamedResponse(
          Stream.value(Uint8List.sublistView(bytes, start)),
          206,
          request: request,
          contentLength: size - start,
          headers: {
            'etag': tag,
            'content-range': 'bytes $start-${size - 1}/$size',
          },
        );
      });
      final parts = await children(relay.uri);
      final elapsed = Stopwatch()..start();
      final response = await local.get(parts.first);
      elapsed.stop();
      // ignore: avoid_print
      print(
        'silent_after_prefix ms=${elapsed.elapsedMilliseconds} offsets=$offsets',
      );
      expect(response.bodyBytes, orderedEquals(bytes));
      expect(offsets, [prefix - 16384]);
      expect(elapsed.elapsedMilliseconds, lessThan(4500));
      expect(failures, isEmpty);
    },
  );

  test('a verified faster reader wins while the original is silent', () async {
    final size = 640 * 1024;
    final data = Uint8List.fromList(List.generate(size, (i) => i % 251));
    final ready = Stopwatch();
    final slow = StreamController<List<int>>();
    final requests = <String?>[];
    final relay = await bridge((request) async {
      if (request.url.path != '/v0.ts') return normal();
      final range = request.headers['range'];
      requests.add(range);
      const tag = '"same"';
      if (range == null) {
        slow.add(Uint8List.sublistView(data, 0, 16384));
        Timer(const Duration(milliseconds: 6200), () {
          if (slow.hasListener) {
            slow.add(Uint8List.sublistView(data, 16384, 49152));
          }
        });
        return http.StreamedResponse(
          slow.stream,
          200,
          request: request,
          contentLength: size,
          headers: {'etag': tag, 'accept-ranges': 'bytes'},
        );
      }
      final start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)![1]!);
      expect(request.headers['if-range'], tag);
      if (!ready.isRunning) ready.start();
      return http.StreamedResponse(
        Stream.value(Uint8List.sublistView(data, start)),
        206,
        request: request,
        contentLength: size - start,
        headers: {
          'etag': tag,
          'content-range': 'bytes $start-${size - 1}/$size',
        },
      );
    });
    final parts = await children(relay.uri);
    final response = await local.get(parts.first);
    ready.stop();
    await slow.close();
    // ignore: avoid_print
    print(
      'silent_origin after_trial_ms=${ready.elapsedMilliseconds} reads=${requests.length}',
    );
    expect(response.bodyBytes, orderedEquals(data));
    expect(requests, [null, 'bytes=32768-${size - 1}']);
    expect(ready.elapsedMilliseconds, lessThan(3000));
    expect(failures, isEmpty);
  });
  test(
    'an inconsistent candidate cannot consume the outstanding original read',
    () async {
      const size = 640 * 1024;
      final data = Uint8List.fromList(List.generate(size, (i) => i % 251));
      final resume = Completer<void>();
      Stream<List<int>> original() async* {
        yield Uint8List.sublistView(data, 0, 16384);
        await Future<void>.delayed(const Duration(milliseconds: 6200));
        yield Uint8List.sublistView(data, 16384, 49152);
        await resume.future.timeout(const Duration(seconds: 2));
        yield Uint8List.sublistView(data, 49152);
      }

      final relay = await bridge((request) async {
        if (request.url.path != '/v0.ts') return normal();
        if (request.headers['range'] == null) {
          return http.StreamedResponse(
            original(),
            200,
            request: request,
            contentLength: size,
            headers: {'etag': '"same"', 'accept-ranges': 'bytes'},
          );
        }
        expect(request.headers['range'], 'bytes=32768-${size - 1}');
        final rejected = data.sublist(32768);
        rejected.first ^= 1;
        rejected.last ^= 1;
        Timer(const Duration(milliseconds: 100), resume.complete);
        return http.StreamedResponse(
          Stream.value(rejected),
          206,
          request: request,
          contentLength: rejected.length,
          headers: {
            'etag': '"same"',
            'content-range': 'bytes 32768-${size - 1}/$size',
          },
        );
      });
      final parts = await children(relay.uri);
      expect((await local.get(parts.first)).bodyBytes, orderedEquals(data));
      expect(counts['/v0.ts'], 2);
      expect(failures, isEmpty);
    },
  );
}
