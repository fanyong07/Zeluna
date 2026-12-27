import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  if (!Platform.isWindows) return;
  final source = Uri.parse('https://media.example.test/next.mp4');
  const start = {'Range': 'bytes=0-'};
  final data = Uint8List.fromList(List<int>.generate(610000, (i) => i % 251));
  http.Response media(http.Request request, [int offset = 0]) =>
      http.Response.bytes(
        Uint8List.sublistView(data, offset),
        206,
        request: request,
        headers: {
          'content-type': 'video/mp4',
          'etag': '"version1"',
          'content-range': 'bytes $offset-${data.length - 1}/${data.length}',
        },
      );
  Future<NativeMediaBridge> prime(
    Future<http.Response> Function(http.Request) handler, {
    Map<String, String> headers = const {},
    Uri? target,
    void Function(int?)? failed,
  }) async {
    final bridge = await NativeMediaBridge.start(
      target ?? source,
      recoverPublicMp4: true,
      primeMp4: true,
      headers: headers,
      onFailure: (e) => failed?.call(e.status),
      clientFactory: () => MockClient(handler),
    );
    addTearDown(bridge.dispose);
    return bridge;
  }

  test('a verified CDN MP4 can have an extensionless HTTPS path', () async {
    final calls = <Uri>[];
    final opaque = source.resolve('vod/delivery/5bca27d9');
    final b = await prime((r) async {
      calls.add(r.url);
      return media(r);
    }, target: opaque);
    await pumpEventQueue();
    expect(calls, [opaque]);
    expect((await http.get(b.uri, headers: start)).bodyBytes, data);
    expect(calls, [opaque]);
  });

  test(
    'a late decoder consumes the live byte stream once without losing a prefix',
    () async {
      final calls = <http.Request>[];
      final b = await prime((r) async {
        calls.add(r);
        return media(r);
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, hasLength(1));
      expect(calls.single.url, source);
      expect(calls.single.headers['Range'], 'bytes=0-');
      expect(calls.single.headers['Accept-Encoding'], 'identity');
      final first = await http.get(b.uri, headers: start);
      expect(first.statusCode, 206);
      expect(first.bodyBytes, data);
      expect(calls, hasLength(1));
      final again = await http.get(b.uri, headers: start);
      expect(again.bodyBytes, data);
      expect(calls, hasLength(2));
    },
  );

  test(
    'a decoder seek or a conditional read cannot claim a staged prefix',
    () async {
      for (final request in [
        {'Range': 'bytes=80-'},
        {...start, 'If-Range': '"other"'},
      ]) {
        final calls = <http.Request>[];
        final b = await prime((r) async {
          calls.add(r);
          return media(r, r.headers['Range'] == 'bytes=80-' ? 80 : 0);
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final first = await http.get(b.uri, headers: request);
        expect(calls, hasLength(2));
        expect(calls.last.headers['If-Range'], request['If-Range']);
        expect(
          first.bodyBytes,
          data.sublist(request.containsKey('If-Range') ? 0 : 80),
        );
        await http.get(b.uri, headers: start);
        expect(calls, hasLength(3));
      }
    },
  );

  test(
    'an origin denial never affects the previous episode or repeats on adoption',
    () async {
      for (final status in [403, 429]) {
        final errors = <int?>[];
        var calls = 0;
        final b = await prime((r) async {
          calls++;
          return http.Response('', status, headers: {'retry-after': '60'});
        }, failed: errors.add);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(calls, 1);
        expect(errors, isEmpty);
        expect((await http.get(b.uri, headers: start)).statusCode, 502);
        expect(calls, 1);
        expect(errors, [status]);
      }
    },
  );

  test(
    'speculation is not allowed on signed URLs, custom headers or other formats',
    () async {
      var calls = 0;
      for (final item in <(String, Map<String, String>)>[
        ('next.mp4?id=test', {}),
        ('next.mp4#x', {}),
        ('next.mp4', {'X-Site': 'abc'}),
        ('next.m3u8', {}),
        ('manifest.mpd', {}),
        ('next.mp4', {'Referer': 'https://site.example.test/?id=a'}),
        ('http://media.example.test/next.mp4', {}),
      ]) {
        await prime(
          (r) async {
            calls++;
            return media(r);
          },
          target: source.resolve(item.$1),
          headers: item.$2,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 0);
    },
  );

  test(
    'an upstream redirect is only followed on demand and uses normal policy',
    () async {
      final paths = <String>[];
      final b = await prime((r) async {
        paths.add(r.url.path);
        return r.url == source
            ? http.Response('', 302, headers: {'location': '/final.mp4'})
            : media(r);
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(paths, ['/next.mp4']);
      expect((await http.get(b.uri, headers: start)).bodyBytes, data);
      expect(paths, ['/next.mp4', '/final.mp4']);
    },
  );
}
