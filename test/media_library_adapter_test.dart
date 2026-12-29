import 'dart:async';
import 'dart:convert';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/sources/media_library_adapter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final kind in [MediaLibraryKind.alist, MediaLibraryKind.webdav]) {
    Future<(List<PlaybackLine>, List<String>)> lookupFixture(
      List<String> names, {
      String title = '进击银河',
      int? season = 2,
      String folder = '/',
    }) async {
      final loaded = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (kind == MediaLibraryKind.webdav) {
            return _dav([
              for (final name in names)
                _davEntry(
                  Uri(
                    pathSegments: [
                      '',
                      ...folder.split('/').where((part) => part.isNotEmpty),
                      name,
                    ],
                  ).toString(),
                ),
            ]);
          }
          if (request.url.path.endsWith('/search')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'data': {
                    'items': [
                      for (final file in names)
                        {'name': file, 'parent': folder},
                    ],
                  },
                }),
              ),
              200,
              headers: const {
                'Content-Type': 'application/json; charset=utf-8',
              },
            );
          }
          loaded.add(jsonDecode(request.body)['path'] as String);
          return http.Response(jsonEncode({'raw_url': '/episode.mkv'}), 200);
        }),
      );
      await adapter.saveLibrary(
        name: 'Fixture',
        kind: kind,
        endpoint: 'https://example.invalid/',
        secret: '',
      );
      final subject = _subject(title, source: 'bangumi', originalTitle: '进击银河');
      final lines = await adapter
          .lookup(
            subject,
            _episode(number: 2, season: season, seasonEpisode: 2),
          )
          .toList();
      return (lines, loaded);
    }

    for (final suffix in ['第二季', '第２季', '第2季']) {
      test(
        '$kind resolves $suffix from a title without explicit episode season',
        () async {
          final (lines, paths) = await lookupFixture(
            ['进击银河.S01E02.mkv', '进击银河.S02E02.mkv'],
            title: '进击银河 $suffix',
            season: null,
          );
          expect(lines, hasLength(1));
          if (kind == MediaLibraryKind.alist) {
            expect(paths, ['/进击银河.S02E02.mkv']);
          } else {
            expect(
              Uri.parse(lines.single.url!).pathSegments.last,
              '进击银河.S02E02.mkv',
            );
          }
        },
      );
    }

    for (final file in [
      '进击银河外传.S02E02.mkv',
      '进击银河.S02E02.5.mkv',
      '进击银河.S02E02-E04.mkv',
      '进击银河.S02E02.预告版.mkv',
      '进击银河 第2季 第2集预告片.mkv',
      '进击银河.S02E02.SP.mkv',
      '进击银河.S02E02.[EP03].mkv',
      '进击银河 第2季 - 02.5.mkv',
      '进击银河 第2季 - 02-04.mkv',
    ]) {
      test('$kind cannot substitute $file for a main episode', () async {
        final (lines, paths) = await lookupFixture([file]);
        expect(paths, isEmpty);
        expect(lines, isEmpty);
      });
    }
    for (final resolution in ['480p', '1080i', '1080p', '2160p', '4K']) {
      test(
        '$kind accepts a numeric title and $resolution after the episode',
        () async {
          final (lines, _) = await lookupFixture([
            '86 不存在的战区.S02E02.$resolution.mkv',
          ], title: '86 不存在的战区');
          expect(lines, hasLength(1));
        },
      );
    }

    const folder = '/进击银河 第二季';
    test('$kind rejects a conflicting season folder', () async {
      final (lines, paths) = await lookupFixture(
        ['进击银河.S01E02.mkv', '进击银河 E02.mkv'],
        folder: folder,
        season: 1,
      );
      expect(paths, isEmpty);
      expect(lines, isEmpty);
    });
    test('$kind recognizes a season from the matching series folder', () async {
      final (correct, _) = await lookupFixture([
        '进击银河 E02.mkv',
      ], folder: folder);
      expect(correct, hasLength(1));
    });
  }

  test(
    'Emby prefers TMDB identity and opens an original stream without persisting headers on the line',
    () async {
      http.Client createClient() => MockClient((request) async {
        expect(request.url.path, '/emby/Items');
        expect(request.url.queryParameters['AnyProviderIdEquals'], 'tmdb.42');
        expect(request.url.queryParameters['Fields'], contains('ProviderIds'));
        expect(request.url.queryParameters['IncludeItemTypes'], 'Movie');
        expect(request.headers['x-emby-token'], 'fixture-emby');
        expect(request.followRedirects, isFalse);
        return _items([
          {
            'Id': 'wrong-film',
            'Type': 'Movie',
            'ProviderIds': {'Tmdb': '43'},
          },
          {
            'Id': 'right-film',
            'Type': 'Movie',
            'ProviderIds': {'Tmdb': '42'},
          },
        ]);
      });
      final initial = MediaLibraryAdapter(createClient: createClient);
      await _add(
        initial,
        kind: MediaLibraryKind.emby,
        endpoint: 'https://nas.local/emby',
      );
      // A separately constructed adapter should restore saved libraries locally.
      final adapter = MediaLibraryAdapter(createClient: createClient);
      final line = await adapter.lookup(_movie(), _episode()).single;
      expect(
        line.url,
        'https://nas.local/emby/Videos/right-film/stream?static=true',
      );
      expect(line.headers, isEmpty);
      expect(line.quality, '原画');
      expect(line.id, isNot(contains('fixture-emby')));
      expect(line.clientVerified, isFalse); // Matching isn't decoding.
      expect(playbackLineCanStartImmediately(line), isTrue);
      expect(
        LocalRouteRanker.instance.cleanlinessTierOf(line),
        RouteCleanlinessTier.clean,
      );
      expect(LocalRouteRanker.canRace(line), isFalse);
      final open = adapter.playbackRequestFor(line);
      expect(open.origin, Uri.parse('https://nas.local/emby/'));
      expect(open.headers, {'X-Emby-Token': 'fixture-emby'});
      expect(
        await adapter.removeLibrary((await adapter.libraries())!.single.id),
        isTrue,
      );
      expect(() => adapter.playbackRequestFor(line), throwsStateError);
      expect(await MediaLibraryAdapter().libraries(), isEmpty);
    },
  );

  test(
    'a public lookalike cannot replace a private route or inherit its request',
    () async {
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient(
          (_) async => _items([
            {
              'Id': 'movie',
              'Type': 'Movie',
              'ProviderIds': {'Tmdb': '42'},
            },
          ]),
        ),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.emby,
        endpoint: 'https://nas.local/',
      );
      final private = await adapter.lookup(_movie(), _episode()).single;
      var publicProbes = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          publicProbes++;
          return http.Response('', 404);
        }),
      );
      final untouched = await resolver.verifyPlaybackLine(line: private);
      expect(publicProbes, 0);
      expect(untouched, same(private));
      final lookalike = PlaybackLine(
        id: private.id,
        episodeId: private.episodeId,
        providerId: private.providerId,
        providerName: private.providerName,
        title: private.title,
        quality: '720P',
        format: private.format,
        queryLocation: private.queryLocation,
        url: private.url,
        available: true,
        clientVerified: true,
        videoHeight: 720,
      );
      expect(playbackRepeatsMediaRequest(private, lookalike), isFalse);
      expect(mergePlaybackLines([private, lookalike]), [
        same(private),
        same(lookalike),
      ]);
      expect(upsertPlaybackLine([private], lookalike), [
        same(private),
        same(lookalike),
      ]);
      final result = mergePlaybackLineMediaMetadata(
        current: private,
        metadata: lookalike,
      );
      expect(result, same(private));
      expect(
        mergePlaybackLineMediaMetadata(current: lookalike, metadata: private),
        same(lookalike),
      );
      expect(
        adapter.playbackRequestFor(result as MediaLibraryPlaybackLine).headers,
        isNotEmpty,
      );
      expect(result.headers, isEmpty);
    },
  );

  test(
    'Jellyfin checks ProviderIds and plays the exact season and episode, not the global episode number',
    () async {
      final requests = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          requests.add(request.url.path);
          expect(
            request.headers['authorization'],
            contains('Token="fixture-jellyfin"'),
          );
          if (request.url.path.endsWith('/Items')) {
            expect(request.url.queryParameters['IncludeItemTypes'], 'Series');
            expect(request.url.queryParameters['AnyProviderIdEquals'], isNull);
            if (request.url.queryParameters.containsKey('SearchTerm')) {
              return _items([
                {
                  'Id': 'same-title',
                  'Type': 'Series',
                  'Name': 'Sample Series',
                  'ProviderIds': {'Tmdb': '111'},
                },
              ]);
            }
            expect(request.url.queryParameters['HasTmdbId'], 'true');
            return _items([
              {
                'Id': 'real-show',
                'Type': 'Series',
                'Name': 'Localized title',
                'ProviderIds': {'tmdb': '68'},
              },
            ]);
          }
          expect(request.url.path, '/jellyfin/Shows/real-show/Episodes');
          expect(request.url.queryParameters['Season'], '2');
          return _items([
            {
              'Id': 'wrong-season',
              'Type': 'Episode',
              'ParentIndexNumber': 1,
              'IndexNumber': 3,
            },
            {
              'Id': 'wrong-episode',
              'Type': 'Episode',
              'ParentIndexNumber': 2,
              'IndexNumber': 14,
            },
            {
              'Id': 'episode-file',
              'Type': 'Episode',
              'ParentIndexNumber': 2,
              'IndexNumber': 3,
            },
          ]);
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.jellyfin,
        endpoint: 'https://nas.local/jellyfin',
      );
      final line = await adapter
          .lookup(
            _subject('Sample Series', source: 'tmdb:series:68'),
            _episode(number: 14, season: 2, seasonEpisode: 3),
          )
          .single;
      expect(requests, [
        '/jellyfin/Items',
        '/jellyfin/Items',
        '/jellyfin/Shows/real-show/Episodes',
      ]);
      expect(
        line.url,
        'https://nas.local/jellyfin/Videos/episode-file/stream?static=true',
      );
    },
  );

  test(
    'Bangumi can find a server series by its original title without a TMDB ID',
    () async {
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/Items')) {
            return _items([
              {
                'Id': 'misleading',
                'Type': 'Series',
                'Name': 'Sample Anime: The Movie',
              },
              {
                'Id': 'anime',
                'Type': 'Series',
                'Name': '示例番剧',
                'OriginalTitle': 'Sample Anime',
              },
            ]);
          }
          expect(request.url.path, '/Shows/anime/Episodes');
          expect(request.url.queryParameters['Season'], '1');
          return _items([
            {
              'Id': 'bangumi-ep',
              'Type': 'Episode',
              'IndexNumber': 2,
              'ParentIndexNumber': 1,
            },
          ]);
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.jellyfin,
        endpoint: 'https://nas.local/',
      );
      final line = await adapter
          .lookup(
            _subject('Sample Anime', source: 'bangumi'),
            _episode(number: 2),
          )
          .single;
      expect(
        line.url,
        'https://nas.local/Videos/bangumi-ep/stream?static=true',
      );
    },
  );

  test(
    'WebDAV caches its nested listing and matches a Bangumi season and a movie by year',
    () async {
      var now = DateTime(2026);
      final urls = <Uri>[];
      final adapter = MediaLibraryAdapter(
        now: () => now,
        createClient: () => MockClient((request) async {
          urls.add(request.url);
          expect(request.method, 'PROPFIND');
          expect(request.headers['depth'], '1');
          expect(
            request.headers['authorization'],
            'Basic ${base64Encode(utf8.encode('viewer:fixture-webdav'))}',
          );
          expect(request.followRedirects, isFalse);
          return switch (request.url.path) {
            '/dav/Library/' => _dav([
              _davEntry('/dav/Library/', directory: true),
              _davEntry('/dav/Library/Series/', directory: true),
              _davEntry('/dav/Library/Sample.Film.1999.mp4'),
              _davEntry('/dav/Library/Sample.Film.2024.2160p.mp4'),
              _davEntry('/dav/Library/mp4'),
              _davEntry(
                'https://outside.invalid/dav/Library/ToSkip/',
                directory: true,
              ),
              _davEntry('/dav/Other/ToSkip/', directory: true),
            ]),
            '/dav/Library/Series/' => _dav([
              _davEntry('/dav/Library/Series/Example.Anime.S01E03.mkv'),
              _davEntry(
                '/dav/Library/Series/${Uri.encodeComponent('示例动画.S02E03.2160p.mkv')}',
              ),
            ]),
            _ => throw StateError('Unexpected listing'),
          };
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'https://nas.local/dav/Library',
      );
      final subject = _subject(
        '示例动画 第2季',
        source: 'bangumi',
        originalTitle: 'Example Anime Season 2',
      );
      final matches = await Future.wait([
        adapter.lookup(subject, _episode(number: 3)).single,
        adapter.lookup(_movie(), _episode()).single,
      ]);
      expect(
        Uri.parse(matches.first.url!).pathSegments.last,
        '示例动画.S02E03.2160p.mkv',
      );
      expect(matches.first.format, 'MKV');
      expect(
        matches.last.url,
        'https://nas.local/dav/Library/Sample.Film.2024.2160p.mp4',
      );
      expect(matches.last.headers, isEmpty);
      expect(
        adapter.playbackRequestFor(matches.first).headers['Authorization'],
        startsWith('Basic '),
      );
      expect(urls.map((uri) => uri.path), [
        '/dav/Library/',
        '/dav/Library/Series/',
      ]);
      now = now.add(const Duration(minutes: 11));
      expect(await adapter.lookup(_movie(), _episode()).toList(), hasLength(1));
      expect(urls, hasLength(4));
      expect(
        await adapter.lookup(_movie(), _episode(), forceRefresh: true).toList(),
        hasLength(1),
      );
      expect(urls, hasLength(6));
    },
  );

  test(
    'auth failures and off-origin redirects do not block another configured library',
    () async {
      final calls = <String>[];
      final slow = Completer<http.Response>();
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          calls.add(request.url.host);
          expect(request.followRedirects, isFalse);
          return switch (request.url.host) {
            'denied.local' => slow.future,
            'redirect.local' => http.Response(
              '',
              302,
              headers: {'location': 'https://outside.invalid/Items'},
            ),
            'working.local' => _items([
              {
                'Id': 'movie',
                'Type': 'Movie',
                'ProviderIds': {'Tmdb': '42'},
              },
            ]),
            _ => throw StateError('Unexpected host'),
          };
        }),
      );
      for (final host in ['denied.local', 'redirect.local', 'working.local']) {
        await _add(
          adapter,
          kind: MediaLibraryKind.emby,
          endpoint: 'https://$host/',
        );
      }
      final live = StreamIterator(adapter.lookup(_movie(), _episode()));
      try {
        expect(await live.moveNext(), isTrue);
        expect(live.current.url, startsWith('https://working.local/'));
        expect(slow.isCompleted, isFalse);
      } finally {
        slow.complete(http.Response('', 401));
      }
      expect(await live.moveNext(), isFalse);
      await live.cancel();
      expect(
        calls,
        unorderedEquals(['denied.local', 'redirect.local', 'working.local']),
      );
    },
  );

  test('fails closed on bad endpoints or unavailable secure storage', () async {
    final readFailure = MediaLibraryAdapter(
      storage: const _FailingStorage(failReads: true),
      createClient: () => throw StateError('No request without credentials'),
    );
    final writeFailure = MediaLibraryAdapter(storage: const _FailingStorage());
    expect(await readFailure.libraries(), isNull);
    expect(await readFailure.lookup(_movie(), _episode()).toList(), isEmpty);
    expect(await _save(readFailure, endpoint: 'https://nas.local/'), isFalse);
    expect(await _save(writeFailure, endpoint: 'https://nas.local/'), isFalse);
    expect(await writeFailure.libraries(), isEmpty);
    for (final url in [
      'ftp://nas.local/',
      'https://viewer:fixture@nas.local/',
      'https://nas.local/?api_key=fixture',
    ]) {
      expect(() => _save(writeFailure, endpoint: url), throwsFormatException);
    }
  });

  test(
    'supports LAN HTTP Emby username/password auth, anonymous WebDAV, and testConnection',
    () async {
      final seenRequests = <http.Request>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          seenRequests.add(request);
          if (request.url.path == '/Users/AuthenticateByName') {
            expect(request.method, 'POST');
            expect(
              request.headers['x-emby-authorization'],
              contains('Client="Zeluna"'),
            );
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            if (body['Pw'] != 'pass123') return http.Response('', 401);
            return http.Response(
              jsonEncode({
                'AccessToken': 'issued-token-99',
                'User': {'Id': 'u42'},
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (request.url.path == '/Users/u42/Items') {
            expect(request.headers['x-emby-token'], 'issued-token-99');
            return _items([
              {
                'Id': 'lan-movie',
                'Type': 'Movie',
                'ProviderIds': {'Tmdb': '42'},
              },
            ]);
          }
          if (request.method == 'PROPFIND' && request.url.path == '/dav/') {
            expect(request.headers['authorization'], isNull);
            return _dav([
              _davEntry('/dav/', directory: true),
              _davEntry('/dav/Sample.Film.2024.mkv'),
            ]);
          }
          return http.Response('', 404);
        }),
      );

      final auth = await adapter.authenticateApiUser(
        kind: MediaLibraryKind.emby,
        endpoint: 'http://192.168.1.10:8096',
        username: 'alice',
        password: 'pass123',
      );
      expect(auth.token, 'issued-token-99');
      expect(auth.userId, 'u42');

      expect(
        await adapter.saveLibrary(
          name: '家庭 Emby',
          kind: MediaLibraryKind.emby,
          endpoint: 'http://192.168.1.10:8096',
          secret: auth.token,
          userId: auth.userId,
        ),
        isTrue,
      );
      expect(
        await adapter.saveLibrary(
          name: '本地 Alist',
          kind: MediaLibraryKind.webdav,
          endpoint: 'http://127.0.0.1:5244/dav',
          username: '',
          secret: '',
        ),
        isTrue,
      );
      expect(
        await adapter.testConnection(
          kind: MediaLibraryKind.webdav,
          endpoint: 'http://127.0.0.1:5244/dav',
          secret: '',
        ),
        contains('成功'),
      );
      final lines = await adapter.lookup(_movie(), _episode()).toList();
      expect(lines, hasLength(2));
      expect(
        lines.map((l) => l.url),
        unorderedEquals([
          'http://192.168.1.10:8096/Videos/lan-movie/stream?static=true',
          'http://127.0.0.1:5244/dav/Sample.Film.2024.mkv',
        ]),
      );
      final davLine = lines.firstWhere((l) => l.url!.contains('127.0.0.1'));
      expect(adapter.playbackRequestFor(davLine).headers, isEmpty);
    },
  );

  test(
    'WebDAV matches folder-based Chinese/fansub anime, series, and movie layouts',
    () async {
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          final path = Uri.decodeComponent(request.url.path);
          return switch (path) {
            '/dav/' => _dav([
              _davEntry('/dav/', directory: true),
              _davEntry(
                '/dav/${Uri.encodeComponent('葬送的芙莉莲')}/',
                directory: true,
              ),
              _davEntry('/dav/${Uri.encodeComponent('庆余年')}/', directory: true),
              _davEntry(
                '/dav/${Uri.encodeComponent('奥本海默 (2023)')}/',
                directory: true,
              ),
              _davEntry(
                '/dav/${Uri.encodeComponent('[LoliHouse] 葬送的芙莉莲 - 05 [1080p].mkv')}',
              ),
            ]),
            '/dav/葬送的芙莉莲/' => _dav([
              _davEntry(
                '/dav/${Uri.encodeComponent('葬送的芙莉莲')}/Season%201/',
                directory: true,
              ),
            ]),
            '/dav/葬送的芙莉莲/Season 1/' => _dav([
              _davEntry(
                '/dav/${Uri.encodeComponent('葬送的芙莉莲')}/Season%201/03.mkv',
              ),
            ]),
            '/dav/庆余年/' => _dav([
              _davEntry(
                '/dav/${Uri.encodeComponent('庆余年')}/S02/',
                directory: true,
              ),
            ]),
            '/dav/庆余年/S02/' => _dav([
              _davEntry(
                '/dav/${Uri.encodeComponent('庆余年')}/S02/${Uri.encodeComponent('第04集.mp4')}',
              ),
            ]),
            '/dav/奥本海默 (2023)/' => _dav([
              _davEntry(
                '/dav/${Uri.encodeComponent('奥本海默 (2023)')}/Oppenheimer.trailer.mp4',
              ),
              _davEntry(
                '/dav/${Uri.encodeComponent('奥本海默 (2023)')}/Oppenheimer.2160p.mkv',
              ),
            ]),
            _ => http.Response('', 404),
          };
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'http://192.168.1.2:5244/dav',
      );
      final frieren = _subject('葬送的芙莉莲', source: 'bangumi');
      final ep3 = await adapter.lookup(frieren, _episode(number: 3)).single;
      expect(Uri.decodeComponent(ep3.url!), endsWith('/Season 1/03.mkv'));
      final ep5 = await adapter.lookup(frieren, _episode(number: 5)).single;
      expect(
        Uri.decodeComponent(ep5.url!),
        contains('[LoliHouse] 葬送的芙莉莲 - 05'),
      );

      final qyn = _subject('庆余年', source: 'tmdb:tv:99');
      final s2e4 = await adapter
          .lookup(qyn, _episode(number: 50, season: 2, seasonEpisode: 4))
          .single;
      expect(Uri.decodeComponent(s2e4.url!), endsWith('/S02/第04集.mp4'));

      final oppenheimer = AnimeSubject(
        id: 2,
        title: '奥本海默',
        originalTitle: 'Oppenheimer',
        source: 'tmdb:movie:872585',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2023-07-21',
        platform: '',
        language: '',
        region: '',
        status: '',
        categories: const [],
        tags: const [],
        totalEpisodes: 1,
      );
      final film = await adapter.lookup(oppenheimer, _episode()).single;
      expect(Uri.decodeComponent(film.url!), endsWith('Oppenheimer.2160p.mkv'));
    },
  );

  test(
    'discovery surfaces a private line in quick and full playback, but not offline download lookup',
    () async {
      var wires = 0;
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((_) async {
          wires++;
          return _items([
            {
              'Id': 'movie',
              'Type': 'Movie',
              'ProviderIds': {'Tmdb': '42'},
            },
          ]);
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.emby,
        endpoint: 'https://nas.local/',
      );
      final discovery = PlaybackDiscoveryController(
        backendRepository: (_) => null,
        ruleRepository: (_) => const EmptyPlaybackSourceRepository(),
        verifyLine:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) => throw StateError(
              'Private media must not use the public verifier',
            ),
        isContextCurrent: (_) => true,
        clearRuleRuntimeCaches: () {},
        mediaLibrary: adapter,
      );
      addTearDown(discovery.dispose);
      discovery.loadForAccount(
        accountId: null,
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        ruleState: const RulePluginState(),
        history: const [],
      );
      final movie = _movie();
      final episode = _episode();
      final quick = (await discovery.linesForEpisode(movie, episode)).single;
      expect(quick, isA<MediaLibraryPlaybackLine>());
      expect(await discovery.verifyPlaybackLine(quick), same(quick));
      final full = await discovery
          .lineUpdatesForEpisode(movie, episode)
          .toList();
      expect(full.last.lines.single.id, quick.id);
      expect(full.last.lines.single.headers, isEmpty);
      expect(
        rankPlaybackLinesForStartup([
          const PlaybackLine(
            id: 'public',
            episodeId: 1,
            providerId: 'public',
            providerName: 'Public',
            title: 'Film',
            quality: 'HD',
            format: 'MP4',
            url: 'https://public.invalid/file.mp4',
            clientVerified: true,
            available: true,
          ),
          quick,
        ]).first,
        same(quick),
      );
      final before = wires;
      final downloadLines = await discovery.downloadLinesForEpisode(
        movie,
        episode,
      );
      expect(downloadLines.whereType<MediaLibraryPlaybackLine>(), isEmpty);
      expect(wires, before);
    },
  );
  test('OpenList search and get resolve a season episode raw URL', () async {
    final requests = <String>[];
    final adapter = MediaLibraryAdapter(
      createClient: () => MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path.endsWith('/api/auth/login')) {
          expect(jsonDecode(request.body), {
            'username': 'viewer',
            'password': 'fixture-alist',
          });
          return http.Response(
            jsonEncode({
              'data': {'token': 'fixture-token'},
            }),
            200,
          );
        }
        expect(request.headers['authorization'], 'fixture-token');
        if (request.url.path.endsWith('/api/fs/search')) {
          return http.Response(
            jsonEncode({
              'code': 200,
              'data': {
                'content': [
                  {
                    'name': 'Sample Series S01E02 1080p.mkv',
                    'parent': '/anime',
                  },
                  {
                    'name': 'Sample Series S01E03 1080p.mkv',
                    'parent': '/anime',
                  },
                ],
              },
            }),
            200,
          );
        }
        expect(request.url.path, '/alist/api/fs/get');
        expect(jsonDecode(request.body)['path'], contains('S01E02'));
        return http.Response(
          jsonEncode({
            'code': 200,
            'data': {'raw_url': 'https://cdn.example.test/sample-02.mkv'},
          }),
          200,
        );
      }),
    );
    await _add(
      adapter,
      kind: MediaLibraryKind.alist,
      endpoint: 'https://nas.local/alist',
    );
    final line = await adapter
        .lookup(
          _subject('Sample Series', source: 'bangumi'),
          _episode(number: 2, season: 1, seasonEpisode: 2),
        )
        .single;
    expect(line, isA<MediaLibraryPlaybackLine>());
    expect(line.url, 'https://cdn.example.test/sample-02.mkv');
    expect(adapter.playbackRequestFor(line).headers, isEmpty);
    expect(requests, contains('/alist/api/auth/login'));
    expect(requests, contains('/alist/api/fs/search'));
    expect(requests, contains('/alist/api/fs/get'));
  });

  test('OpenList endpoint rejects embedded credentials', () async {
    await expectLater(
      MediaLibraryAdapter().testConnection(
        kind: MediaLibraryKind.alist,
        endpoint: 'https://user:pass@nas.local/alist',
        secret: 'token',
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('OpenList does not accept an HTTP 200 error envelope', () async {
    final adapter = MediaLibraryAdapter(
      createClient: () => MockClient((request) async {
        expect(request.headers['authorization'], 'fixture-token');
        return http.Response(
          jsonEncode({'code': 500, 'message': 'backend unavailable'}),
          200,
        );
      }),
    );
    await expectLater(
      adapter.testConnection(
        kind: MediaLibraryKind.alist,
        endpoint: 'https://nas.local/alist',
        secret: 'fixture-token',
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    'OpenList account JWT is renewed after its short expiry window',
    () async {
      var now = DateTime(2026, 12, 19, 12);
      var loginCalls = 0;
      final adapter = MediaLibraryAdapter(
        now: () => now,
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/api/auth/login')) {
            loginCalls++;
            final expiry = now.add(const Duration(minutes: 1));
            final payload = base64Url.encode(
              utf8.encode(
                jsonEncode({'exp': expiry.millisecondsSinceEpoch ~/ 1000}),
              ),
            );
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {'token': 'e.$payload.s'},
              }),
              200,
            );
          }
          expect(request.headers['authorization'], startsWith('e.'));
          if (request.url.path.endsWith('/api/fs/search')) {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {
                  'content': [
                    {'name': 'Sample Series S01E01.mkv', 'parent': '/anime'},
                  ],
                },
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'code': 200,
              'data': {'raw_url': 'https://cdn.example.test/sample.mkv'},
            }),
            200,
          );
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.alist,
        endpoint: 'https://nas.local/alist',
      );
      await adapter
          .lookup(_subject('Sample Series', source: 'bangumi'), _episode())
          .single;
      expect(loginCalls, 1);
      now = now.add(const Duration(minutes: 2));
      await adapter
          .lookup(_subject('Sample Series', source: 'bangumi'), _episode())
          .single;
      expect(loginCalls, 2);
    },
  );

  test(
    'OpenList / AList skips trailers and matches fansub bracketed episodes',
    () async {
      final fetchedPaths = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/api/fs/search')) {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {
                  'content': [
                    {
                      'name': '[VCB-Studio] Frieren [PV01][1080p].mkv',
                      'parent': '/anime/Frieren',
                    },
                    {
                      'name': '[VCB-Studio] Frieren [01][1080p].mkv',
                      'parent': '/anime/Frieren',
                    },
                    {
                      'name': '[VCB-Studio] Frieren [03][1080p].mkv',
                      'parent': '/anime/Frieren',
                    },
                  ],
                },
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/api/fs/get')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            fetchedPaths.add(body['path'].toString());
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {'raw_url': 'https://cdn.example.test/frieren-03.mkv'},
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      expect(
        await adapter.saveLibrary(
          name: 'Cloud OpenList',
          kind: MediaLibraryKind.alist,
          endpoint: 'https://nas.local/alist',
          secret: 'alist-token',
        ),
        isTrue,
      );
      final line = await adapter
          .lookup(
            _subject('Frieren', source: 'bangumi'),
            _episode(number: 3, season: 1, seasonEpisode: 3),
          )
          .single;
      expect(line.url, 'https://cdn.example.test/frieren-03.mkv');
      expect(fetchedPaths, [
        '/anime/Frieren/[VCB-Studio] Frieren [03][1080p].mkv',
      ]);
    },
  );
  test(
    'OpenList does not use a show file without an episode to fill a gap',
    () async {
      final loaded = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/search')) {
            return http.Response(
              jsonEncode({
                'items': [
                  for (final file in [
                    'Sample Series.mkv',
                    'Sample Series [03].mkv',
                    'Sample Series [04].mkv',
                  ])
                    {'name': file, 'parent': '/anime'},
                ],
              }),
              200,
            );
          }
          loaded.add(jsonDecode(request.body)['path'] as String);
          return http.Response(jsonEncode({'raw_url': '/stream.mkv'}), 200);
        }),
      );
      await adapter.saveLibrary(
        name: 'Fixture',
        kind: MediaLibraryKind.alist,
        endpoint: 'https://example.invalid/',
        secret: '',
      );
      final subject = _subject('Sample Series', source: 'tmdb:series:88');
      expect(
        await adapter.lookup(subject, _episode(number: 3)).toList(),
        hasLength(1),
      );
      expect(
        await adapter.lookup(subject, _episode(number: 1)).toList(),
        isEmpty,
      );
      expect(loaded, ['/anime/Sample Series [03].mkv']);
    },
  );

  test(
    'OpenList chooses the requested bracket episode inside a show folder',
    () async {
      final loaded = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/search')) {
            return http.Response(
              jsonEncode({
                'data': {
                  'items': [
                    for (final file in ['[03][1080p].mkv', '[05][1080p].mkv'])
                      {'name': file, 'parent': '/anime/Frieren/Season 2'},
                    // Bare 04 cannot stand for season 2 episode 4.
                    {'name': '[04][1080p].mkv', 'parent': '/anime/Frieren'},
                  ],
                },
              }),
              200,
            );
          }
          loaded.add(jsonDecode(request.body)['path'] as String);
          return http.Response(jsonEncode({'raw_url': '/episode.mkv'}), 200);
        }),
      );
      await adapter.saveLibrary(
        name: 'Fixture',
        kind: MediaLibraryKind.alist,
        endpoint: 'https://example.invalid/',
        secret: '',
      );
      final subject = _subject('Frieren', source: 'bangumi');
      for (final episode in [5, 4, 3]) {
        final lines = await adapter
            .lookup(
              subject,
              _episode(number: 28 + episode, season: 2, seasonEpisode: episode),
            )
            .toList();
        expect(lines.length, episode == 4 ? 0 : 1);
      }
      expect(loaded, [
        '/anime/Frieren/Season 2/[05][1080p].mkv',
        '/anime/Frieren/Season 2/[03][1080p].mkv',
      ]);
    },
  );

  test(
    'a known film year cannot fall back to a differently dated release',
    () async {
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient(
          (_) async => _dav([
            for (final year in [2014, 2020])
              _davEntry('/${Uri.encodeComponent("Sample Film ($year).mp4")}'),
          ]),
        ),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'https://example.invalid/',
      );
      expect(await adapter.lookup(_movie(), _episode()).toList(), isEmpty);
      final dated = AnimeSubject.fromJson({
        ..._movie().toJson(),
        'date': '2020-05-10',
      });
      final selected = await adapter.lookup(dated, _episode()).single;
      expect(Uri.decodeFull(selected.url!), endsWith('Sample Film (2020).mp4'));
    },
  );

  test(
    'cancellation of an older DAV scan preserves the refreshed scan',
    () async {
      final clients = <_HeldLibraryClient>[];
      final adapter = MediaLibraryAdapter(
        createClient: () {
          final client = _HeldLibraryClient();
          clients.add(client);
          return client;
        },
      );
      addTearDown(() {
        for (final client in clients) {
          client.release();
        }
      });
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'https://example.invalid/',
      );
      StreamSubscription<MediaLibraryPlaybackLine> start({
        bool refresh = false,
      }) => adapter
          .lookup(_movie(), _episode(), forceRefresh: refresh)
          .listen((_) {});
      final old = start();
      await Future<void>.delayed(Duration.zero);
      final refreshed = start(refresh: true);
      await Future<void>.delayed(Duration.zero);
      expect(clients, hasLength(2));
      await old.cancel();
      final shared = start();
      await Future<void>.delayed(Duration.zero);
      expect(clients, hasLength(2));
      await refreshed.cancel();
      expect(clients.map((client) => client.closes), [1, 0]);
      await shared.cancel();
      expect(clients.map((client) => client.closes), [1, 1]);
    },
  );

  test(
    'an unnumbered OpenList entry is allowed for a one-episode title only',
    () async {
      final requests = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          if (request.url.path.endsWith('/search')) {
            return http.Response(
              jsonEncode({
                'data': {
                  'items': [
                    {'name': 'One Shot.mkv', 'parent': '/'},
                  ],
                },
              }),
              200,
            );
          }
          requests.add(jsonDecode(request.body)['path'] as String);
          return http.Response(jsonEncode({'raw_url': '/stream.mkv'}), 200);
        }),
      );
      await adapter.saveLibrary(
        name: 'Fixture',
        kind: MediaLibraryKind.alist,
        endpoint: 'https://example.invalid/',
        secret: '',
      );
      final subject = _subject('One Shot', source: 'bangumi');
      expect(await adapter.lookup(subject, _episode()).toList(), isEmpty);
      final single = subject.copyWith(totalEpisodes: 1);
      expect(await adapter.lookup(single, _episode()).toList(), hasLength(1));
      expect(requests, ['/One Shot.mkv']);
    },
  );

  test(
    'DAV root and child scans share the 400-directory and six-request caps',
    () async {
      var active = 0;
      var peak = 0;
      final visited = <String>[];
      final adapter = MediaLibraryAdapter(
        createClient: () => MockClient((request) async {
          visited.add(request.url.path);
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(Duration.zero);
          active--;
          return _dav([
            if (request.url.path == '/')
              for (var i = 0; i < 405; i++) _davEntry('/d$i/', directory: true),
          ]);
        }),
      );
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'https://example.invalid/',
      );
      expect(await adapter.lookup(_movie(), _episode()).toList(), isEmpty);
      expect(visited.first, '/');
      expect(visited.length, 400);
      expect(visited.toSet(), hasLength(400));
      expect(peak, 6);
    },
  );

  for (final kind in MediaLibraryKind.values) {
    test('cancelled lookup releases only its active $kind request', () async {
      final transport = _HeldLibraryClient();
      addTearDown(transport.release);
      final adapter = MediaLibraryAdapter(createClient: () => transport);
      await _add(adapter, kind: kind, endpoint: 'https://example.invalid/');
      final subscription = adapter
          .lookup(_movie(), _episode())
          .listen((_) => fail('retired result'));
      await transport.started.future;
      await subscription.cancel().timeout(const Duration(seconds: 1));
      expect(transport.closes, 1);
      await Future<void>.delayed(Duration.zero);
      expect(transport.closes, 1, reason: 'a late task must not close twice');
    });
  }

  test(
    'an overlapping DAV scan lives until its last observer cancels',
    () async {
      final clients = <_HeldLibraryClient>[];
      final adapter = MediaLibraryAdapter(
        createClient: () {
          final transport = _HeldLibraryClient();
          clients.add(transport);
          return transport;
        },
      );
      addTearDown(() {
        for (final transport in clients) {
          transport.release();
        }
      });
      await _add(
        adapter,
        kind: MediaLibraryKind.webdav,
        endpoint: 'https://example.invalid/',
      );
      StreamSubscription<MediaLibraryPlaybackLine> start() =>
          adapter.lookup(_movie(), _episode()).listen((_) {});
      final first = start();
      final second = start();
      await Future<void>.delayed(Duration.zero);
      expect(clients, hasLength(1));
      await clients.single.started.future;
      await first.cancel();
      expect(clients.single.closes, 0);
      await second.cancel();
      expect(clients.single.closes, 1);
      final third = start();
      await Future<void>.delayed(Duration.zero);
      expect(clients, hasLength(2));
      await third.cancel();
      expect(clients.last.closes, 1);
    },
  );
}

