import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/playback/verified_vod_manifests.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:anime/src/player/video/native_video_controller.dart'
    show NativePlaybackRequest;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _root = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nv/list.m3u8\n';
const _media =
    '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nfirst.ts\n'
    '#EXTINF:6,\nnext.ts\n#EXT-X-ENDLIST\n';
const _range = {'Range': 'bytes=0-'};
final _master = Uri.parse('https://video.example.test/master.m3u8');
final _child = _master.resolve('v/list.m3u8');
final _first = _child.resolve('first.ts');
final _body = Uint8List.fromList(
  List.generate(188 * 20, (i) => i % 188 == 0 ? 0x47 : i % 237),
);

VerifiedVodManifests _plan({
  bool direct = false,
  bool fresh = false,
  Uri? checked,
  Duration age = Duration.zero,
  bool strict = false,
  String media = _media,
  Map<String, String> headers = const {},
}) {
  final root = direct ? _child : _master;
  http.StreamedResponse sample(Uri uri) => http.StreamedResponse(
    const Stream.empty(),
    200,
    request: http.Request('GET', uri)..headers.addAll(headers),
  );
  final plan = VerifiedVodManifests.fromProbe(
    root: root,
    headers: headers,
    started: DateTime.now().subtract(age),
    response: sample(root),
    bytes: utf8.encode(direct ? media : _root),
    verifiedSegment: checked ?? _first,
    publicHttpOnly: strict,
    child: direct
        ? null
        : (uri: _child, response: sample(_child), bytes: utf8.encode(media)),
  )!;
  return fresh ? plan : plan.identity.recheck(root, headers)!;
}

class _Site {
  final requests = <Uri>[];
  final failures = <int?>[];
  http.Response? Function(http.Request)? override;
  http.Response reply(http.Request req) {
    requests.add(req.url);
    final replacement = override?.call(req);
    if (replacement != null) return replacement;
    if (req.url == _master || req.url == _child) {
      return http.Response.bytes(
        utf8.encode(req.url == _master ? _root : _media),
        200,
        request: req,
        headers: {'content-type': 'application/vnd.apple.mpegurl'},
      );
    }
    return http.Response.bytes(
      _body,
      206,
      request: req,
      headers: {
        'content-type': 'video/mp2t',
        'content-range': 'bytes 0-${_body.length - 1}/${_body.length}',
      },
    );
  }

  Future<NativeMediaBridge> begin(
    VerifiedVodManifests plan, {
    bool direct = false,
    Uri? root,
    Map<String, String> headers = const {},
    bool strict = false,
  }) async {
    final bridge = await NativeMediaBridge.start(
      root ?? (direct ? _child : _master),
      headers: headers,
      publicHttpOnly: strict,
      manifestOnly: true,
      readAheadPublicHls: true,
      primeHls: true,
      verifiedVod: plan,
      clientFactory: () => MockClient((request) async => reply(request)),
      onFailure: (f) => failures.add(f.status),
    );
    addTearDown(bridge.dispose);
    await pumpEventQueue();
    return bridge;
  }
}

Future<Uri> _firstLocal(Uri master, {bool direct = false}) async {
  Future<Uri> first(Uri uri) async {
    final response = await http.get(uri, headers: _range);
    expect(response.statusCode, 200);
    expect(response.body, isNot(contains('example.test')));
    final target = Uri.parse(
      const LineSplitter()
          .convert(response.body)
          .firstWhere((l) => !l.startsWith('#')),
    );
    expect(target.origin, master.origin);
    return target;
  }

  final top = await first(master);
  return direct ? top : await first(top);
}

Future<List<Uri>> _mediaSegments(NativeMediaBridge bridge) async {
  final root = await http.get(bridge.uri, headers: _range);
  expect(root.statusCode, 200);
  return const LineSplitter()
      .convert(root.body)
      .where((l) => l.startsWith('http'))
      .map(Uri.parse)
      .toList();
}

