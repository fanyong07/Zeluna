import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/shared_ui/poster_byte_cache.dart';
import 'package:anime/src/shared_ui/poster_image_provider_io.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'anime cache and preloading stay separate from other images and preferences',
    () {
      const url = 'https://lain.bgm.tv/pic/cover/l/c0/ab/1.jpg';
      final ordinary = createPosterImageProvider(url, allowHtmlFallback: false);
      final anime = createPosterImageProvider(
        url,
        allowHtmlFallback: false,
        anime: true,
      );
      expect(ordinary, isNot(equals(anime)));
      expect(anime, isA<PosterImageProvider>());
      expect(canWarmAnimePoster(url), isTrue);
      for (final unsafe in [
        '$url?private=1',
        'http://lain.bgm.tv/cover.jpg',
        'https://custom.example.com/poster.jpg',
        'https://user@lain.bgm.tv/pic.png',
        'https://lain.bgm.tv/pic/user/l/00/1.jpg',
      ]) {
        expect(canWarmAnimePoster(unsafe), isFalse);
      }
      final prefs = HomePreferences.fromJson(const {});
      expect(prefs.preloadAnimeCovers, isTrue);
      final changed = prefs.copyWith(preloadAnimeCovers: false);
      expect(
        HomePreferences.fromJson(changed.toJson()).preloadAnimeCovers,
        isFalse,
      );
      expect(changed.personalizedRecommendations, isTrue);
    },
  );
  late Directory root;
  late int transfers;
  const a = 'https://lain.bgm.tv/a.jpg';
  setUp(() async {
    root = await Directory.systemTemp.createTemp('anime-art-');
    transfers = 0;
  });
  tearDown(() => root.delete(recursive: true));
  PosterByteCache cache({bool anime = true}) => PosterByteCache(
    root: () async => root,
    anime: anime,
    client: MockClient((request) async {
      transfers++;
      return http.Response.bytes(
        [request.url.toString() == a ? 1 : 2],
        200,
        headers: {'content-type': 'image/jpeg'},
      );
    }),
  );

  test(
    'anime covers survive a v1 collision and restart without stealing the old slot',
    () async {
      final slot = sha256.convert(utf8.encode(a)).bytes.first;
      final b = Iterable.generate(10000, (i) => '$a$i').firstWhere(
        (url) => sha256.convert(utf8.encode(url)).bytes.first == slot,
      );
      final other = cache(anime: false);
      expect(await other.load(a), [1]);
      final upgraded = cache();
      expect(await upgraded.load(a), [1]);
      expect(await upgraded.load(b), [2]);
      final reboot = cache();
      expect(await reboot.load(a), [1]);
      expect(await reboot.load(b), [2]);
      expect(await other.load(a), [1]);
      expect(transfers, 2);
    },
  );

  test(
    'stale images are revalidated and a 304 refreshes their lifetime',
    () async {
      var now = DateTime.now().toUtc();
      final headers = <Map<String, String>>[];
      PosterByteCache make() => PosterByteCache(
        anime: true,
        root: () async => root,
        now: () => now,
        client: MockClient((request) async {
          headers.add(request.headers);
          if (headers.length == 1) {
            return http.Response.bytes(
              [42],
              200,
              headers: {
                'content-type': 'image/webp',
                'etag': '"v1"',
                'last-modified': 'Wed, 21 Oct 2015 07:28:00 GMT',
                'cache-control': 'public, max-age=60',
                'age': '45',
              },
            );
          }
          return http.Response.bytes(
            [],
            304,
            headers: {'cache-control': 'max-age=120'},
          );
        }),
      );
      final first = make();
      expect(await first.load(a), [42]);
      now = now.add(const Duration(seconds: 16));
      expect(await first.load(a), [42]);
      expect(headers.last['if-none-match'], '"v1"');
      expect(
        headers.last['if-modified-since'],
        'Wed, 21 Oct 2015 07:28:00 GMT',
      );
      now = now.add(const Duration(seconds: 100));
      expect(await make().load(a), [42]);
      expect(headers, hasLength(2));
    },
  );

  test(
    'no-cache requires validation every time, no-store revokes even on 304',
    () async {
      final store = PosterByteCache(
        anime: true,
        root: () async => root,
        memoryLimit: 65536,
        client: MockClient((request) async {
          transfers++;
          if (transfers == 2) {
            expect(request.headers['if-none-match'], '"original"');
            return http.Response.bytes(
              [],
              304,
              headers: {'cache-control': 'no-store'},
            );
          }
          expect(request.headers['if-none-match'], isNull);
          return http.Response.bytes(
            [transfers],
            200,
            headers: {
              'content-type': 'image/png',
              'etag': '"original"',
              'cache-control': 'no-cache',
            },
          );
        }),
      );
      expect(await store.load(a), [1]);
      expect(await store.load(a), [1]);
      expect((await store.usage()).count, 0);
      expect(await store.load(a), [3]);
    },
  );

  test(
    'clear is isolated, survives restart and supersedes an in-flight request',
    () async {
      final pending = Completer<http.Response>();
      final started = Completer<void>();
      final store = PosterByteCache(
        anime: true,
        root: () async => root,
        memoryLimit: 1024,
        client: MockClient((request) async {
          started.complete();
          return pending.future;
        }),
      );
      await cache(anime: false).load(a);
      await store.load(a);
      final load = store.load('https://lain.bgm.tv/another');
      await started.future;
      await store.clearAnimeCovers();
      pending.complete(
        http.Response.bytes([3], 200, headers: {'content-type': 'image/png'}),
      );
      await load;
      expect(await store.usage(), (count: 0, bytes: 0));
      expect(await cache(anime: false).load(a), [1]);
      expect(transfers, 1);
      expect(await cache().load(a), [1]);
      expect(transfers, 2);
    },
  );

  test(
    'usage reflects other writers and storage reclamation after the first read',
    () async {
      final observer = cache();
      expect(await observer.usage(), (count: 0, bytes: 0));
      final writer = cache();
      await writer.load(a);
      await writer.load('$a/1');
      expect(await observer.usage(), await writer.usage());
      await writer.invalidate(a);
      expect((await observer.usage()).count, 1);
      await observer.clearAnimeCovers();
      expect(await writer.usage(), (count: 0, bytes: 0));
    },
  );

  test(
    'failed decoding of a migrated slot will not re-import it repeatedly',
    () async {
      final legacy = cache(anime: false);
      await legacy.load(a);
      final upgraded = cache();
      await upgraded.load(a);
      expect(transfers, 1);
      await upgraded.invalidate(a);
      await upgraded.load(a);
      expect(transfers, 2);
      await legacy.load(a);
      expect(transfers, 2);
    },
  );

  test(
    'one thousand fresh covers survive restart and offline revisits',
    () async {
      final store = PosterByteCache(
        anime: true,
        root: () async => root,
        client: MockClient((request) async {
          transfers++;
          return http.Response.bytes(
            utf8.encode('cover-${request.url.pathSegments.last}'),
            200,
            headers: {'content-type': 'image/jpeg'},
          );
        }),
      );
      for (var i = 0; i < 1000; i++) {
        expect(await store.load('$a/$i'), utf8.encode('cover-$i'));
      }
      expect((await store.usage()).count, 1000);
      final offline = PosterByteCache(
        anime: true,
        root: () async => root,
        client: MockClient((_) => throw const SocketException('offline')),
      );
      for (var i = 0; i < 100; i++) {
        expect(await offline.load('$a/$i'), utf8.encode('cover-$i'));
      }
      expect(transfers, 1000);
    },
  );

  test(
    'a missing lifetime defaults to a day and a new body replaces the old one',
    () async {
      var now = DateTime.now().toUtc();
      final client = MockClient((request) async {
        transfers++;
        if (transfers == 2) expect(request.headers['if-none-match'], '"v1"');
        return http.Response.bytes(
          [transfers],
          200,
          headers: {'content-type': 'image/jpeg', 'etag': '"v$transfers"'},
        );
      });
      PosterByteCache open() => PosterByteCache(
        client: client,
        anime: true,
        memoryLimit: 4096,
        root: () async => root,
        now: () => now,
      );
      final store = open();
      expect(await store.load(a), [1]);
      now = now.add(const Duration(hours: 23, minutes: 59));
      final before = open();
      expect(await before.load(a), [1]);
      // A hit records its access time off the paint path. Let that write
      // settle before a different instance replaces or removes the file.
      expect((await before.usage()).count, 1);
      now = now.add(const Duration(minutes: 1));
      expect(await store.load(a), [2]);
      final after = open();
      expect(await after.load(a), [2]);
      expect((await after.usage()).count, 1);
      expect(transfers, 2);
    },
  );

  test(
    'count and byte budgets trim least recently used entries to 90 percent',
    () async {
      var now = DateTime.now().toUtc();
      PosterByteCache limited(int count, int bytes) => PosterByteCache(
        anime: true,
        root: () async => root,
        now: () => now,
        entryLimit: count,
        byteLimit: bytes,
        client: MockClient((request) async {
          transfers++;
          return http.Response.bytes(
            List.filled(500, 32),
            200,
            headers: {'content-type': 'image/jpeg'},
          );
        }),
      );
      final first = limited(10, 50000);
      for (var i = 0; i < 9; i++) {
        now = now.add(const Duration(minutes: 2));
        await first.load('$a/$i');
      }
      now = now.add(const Duration(minutes: 2));
      await first.load('$a/0');
      now = now.add(const Duration(minutes: 2));
      await first.load('$a/9');
      expect((await first.usage()).count, 9);
      await first.load('$a/0');
      expect(transfers, 10);
      await first.load('$a/1');
      expect(transfers, 11);
      expect((await limited(200, 3000).usage()).bytes, lessThanOrEqualTo(2700));
      now = now.add(const Duration(days: 31));
      expect((await first.usage()).count, 0);
    },
  );

  test(
    'bad bytes refetch only the damaged cover; low storage never hides a download',
    () async {
      final first = cache();
      await first.load(a);
      final cover =
          await root
                  .list(recursive: true)
                  .where((f) => f is File && f.path.endsWith('.art'))
                  .single
              as File;
      final broken = await cover.readAsBytes();
      broken.last ^= 64;
      await cover.writeAsBytes(broken);
      expect(await cache().load(a), [1]);
      expect(transfers, 2);
      final noSpace = PosterByteCache(
        anime: true,
        root: () async => throw const FileSystemException('No space'),
        client: MockClient(
          (_) async => http.Response.bytes(
            [8],
            200,
            headers: {'content-type': 'image/jpeg'},
          ),
        ),
      );
      expect(await noSpace.load(a), [8]);
    },
  );

  test(
    'restricted responses and bad validators cannot survive a reboot',
    () async {
      for (final header in [
        {'cache-control': 'private, max-age=86400'},
        {'cache-control': 'no-store', 'etag': '"X"'},
        {'cache-control': 'max-age=oops'},
        {'cache-control': 'public, max-age=60oops'},
        {'cache-control': 'max-age=3600, max-age=0'},
        {'cache-control': 'max-age=300', 'age': '301'},
        {'pragma': 'no-cache'},
        {
          'cache-control': 'max-age=120',
          'date': 'Wed, 21 Oct 2015 07:28:00 GMT',
        },
        {'cache-control': 'no-cache', 'etag': 'bad'},
        {'vary': 'Cookie'},
        {'set-cookie': 'example'},
      ]) {
        final store = PosterByteCache(
          root: () async => root,
          anime: true,
          memoryLimit: 1000,
          client: MockClient(
            (_) async => http.Response.bytes(
              [++transfers],
              200,
              headers: {'content-type': 'image/png', ...header},
            ),
          ),
        );
        final first = await store.load(a);
        expect(await store.load(a), isNot(equals(first)));
        expect((await store.usage()).count, 0);
      }
    },
  );
}