Future<void> _add(
  MediaLibraryAdapter adapter, {
  required MediaLibraryKind kind,
  required String endpoint,
}) async {
  expect(
    await adapter.saveLibrary(
      name: kind.label,
      kind: kind,
      endpoint: endpoint,
      username: 'viewer',
      secret: 'fixture-${kind.name}',
    ),
    isTrue,
  );
}

Future<bool> _save(MediaLibraryAdapter adapter, {required String endpoint}) =>
    adapter.saveLibrary(
      name: 'Emby fixture',
      kind: MediaLibraryKind.emby,
      endpoint: endpoint,
      secret: 'fixture-emby',
    );

http.Response _items(List<Map<String, Object>> items) => http.Response(
  jsonEncode({'Items': items}),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

String _davEntry(String href, {bool directory = false}) =>
    '<D:response><D:href>$href</D:href><D:propstat><D:prop>'
    '<D:resourcetype>${directory ? '<D:collection/>' : ''}</D:resourcetype>'
    '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>';

http.Response _dav(List<String> responses) => http.Response(
  '<D:multistatus xmlns:D="DAV:">${responses.join()}</D:multistatus>',
  207,
);

AnimeSubject _movie() => _subject('Sample Film', source: 'tmdb:movie:42');

AnimeSubject _subject(
  String title, {
  required String source,
  String? originalTitle,
}) => AnimeSubject(
  id: 1,
  title: title,
  originalTitle: originalTitle ?? title,
  source: source,
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2024-01-01',
  platform: '',
  language: '',
  region: '',
  status: '',
  categories: const [],
  tags: const [],
  totalEpisodes: 30,
);

AnimeEpisode _episode({int number = 1, int? season, int? seasonEpisode}) =>
    AnimeEpisode(
      id: number,
      subjectId: 1,
      number: number,
      title: '',
      airdate: null,
      duration: '',
      description: '',
      seasonNumber: season,
      seasonEpisodeNumber: seasonEpisode,
    );

class _FailingStorage extends FlutterSecureStorage {
  const _FailingStorage({this.failReads = false});

  final bool failReads;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failReads) throw StateError('Fixture secure storage unavailable');
    return super.read(key: key);
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    throw StateError('Fixture secure storage unavailable');
  }
}

final class _HeldLibraryClient extends http.BaseClient {
  final started = Completer<void>();
  final _response = Completer<http.StreamedResponse>();
  var closes = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (!started.isCompleted) started.complete();
    return _response.future;
  }

  void release() {
    if (!_response.isCompleted) {
      _response.complete(http.StreamedResponse(const Stream.empty(), 503));
    }
  }

  @override
  void close() {
    closes++;
    release();
  }
}
