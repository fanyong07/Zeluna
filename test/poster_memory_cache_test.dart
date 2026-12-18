import 'dart:io';
import 'package:anime/src/shared_ui/poster_byte_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('equivalent URL keys share an in-flight download', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = http.Client();
    addTearDown(client.close);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      requests++;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add([4, 5, 6]);
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/same.png';
    final cache = PosterByteCache(client: client, root: () async => root);

    final first = cache.load(' $url ');
    final second = cache.load(url);
    expect(await first, [4, 5, 6]);
    expect(await second, [4, 5, 6]);
    expect(requests, 1);
  });
  test('memory reuse is bounded, respects cache policy and retries', () async {
    var calls = 0;
    final cache = PosterByteCache(
      memoryLimit: 2,
      root: () async => throw const FileSystemException(),
      client: MockClient((req) async {
        calls++;
        return http.Response.bytes(
          [calls],
          calls == 1 ? 503 : 200,
          headers: {
            'content-type': 'image/png',
            'cache-control': req.url.path == '/private'
                ? 'no-store'
                : 'max-age=60',
          },
        );
      }),
    );
    const base = 'https://example.test';
    await expectLater(cache.load('$base/a'), throwsFormatException);
    for (final path in ['a', 'b', 'a', 'c', 'a', 'b']) {
      await cache.load('$base/$path');
    }
    expect(calls, 5);
    await cache.invalidate(' $base/a ');
    await cache.load('$base/a');
    expect(calls, 6);
    await cache.load('$base/private');
    await cache.load('$base/private');
    expect(calls, 8);
  });

  test('zero memory limit skips in-memory retention safely', () async {
    final cache = PosterByteCache(
      memoryLimit: 0,
      root: () async => throw const FileSystemException(),
      client: MockClient(
        (_) async => http.Response.bytes(
          [1],
          200,
          headers: {'content-type': 'image/png', 'cache-control': 'max-age=60'},
        ),
      ),
    );
    expect(await cache.load('https://example.test/a'), [1]);
  });
}