Future<(_Site, NativeMediaBridge, List<Uri>)> _seekFixture([
  String scenario = '',
]) async {
  const extra = '#EXTINF:6,\nthird.ts\n#EXTINF:6,\nfourth.ts\n';
  final media = _media.replaceFirst('#EXT-X-ENDLIST', '$extra#EXT-X-ENDLIST');
  var third = 0;
  final site = _Site()
    ..override = (request) {
      if (request.url == _child) {
        return http.Response(media, 200, request: request);
      }
      if (!request.url.path.endsWith('.ts')) return null;
      final length = _body.length;
      final end = scenario == 'partial' ? length : length - 1;
      final corrupt =
          scenario == 'corrupt' &&
          request.url.path.endsWith('third.ts') &&
          ++third == 1;
      final bytes = corrupt ? (Uint8List.fromList(_body)..[188] = 0) : _body;
      return http.Response.bytes(
        bytes,
        206,
        request: request,
        headers: {
          'content-type': scenario == 'type' ? 'text/html' : 'video/mp2t',
          'content-range': 'bytes 0-$end/$length',
          'date': HttpDate.format(DateTime.now().toUtc()),
          if (scenario != 'unspecified')
            'cache-control': scenario == 'private' || scenario == 'no-store'
                ? '$scenario, max-age=60'
                : 'public, max-age=60',
          if (scenario == 'vary') 'vary': 'User-Agent',
          if (scenario == 'cookie') 'set-cookie': 'fixture=1',
          if (scenario == 'age') 'age': '59',
        },
      );
    };
  final bridge = await site.begin(
    _plan(direct: true, fresh: true, media: media),
    direct: true,
  );
  final urls = await _mediaSegments(bridge);
  expect(urls, hasLength(4));
  for (final segment in urls.take(3)) {
    final response = await http.get(segment, headers: _range);
    if (scenario == 'corrupt' && segment == urls[2]) {
      expect(response.bodyBytes[188], 0);
    } else {
      expect(response.bodyBytes, _body);
    }
    await pumpEventQueue();
  }
  return (site, bridge, urls);
}

