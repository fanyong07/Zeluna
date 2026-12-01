import 'dart:convert';
import 'dart:io';

import 'package:anime/src/shared_ui/poster_byte_cache.dart';
import 'package:anime/src/shared_ui/poster_image_provider_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('poster-bytes-test-');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test(
    'two sizes share one HTTP transfer; a new cache can read it offline',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = http.Client();
      addTearDown(client.close);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add([1, 2, 3]);
        await request.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/a.png';
      final cache = PosterByteCache(client: client, root: () async => root);
      final reads = await Future.wait([cache.load(url), cache.load(url)]);
      expect(reads, [
        [1, 2, 3],
        [1, 2, 3],
      ]);
      expect(requests, 1);
      final offline = PosterByteCache(
        client: MockClient((_) => throw StateError('network must not be used')),
        root: () async => root,
      );
      expect(await offline.load(url), [1, 2, 3]);
    },
  );
  test(
    'failures are retryable and forbidden or stale responses are never persisted',
    () async {
      var n = 0;
      final cache = PosterByteCache(
        root: () async => root,
        client: MockClient((_) async {
          n++;
          return http.Response.bytes(
            [n],
            n == 1 ? 503 : 200,
            headers: {
              'content-type': 'image/png',
              'cache-control': n == 2 ? 'no-store' : 'max-age=0',
            },
          );
        }),
      );
      const url = 'https://example.test/a';
      await expectLater(cache.load(url), throwsFormatException);
      for (var i = 2; i <= 4; i++) {
        expect(await cache.load(url), [i]);
      }
    },
  );
  test(
    'replacement in the same disk slot cannot return another image',
    () async {
      const a = 'https://example.test/a';
      final slot = sha256.convert(utf8.encode(a)).bytes.first;
      final b = Iterable.generate(10000, (i) => '$a$i').firstWhere(
        (url) => sha256.convert(utf8.encode(url)).bytes.first == slot,
      );
      var calls = 0;
      final cache = PosterByteCache(
        root: () async => root,
        client: MockClient((request) async {
          calls++;
          return http.Response.bytes(
            [request.url.toString() == a ? 1 : 2],
            200,
            headers: {'content-type': 'image/png'},
          );
        }),
      );
      expect(await cache.load(a), [1]);
      expect(await cache.load(b), [2]);
      expect(await cache.load(a), [1]);
      expect(calls, 3);
    },
  );
  test('disk failure does not hide downloaded images', () async {
    final cache = PosterByteCache(
      root: () async => throw const FileSystemException(),
      client: MockClient((_) async => http.Response.bytes([42], 200)),
    );
    expect(await cache.load('https://example.test/a'), [42]);
  });
  test('private, signed and custom URLs keep the original image path', () {
    for (final url in [
      'https://image.tmdb.org/t/p/w500/a.jpg?token=example',
      'http://192.168.1.1/test',
      'https://selfhosted.example/api/v3/catalog/image?url=https%3A%2F%2Flain.bgm.tv%2Fa.jpg',
    ]) {
      expect(
        createPosterImageProvider(url, allowHtmlFallback: false),
        isA<NetworkImage>(),
      );
    }
    expect(
      createPosterImageProvider(
        'https://image.tmdb.org/t/p/w500/a.jpg',
        allowHtmlFallback: false,
      ),
      isA<PosterImageProvider>(),
    );
  });
}