void main() {
  test('only the active prepared HLS worker changes FFmpeg read order', () {
    String options({
      bool private = false,
      bool worker = true,
      bool ready = true,
      String format = 'HLS',
      bool adaptive = false,
      String duration = '6',
    }) => NativePlaybackRequest(
      url: _child.toString(),
      headers: {},
      format: format,
      publicHttpOnly: true,
      adaptiveVod: adaptive,
      verifiedVod: _plan(
        direct: true,
        media: _media.replaceFirst('#EXTINF:6,', '#EXTINF:$duration,'),
      ),
      privateLibraryOrigin: private ? _child : null,
    ).streamOptions(publicWorker: worker, preparedHls: ready);
    expect(options(), contains('http_multiple=0'));
    for (final duration in ['0', '1', '2', '3.0', 'NaN', 'Infinity']) {
      expect(options(duration: duration), contains('http_multiple=1'));
    }
    expect(options(duration: '2', adaptive: true), contains('http_multiple=0'));
    expect(options(ready: false, adaptive: true), contains('http_multiple=0'));
    expect(options(ready: false), contains('http_multiple=1'));
    expect(options(format: 'mp4'), contains('http_multiple=1'));
    expect(options(worker: false), NativePlaybackRequest.directStreamOptions);
    expect(options(private: true), NativePlaybackRequest.directStreamOptions);
  });
  test('only an opening may consume the HLS one-shot in the page', () {
    final page = File('lib/src/player/player_page.dart').readAsStringSync();
    final method = page
        .split('void _tryPrepareNextIndex() {')
        .last
        .split('\n  }')
        .first;
    const read = '.vodForNativeOpen(primary, openingOnly: true)';
    expect(read.allMatches(method), hasLength(1));
    final branch = method.split('if (prepareOpening) {');
    expect(branch, hasLength(2));
    expect(branch.last.split('} else if').first, contains(read));
    expect(branch.last.split('} else if').last, contains('prepareNextIndex('));
  });
  if (!Platform.isWindows) return;
  test(
    'a cold verified worker owns the long startup pipeline only after admission',
    () async {
      final transport = NativeMediaTransport();
      addTearDown(transport.dispose);
      final effective = effectiveMediaRequestHeaders(
        const {},
        catalogHls: true,
      );
      Future<String> options({
        bool fresh = true,
        bool fromStart = true,
        bool changed = false,
        String duration = '6',
      }) async {
        final plan = _plan(
          direct: true,
          strict: true,
          fresh: fresh,
          headers: effective,
          media: _media.replaceFirst('#EXTINF:6,', '#EXTINF:$duration,'),
        );
        final headers = {if (changed) 'User-Agent': 'other'};
        await transport.prepare(
          _child.toString(),
          headers: headers,
          format: 'HLS',
          readAheadPublicHls: true,
          publicHttpOnly: true,
          fromStart: fromStart,
          verifiedVod: plan,
        );
        expect(transport.usesPublicWorker, isTrue);
        return NativePlaybackRequest(
          url: _child.toString(),
          headers: headers,
          format: 'hls',
          publicHttpOnly: true,
          verifiedVod: plan,
        ).streamOptions(
          publicWorker: transport.usesPublicWorker,
          preparedHls: transport.preparedHls,
        );
      }

      expect(await options(), contains('http_multiple=0'));
      expect(await options(fresh: false), contains('http_multiple=1'));
      expect(await options(changed: true), contains('http_multiple=1'));
      expect(await options(fromStart: false), contains('http_multiple=1'));
      expect(await options(duration: '3'), contains('http_multiple=1'));
    },
  );

  test(
    'a completed public TS allows one immediate exact seek in its own grant',
    () async {
      final (site, bridge, segments) = await _seekFixture();
      final target = segments[2];
      final uri = _child.resolve('third.ts');
      expect(site.requests.where((r) => r == uri), hasLength(1));
      final delivered = bridge.deliveredKiB;
      final seek = await http.get(target, headers: _range);
      await pumpEventQueue();
      expect(seek.statusCode, 206);
      expect(
        bridge.deliveredKiB,
        delivered,
        reason: 'a local replay cannot conceal an origin stall',
      );
      expect(seek.headers['cache-control'], 'no-store');
      expect(seek.bodyBytes, _body);
      expect(site.requests.where((r) => r == uri), hasLength(1));
      expect((await http.get(target, headers: _range)).bodyBytes, _body);
      expect(site.requests.where((r) => r == uri), hasLength(2));
      expect(site.failures, isEmpty);
      expect(bridge.deliveries.complete, greaterThan(0));
    },
  );

  for (final scenario in [
    'no-store',
    'private',
    'vary',
    'cookie',
    'age',
    'unspecified',
    'range',
    'condition',
    'partial',
    'expired',
    'type',
    'corrupt',
    'advanced',
    'first',
  ]) {
    test('a seek cannot reuse a completed TS ($scenario)', () async {
      final (site, bridge, segments) = await _seekFixture(scenario);
      final target = scenario == 'first' ? segments.first : segments[2];
      final origin = scenario == 'first' ? _first : _child.resolve('third.ts');
      if (scenario == 'advanced') await http.get(segments[3], headers: _range);
      if (scenario == 'expired') {
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }
      final result = await http.get(
        target,
        headers: {
          if (scenario != 'range') ..._range,
          if (scenario == 'condition') 'If-Range': '"other"',
        },
      );
      expect(result.bodyBytes, _body, reason: scenario);
      expect(
        site.requests.where((r) => r == origin),
        hasLength(2),
        reason: scenario,
      );
      await bridge.dispose();
    });
  }

  for (final duration in ['6', '2', '3.0']) {
    test(
      'an unbuffered seek defers the distant tail only on confirmed long media ($duration)',
      () async {
        final rows = ['third', 'fourth', 'fifth', 'sixth', 'seventh']
            .map(
              (label) =>
                  '#EXTINF:${label == 'sixth' ? duration : '6'},\n$label.ts\n',
            )
            .join();
        final media = _media.replaceFirst(
          '#EXT-X-ENDLIST',
          '$rows#EXT-X-ENDLIST',
        );
        final site = _Site();
        final bridge = await site.begin(
          _plan(direct: true, fresh: true, media: media),
          direct: true,
        );
        final urls = await _mediaSegments(bridge);
        expect(urls, hasLength(7));
        Future<void> read(int n) async {
          expect((await http.get(urls[n], headers: _range)).bodyBytes, _body);
          await pumpEventQueue();
        }

        await read(0);
        expect(site.requests, contains(_child.resolve('third.ts')));
        await read(4);
        expect(site.requests, contains(_child.resolve('sixth.ts')));
        final tail = _child.resolve('seventh.ts');
        expect(site.requests.contains(tail), duration != '6');
        await read(5);
        expect(site.requests.where((r) => r == tail), hasLength(1));
        expect(site.failures, isEmpty);
      },
    );
  }

  group('verified VOD with isolated mid-roll clock resets', () {
    String media({bool ordinary = false}) {
      final text = StringBuffer('#EXTM3U\n#EXT-X-TARGETDURATION:8\n');
      for (final (i, n) in [10, 5, 21, 4, 25].indexed) {
        text.writeln('#EXT-X-DISCONTINUITY');
        for (var j = 0; j < n; j++) {
          final length = switch (i) {
            1 => [5.567, 2.933, 5.700, 3.333, 1.533][j],
            3 => [6.667, 2.133, 3.233, 5.433][j],
            _ => 4.0,
          };
          text.writeln('#EXTINF:${ordinary ? 4.0 : length},');
          text.writeln(i == 0 && j == 0 ? 'first.ts' : 's-$i-$j.ts');
        }
      }
      return (text..writeln('#EXT-X-ENDLIST')).toString();
    }

    test(
      'unrecognised discontinuities and changed openings never start work',
      () {
        final piece = media();
        expect(_plan(media: media(ordinary: true)).supportsOpening, isFalse);
        expect(
          _plan(media: piece.replaceFirst('6.667', '6.668')).supportsOpening,
          isFalse,
        );
        expect(
          _plan(
            media: piece,
            checked: _child.resolve('other.ts'),
          ).supportsOpening,
          isFalse,
        );
        expect(_plan(media: piece).supportsOpening, isTrue);
      },
    );

    final insert = _child.resolve('s-1-0.ts');
    test('unrepresentable EXTINF never reaches speculative arithmetic', () {
      for (final value in ['1e308', 'NaN', '-1', '0', 'Infinity']) {
        for (final sample in ['4.0', '5.567']) {
          expect(
            _plan(media: media().replaceFirst(sample, value)).supportsOpening,
            isFalse,
            reason: '$sample -> $value',
          );
        }
      }
    });

    test('an insert denial blocks the origin on demand only', () async {
      for (final status in [403, 429, 503]) {
        final site = _Site()
          ..override = (req) => req.url == insert
              ? http.Response(
                  '',
                  status,
                  request: req,
                  headers: {'retry-after': '30'},
                )
              : null;
        final bridge = await site.begin(_plan(fresh: true, media: media()));
        expect(site.failures, isEmpty);
        final count = site.requests.length;
        for (var i = 0; i < 2; i++) {
          final response = await http.get(bridge.uri, headers: _range);
          expect(response.statusCode, greaterThanOrEqualTo(400));
          expect(site.requests, hasLength(count));
        }
        expect(site.failures, [status]);
      }
    });

    test('restricted proof is never reused, checked once on demand', () async {
      for (final restrictions in [
        {'cache-control': 'no-store'},
        {'cache-control': 'private'},
        {'vary': 'accept'},
        {'set-cookie': 'synthetic'},
      ]) {
        final site = _Site()
          ..override = (req) => req.url == insert
              ? http.Response.bytes(
                  Uint8List(8192),
                  206,
                  request: req,
                  headers: {
                    ...restrictions,
                    'content-range': 'bytes 0-8191/12345',
                  },
                )
              : null;
        final bridge = await site.begin(_plan(fresh: true, media: media()));
        expect(site.requests.where((u) => u == insert), hasLength(1));
        await _firstLocal(bridge.uri);
        expect(site.requests.where((u) => u == insert), hasLength(2));
        expect(site.failures, isEmpty);
      }
    });

    test(
      'a stalled proof cannot cost two timeouts or block its successor',
      () async {
        final gate = Completer<void>();
        final site = _Site();
        var attempts = 0;
        final bridge = await NativeMediaBridge.start(
          _master,
          manifestOnly: true,
          readAheadPublicHls: true,
          primeHls: true,
          verifiedVod: _plan(fresh: true, media: media()),
          clientFactory: () => MockClient((req) async {
            if (req.url == insert && attempts++ == 0) {
              await gate.future;
              return http.Response(
                '',
                429,
                request: req,
                headers: {'retry-after': '20'},
              );
            }
            return site.reply(req);
          }),
          onFailure: (f) => site.failures.add(f.status),
        );
        addTearDown(bridge.dispose);
        await pumpEventQueue();
        expect(attempts, 1);
        final sw = Stopwatch()..start();
        final decoder = _firstLocal(bridge.uri);
        final timer = Timer(const Duration(milliseconds: 1600), () {
          if (!gate.isCompleted) gate.complete();
        });
        addTearDown(timer.cancel);
        final first = await decoder;
        sw.stop();
        if (!gate.isCompleted) gate.complete();
        await pumpEventQueue();
        expect((await http.get(first, headers: _range)).bodyBytes, _body);
        expect(site.failures, isEmpty);
        expect(sw.elapsedMilliseconds, lessThan(1000));
        expect(attempts, 2);
      },
    );

    test(
      'prepare exactly two prefix proofs and only the verified opening TS',
      () async {
        final data = media();
        final site = _Site();
        final firstAd = _child.resolve('s-1-0.ts');
        final secondAd = _child.resolve('s-3-0.ts');
        site.override = (request) {
          if (request.url == firstAd || request.url == secondAd) {
            expect(request.headers['Range'], 'bytes=0-8191');
            return http.Response.bytes(
              Uint8List(8192),
              206,
              request: request,
              headers: {'content-range': 'bytes 0-8191/12345'},
            );
          }
          return null;
        };
        final bridge = await site.begin(_plan(fresh: true, media: data));
        expect(site.requests, unorderedEquals([firstAd, secondAd, _first]));
        final master = await http.get(bridge.uri, headers: _range);
        final video = Uri.parse(
          const LineSplitter()
              .convert(master.body)
              .firstWhere((s) => !s.startsWith('#')),
        );
        final playlist = await http.get(video, headers: _range);
        // Content at both predicted insertion points differed. Preserve every scene.
        expect('#EXTINF:'.allMatches(playlist.body).length, 65);
        expect(playlist.body, contains('#EXT-X-DISCONTINUITY'));
        final first = Uri.parse(
          const LineSplitter()
              .convert(playlist.body)
              .firstWhere((s) => !s.startsWith('#')),
        );
        expect((await http.get(first, headers: _range)).bodyBytes, _body);
        expect(site.requests.where((u) => u == _first), hasLength(1));
        expect(
          site.requests.where((u) => u == firstAd || u == secondAd),
          hasLength(2),
        );
      },
    );
  });

  for (final direct in [true, false]) {
    for (final fresh in [true, false]) {
      test(
        'prepares only one verified TS, single claim (direct=$direct, fresh=$fresh)',
        () async {
          final site = _Site();
          final plan = _plan(direct: direct, fresh: fresh);
          final bridge = await site.begin(plan, direct: direct);
          final wanted = [
            if (!fresh) ...[if (!direct) _master, _child],
            _first,
          ];
          expect(site.requests, wanted);
          expect(plan.move(direct ? _child : _master, {}), isNull);
          final first = await _firstLocal(bridge.uri, direct: direct);
          expect(site.requests, wanted);
          expect(bridge.deliveredKiB, 0);
          expect((await http.get(first, headers: _range)).bodyBytes, _body);
          expect(site.requests.where((u) => u == _first), hasLength(1));
          await pumpEventQueue();
          expect(bridge.deliveries.complete, 1);
          expect((await http.get(first, headers: _range)).bodyBytes, _body);
          expect(site.requests.where((u) => u == _first), hasLength(2));
        },
      );
    }
  }
  test(
    'an opening cannot cross root, effective headers, trust or verified first occurrence',
    () async {
      final site = _Site();
      await site.begin(_plan(), root: _child);
      await site.begin(_plan(), headers: const {'Accept': '*/*'});
      await site.begin(_plan(strict: true));
      await site.begin(_plan(), strict: true);
      await site.begin(_plan(checked: _child.resolve('next.ts')));
      expect(site.requests, isEmpty);
    },
  );
  for (final target in [_master, _child]) {
    test(
      'missing, changed or restricted ${target.path} cannot trigger media',
      () async {
        for (final change in [
          'bytes',
          'private',
          'redirect',
          'vary',
          'cookie',
          'stale',
        ]) {
          final site = _Site()
            ..override = (req) {
              if (req.url != target) return null;
              final text = target == _master ? _root : _media;
              return http.Response.bytes(
                utf8.encode(
                  change == 'bytes'
                      ? text
                            .replaceFirst('v/', 'w/')
                            .replaceFirst('first.ts', 'new.ts')
                      : text,
                ),
                change == 'redirect' ? 302 : 200,
                request: req,
                headers: {
                  if (change == 'private') 'cache-control': 'no-store',
                  if (change == 'redirect') 'location': '/new.m3u8',
                  if (change == 'vary') 'vary': 'User-Agent',
                  if (change == 'cookie') 'set-cookie': 'synthetic',
                  if (change == 'stale') 'cache-control': 'max-age=0',
                },
              );
            };
          await site.begin(_plan());
          expect(site.requests, [
            _master,
            if (target == _child) _child,
          ], reason: change);
          expect(site.failures, isEmpty);
        }
      },
    );
  }
  test(
    'conditional playlist reads invalidate every staged descendant',
    () async {
      for (final root in [true, false]) {
        final site = _Site();
        final bridge = await site.begin(_plan(fresh: true));
        Future<Uri> next(Uri current, bool conditional) async {
          final response = await http.get(
            current,
            headers: {..._range, if (conditional) 'If-Range': '"current-only"'},
          );
          expect(response.statusCode, 200);
          return Uri.parse(
            const LineSplitter()
                .convert(response.body)
                .firstWhere((line) => !line.startsWith('#')),
          );
        }

        final media = await next(bridge.uri, root);
        final first = await next(media, !root);
        expect(site.requests, [_first, if (root) _master, _child]);
        expect((await http.get(first, headers: _range)).bodyBytes, _body);
        expect(site.requests.where((u) => u == _first), hasLength(2));
      }
    },
  );

  test(
    'a nonmatching range or conditional decoder request drops the opening',
    () async {
      for (final h in [
        const <String, String>{},
        {'Range': 'bytes=5-'},
        {..._range, 'If-Range': '"changed"'},
        {..._range, 'If-None-Match': '"changed"'},
        {..._range, 'If-Match': '"changed"'},
        {..._range, 'If-Modified-Since': 'Sun, 06 Nov 1994 08:49:37 GMT'},
        {..._range, 'If-Unmodified-Since': 'Sun, 06 Nov 1994 08:49:37 GMT'},
      ]) {
        final site = _Site();
        final bridge = await site.begin(_plan(fresh: true));
        final first = await _firstLocal(bridge.uri);
        expect(site.requests, [_first]);
        await http.get(first, headers: h);
        expect(site.requests.where((u) => u == _first), hasLength(2));
        await http.get(first, headers: _range);
        expect(site.requests.where((u) => u == _first), hasLength(3));
      }
    },
  );

  test(
    'a successful looking TS at the wrong offset cannot be adopted',
    () async {
      final site = _Site();
      var gets = 0;
      site.override = (req) {
        if (req.url != _first || gets++ > 0) return null;
        return http.Response.bytes(
          _body.sublist(188),
          206,
          request: req,
          headers: {
            'content-type': 'video/mp2t',
            'content-range': 'bytes 188-${_body.length - 1}/${_body.length}',
          },
        );
      };
      final bridge = await site.begin(_plan(fresh: true));
      final first = await _firstLocal(bridge.uri);
      final reply = await http.get(first, headers: _range);
      expect(gets, 2);
      expect(reply.bodyBytes, _body);
      expect(bridge.deliveries.complete, 0);
      expect(site.failures, isEmpty);
    },
  );

  test(
    'a redirect does not leave the checked origin until the first decoder read',
    () async {
      final remote = Uri.parse('https://other.example.test/part.ts');
      final site = _Site()
        ..override = (req) => req.url == _first
            ? http.Response(
                '',
                302,
                request: req,
                headers: {'location': remote.toString()},
              )
            : null;
      final bridge = await site.begin(_plan(fresh: true));
      final first = await _firstLocal(bridge.uri);
      expect(site.requests, [_first]);
      expect(site.failures, isEmpty);
      expect((await http.get(first, headers: _range)).bodyBytes, _body);
      expect(site.requests.where((u) => u == remote), hasLength(1));
      expect(site.failures, isEmpty);
    },
  );

  test(
    'the prefix cannot outlive the rechecked playlist even when the decoder is late',
    () async {
      final site = _Site();
      final bridge = await site.begin(
        _plan(fresh: true, age: const Duration(milliseconds: 7500)),
      );
      final first = await _firstLocal(bridge.uri);
      expect(site.requests, [_first]);
      await Future<void>.delayed(const Duration(milliseconds: 510));
      expect((await http.get(first, headers: _range)).bodyBytes, _body);
      expect(site.requests.where((u) => u == _first), hasLength(2));
      expect(bridge.deliveries.complete, 0);
    },
  );

  test(
    'an unclaimed TS cannot keep downloading beyond its manifest window',
    () async {
      final stopped = Completer<void>();
      final stream = StreamController<List<int>>(onCancel: stopped.complete);
      stream.add(_body);
      final bridge = await NativeMediaBridge.start(
        _master,
        manifestOnly: true,
        readAheadPublicHls: true,
        primeHls: true,
        verifiedVod: _plan(fresh: true, age: const Duration(seconds: 7)),
        clientFactory: () => MockClient.streaming(
          (request, _) async =>
              http.StreamedResponse(stream.stream, 200, request: request),
        ),
      );
      addTearDown(() async {
        await bridge.dispose();
        await stream.close();
      });
      await pumpEventQueue();
      expect(stream.hasListener, isTrue);
      await stopped.future.timeout(const Duration(seconds: 2));
      expect(bridge.deliveredKiB, 0);
    },
  );

  test(
    'dispose while a root is loading cannot fetch a child or publish a denial',
    () async {
      for (final status in [200, 429]) {
        final gate = Completer<void>();
        final paths = <Uri>[];
        final errors = <int?>[];
        final bridge = await NativeMediaBridge.start(
          _master,
          manifestOnly: true,
          readAheadPublicHls: true,
          verifiedVod: _plan(),
          primeHls: true,
          clientFactory: () => MockClient((req) async {
            paths.add(req.url);
            await gate.future;
            return http.Response(_root, status, request: req);
          }),
          onFailure: (f) => errors.add(f.status),
        );
        await pumpEventQueue();
        await bridge.dispose();
        gate.complete();
        await pumpEventQueue();
        expect(paths, [_master]);
        expect(errors, isEmpty);
      }
    },
  );

  test(
    'one large opening pauses at 2 MiB, then drains its original GET',
    () async {
      const size = 64 * 1024, count = 40;
      final chunk = Uint8List(size)..[0] = 0x47;
      var pulled = 0, gets = 0;
      Stream<List<int>> bytes() async* {
        for (var i = 0; i < count; i++) {
          pulled++;
          yield chunk;
        }
      }

      final bridge = await NativeMediaBridge.start(
        _master,
        manifestOnly: true,
        readAheadPublicHls: true,
        primeHls: true,
        verifiedVod: _plan(fresh: true),
        clientFactory: () => MockClient.streaming((req, _) async {
          if (req.url == _first) gets++;
          return http.StreamedResponse(
            req.url == _first ? bytes() : Stream.value(_body),
            200,
            headers: {'content-type': 'video/mp2t'},
            request: req,
            contentLength: req.url == _first ? count * size : _body.length,
          );
        }),
      );
      addTearDown(bridge.dispose);
      final first = await _firstLocal(bridge.uri);
      await pumpEventQueue();
      expect(pulled, 32);
      // Keep the loopback peer open until the upstream completion callback.
      // A one-shot http.get can close its socket on the last advertised byte.
      final decoder = http.Client();
      addTearDown(decoder.close);
      expect(
        (await decoder.get(first, headers: _range)).bodyBytes.length,
        count * size,
      );
      await pumpEventQueue();
      expect(pulled, count);
      expect(gets, 1);
      expect(bridge.deliveries.prefix, 1);
    },
  );

  test(
    'a recently advancing playlist finishes once within the handoff grace',
    () async {
      final body = utf8.encode(_root);
      final head = StreamController<List<int>>();
      head.add(body.sublist(0, 16));
      final site = _Site();
      var attempts = 0;
      final bridge = await NativeMediaBridge.start(
        _master,
        manifestOnly: true,
        readAheadPublicHls: true,
        primeHls: true,
        verifiedVod: _plan(),
        clientFactory: () => MockClient.streaming((request, _) async {
          if (request.url == _master && attempts++ == 0) {
            return http.StreamedResponse(
              head.stream,
              200,
              request: request,
              contentLength: body.length,
            );
          }
          final response = site.reply(http.Request('GET', request.url));
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            request: request,
            headers: response.headers,
            contentLength: response.bodyBytes.length,
          );
        }),
      );
      addTearDown(bridge.dispose);
      await pumpEventQueue();
      expect(head.hasListener, isTrue);
      final next = _firstLocal(bridge.uri);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      head.add(body.sublist(16));
      await head.close();
      await next;
      expect(attempts, 1);
      expect(site.requests.where((u) => u == _child), hasLength(1));
    },
  );

  for (final slow in [_master, _child, _first]) {
    test(
      'a stalled speculative ${slow.path} never holds a live open',
      () async {
        final gate = Completer<void>();
        final site = _Site();
        var attempts = 0;
        final bridge = await NativeMediaBridge.start(
          _master,
          manifestOnly: true,
          readAheadPublicHls: true,
          primeHls: true,
          verifiedVod: _plan(fresh: slow == _first),
          onFailure: (failure) => site.failures.add(failure.status),
          clientFactory: () => MockClient((request) async {
            if (request.url == slow && attempts++ == 0) {
              await gate.future;
              return http.Response('', 429, request: request);
            }
            return site.reply(request);
          }),
        );
        addTearDown(bridge.dispose);
        await pumpEventQueue();
        expect(attempts, 1);
        final clock = Stopwatch()..start();
        final first = await _firstLocal(bridge.uri);
        final result = await http.get(first, headers: _range);
        clock.stop();
        gate.complete();
        await pumpEventQueue();
        expect(result.bodyBytes, _body);
        expect(site.failures, isEmpty);
        expect(attempts, 2);
        expect(clock.elapsedMilliseconds, lessThan(1000));
      },
    );
  }
  test(
    'a restricted TS is closed before adoption and fetched on demand',
    () async {
      for (final restrictions in [
        {'cache-control': 'no-store'},
        {'Cache-Control': 'no-store'},
        {'Cache-Control': 'private'},
        {'Set-Cookie': 'synthetic'},
        {'Vary': 'Accept'},
      ]) {
        var subscriptions = 0, oneShots = 0;
        Stream<List<int>> bytes() async* {
          subscriptions++;
          yield _body;
        }

        final bridge = await NativeMediaBridge.start(
          _master,
          manifestOnly: true,
          readAheadPublicHls: true,
          primeHls: true,
          verifiedVod: _plan(fresh: true),
          clientFactory: () => MockClient.streaming((req, _) async {
            if (req.url == _first) oneShots++;
            return http.StreamedResponse(
              req.url == _first ? bytes() : Stream.value(_body),
              200,
              headers: {'content-type': 'video/mp2t', ...restrictions},
              request: req,
              contentLength: _body.length,
            );
          }),
        );
        addTearDown(bridge.dispose);
        final first = await _firstLocal(bridge.uri);
        expect(oneShots, 1);
        expect(subscriptions, 0);
        expect((await http.get(first, headers: _range)).bodyBytes, _body);
        expect(subscriptions, 1);
        expect(oneShots, 2);
        expect(bridge.deliveries.complete, 0);
        expect(bridge.deliveries.prefix, 0);
      }
    },
  );

  for (final blocked in [_master, _child, _first]) {
    test(
      'a denial at ${blocked.path} only affects the consuming open, once',
      () async {
        for (final status in [403, 429]) {
          final site = _Site()
            ..override = (req) => req.url == blocked
                ? http.Response(
                    '',
                    status,
                    request: req,
                    headers: {'retry-after': '30'},
                  )
                : null;
          final bridge = await site.begin(_plan());
          expect(site.failures, isEmpty);
          final index = [_master, _child, _first].indexOf(blocked);
          final expected = [_master, _child, _first].take(index + 1);
          expect(site.requests, expected);
          final url = blocked == _first
              ? await _firstLocal(bridge.uri)
              : bridge.uri;
          expect(
            (await http.get(url, headers: _range)).statusCode,
            greaterThanOrEqualTo(400),
          );
          expect(site.requests, expected);
          expect(site.failures, [status]);
          if (blocked != _first) {
            expect(
              (await http.get(url, headers: _range)).statusCode,
              greaterThanOrEqualTo(400),
            );
            expect(site.requests, expected);
            expect(site.failures, [status]);
          }
        }
      },
    );
  }
}
