import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/animeko_webview_sniffer.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final rule in [_animekoRule, _kazumiRule, _xbpqRule]) {
    for (final (abs, local, labels, hit) in <(int, int?, List<String>, int?)>[
      (27, null, ['第1集', '第2集'], null),
      (27, 2, ['第2集', '第1集'], 0),
      (27, 2, ['第2集', '第26集'], null),
      (27, 2, ['第2集', '第27集'], 1),
      (27, 2, ['全集'], null),
      (1, null, ['第10集', '第11集'], null),
    ]) {
      test('v303 ${rule.name} $abs/$local $labels', () async {
        final pages = <String>[];
        final client = MockClient((r) async {
          final path = r.url.path;
          if (path.contains('search')) {
            return _html(
              '<div class="item"><strong>测试番剧</strong><a class="detail" href="/detail">详情</a></div><div class="result"><a href="/detail" title="测试番剧">测试番剧</a></div><div class="module-item-pic"><a href="/detail" title="测试番剧">测试番剧</a></div>',
            );
          }
          if (path == '/detail') {
            final links = [
              for (final e in labels.indexed)
                '<li><a href="/watch/${e.$1}"><span>${e.$2}</span></a></li>',
            ].join();
            return _html(
              '<div class="scroll-content"><div class="playlist"><ul class="line">$links</ul></div></div>',
            );
          }
          if (path.startsWith('/watch/')) pages.add(path);
          return http.Response('not found', 404);
        });
        final ep = AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'number': abs,
          'seasonEpisodeNumber': local,
        });
        await RulePlaybackResolver(
          client: client,
        ).resolveRule(rule: rule, subject: _animeSubject, episode: ep);
        expect(pages, hit == null ? isEmpty : ['/watch/$hit']);
      });
    }
  }

  test(
    'an explicit open probe is not queued behind the inventory scan',
    () async {
      final inventoryGate = Completer<void>();
      final inventoryStarted = Completer<void>();
      var active = 0;
      var maxActive = 0;
      var backgroundStarted = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          active++;
          if (active > maxActive) maxActive = active;
          try {
            if (request.url.path != '/selected.mp4') {
              backgroundStarted++;
              if (backgroundStarted == 9) inventoryStarted.complete();
              await inventoryGate.future;
            }
            return http.Response.bytes(
              _mp4ProbeSample(),
              200,
              headers: {'content-type': 'video/mp4'},
            );
          } finally {
            active--;
          }
        }),
      );
      final background = [
        for (var i = 0; i < 12; i++)
          resolver.verifyPlaybackLine(
            line: _networkLine('https://cdn.example.com/scan-$i.mp4'),
            enrichMetadata: false,
          ),
      ];
      Future<PlaybackLine>? selected;
      try {
        await inventoryStarted.future.timeout(const Duration(seconds: 1));
        selected = resolver.verifyPlaybackLine(
          line: _networkLine('https://cdn.example.com/selected.mp4'),
          enrichMetadata: false,
          forceRefresh: true,
        );
        final result = await selected.timeout(const Duration(seconds: 1));
        expect(result.clientVerified, isTrue);
        expect(inventoryGate.isCompleted, isFalse);
        expect(maxActive, lessThanOrEqualTo(10));
      } finally {
        inventoryGate.complete();
        await Future.wait([...background, ?selected]);
      }
    },
  );

  for (final format in ['delimited', 'nested']) {
    test(
      'Kazumi API chapter $format preserves requested episode and probes media',
      () async {
        final config = {
          ..._kazumiRule.kazumi!.toJson(),
          'searchMode': 'api',
          'chapterMode': 'api',
          'searchApiConfig': {
            'request': {'url': 'https://example.com/search'},
            'listPath': r'$.list[*]',
            'namePath': r'$.name',
            'sourcePath': r'$.id',
          },
          'chapterApiConfig': {
            'request': {
              'url': 'https://example.com/detail',
              'query': {'id': '@source'},
            },
            'format': format,
            'roadNamesPath': r'$.names',
            'roadEpisodesPath': r'$.urls',
            'roadSeparator': r'$$$',
            'episodeSeparator': '#',
            'fieldSeparator': r'$',
            'roadsPath': r'$.roads[*]',
            'roadNamePath': r'$.name',
            'episodesPath': r'$.episodes[*]',
            'episodeNamePath': r'$.name',
            'episodeUrlPath': r'$.id',
            'episodePage': {
              'url': 'https://example.com/play/@source/@episodeUrl',
            },
          },
        };
        final rule = _kazumiRule.copyWith(
          kazumi: KazumiParserConfig.fromJson(config),
        );
        expect(rule.canResolveNatively, isTrue);
        final client = MockClient((request) async {
          switch (request.url.path) {
            case '/search':
              return http.Response(
                jsonEncode({
                  'list': [
                    {'name': '测试番剧', 'id': 7},
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            case '/detail':
              expect(request.url.queryParameters['id'], '7');
              return http.Response(
                jsonEncode({
                  'names': 'fixture',
                  'urls': r'第1集$https://cdn.example.com/test/01.m3u8',
                  'roads': [
                    {
                      'name': 'fixture',
                      'episodes': [
                        {'name': '第1集', 'id': 1},
                      ],
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            case '/play/7/1':
              return _html(
                '<video src="https://cdn.example.com/test/01.m3u8"></video>',
              );
            case '/test/01.m3u8':
              return _playableHls();
            case '/test/segment-1.ts':
              return _playableSegment();
            default:
              return http.Response('not found', 404);
          }
        });
        final resolver = RulePlaybackResolver(client: client);
        final lines = await resolver.resolveRule(
          rule: rule,
          subject: _animeSubject,
          episode: _episode,
        );
        expect(lines.any((l) => l.available && l.clientVerified), isTrue);
        final missing = await resolver.resolveRule(
          rule: rule,
          subject: _animeSubject,
          episode: _episode2,
        );
        expect(
          missing.any((l) => l.available),
          isFalse,
          reason: 'Never substitute episode one for a missing episode',
        );
      },
    );
  }
  test(
    'Kazumi API9 public search reaches XPath chapters and real media probe',
    () async {
      final rule = _kazumiRule.copyWith(
        searchUrl: '',
        requestHeaders: const {},
        kazumi: KazumiParserConfig.fromJson({
          ..._kazumiRule.kazumi!.toJson(),
          'searchMode': 'api',
          'searchApiConfig': {
            'request': {
              'method': 'GET',
              'url': 'https://example.com/api/search',
              'query': {'wd': '@keyword'},
            },
            'listPath': r'$.list[*]',
            'namePath': r'$.name',
            'sourcePath': r'$.id',
            'sourceTemplate': 'https://example.com/detail/@source.html',
          },
          'antiCrawlerConfig': {'enabled': false},
        }),
      );
      expect(rule.canResolveNatively, isTrue);
      var apiRequests = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          switch (request.url.path) {
            case '/api/search':
              apiRequests++;
              expect(
                request.url.queryParameters['wd'],
                isNot(contains('@keyword')),
              );
              return http.Response(
                jsonEncode({
                  'list': [
                    {'name': '测试番剧', 'id': 7},
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            case '/detail/7.html':
              return _html(
                '<ul class="line"><li><a href="/play/1.html">第1集</a></li></ul>',
              );
            case '/play/1.html':
              return _html(
                '<video src="https://cdn.example.com/test/01.m3u8"></video>',
              );
            case '/test/01.m3u8':
              return _playableHls();
            case '/test/segment-1.ts':
              return _playableSegment();
            default:
              return http.Response('not found', 404);
          }
        }),
      );
      final lines = await resolver.resolveRule(
        rule: rule,
        subject: _animeSubject,
        episode: _episode,
      );
      expect(apiRequests, greaterThan(0));
      expect(lines.any((l) => l.available && l.clientVerified), isTrue);
    },
  );
  test('a rejected probe preserves a safe HTTP diagnostic category', () async {
    final result =
        await RulePlaybackResolver(
          client: MockClient((_) async => http.Response('denied', 403)),
        ).verifyPlaybackLine(
          line: _networkLine('https://cdn.example.com/ep1.m3u8'),
          enrichMetadata: false,
        );
    expect(result.available, isFalse);
    expect(result.sourceErrorCategory, 'http_403');
    expect(result.sourceErrorCategory, isNot(contains('https')));
  });

  test(
    'a backend VOD clip is rejected independently of the cached media probe',
    () async {
      var rootReads = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((r) async {
          if (r.url.path.endsWith('.m3u8')) {
            rootReads++;
            return http.Response(
              '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
              '${List.generate(15, (i) => "#EXTINF:10,\n$i.ts\n").join()}#EXT-X-ENDLIST\n',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          return http.Response.bytes(
            _mpegTsSample(),
            206,
            headers: {'content-type': 'video/mp2t'},
          );
        }),
      );
      const url = 'https://cdn.example.com/candidate.m3u8';
      final removed = await resolver.verifyPlaybackLine(
        line: _networkLine(url, catalogRuntime: '00:24:00'),
        enrichMetadata: false,
      );
      expect(removed.available, isFalse);
      expect(removed.url, isNull);
      expect(removed.clientVerified, isFalse);
      expect(removed.sourceErrorCategory, 'incomplete_episode');
      final valid = await resolver.verifyPlaybackLine(
        line: _networkLine(url, catalogRuntime: '00:02:30'),
        enrichMetadata: false,
      );
      expect(valid.available, isTrue);
      expect(valid.catalogRuntime, '00:02:30');
      expect(rootReads, 1);
    },
  );

  test(
    'known HLS playlist is fetched once while key and segment are still checked',
    () async {
      final calls = <String>[];
      final manifest =
          '#EXTM3U\n${List.filled(180, '# padding padding').join('\n')}\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXTINF:10,\nsegment.ts\n#EXT-X-ENDLIST\n';
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          calls.add(request.url.path);
          if (request.url.path == '/known.m3u8') {
            final bytes = utf8.encode(manifest);
            final short = request.headers['Range'] == 'bytes=0-2048';
            final end = short ? 2048 : bytes.length - 1;
            return http.Response.bytes(
              bytes.take(end + 1).toList(),
              206,
              headers: {
                'content-type': 'application/vnd.apple.mpegurl',
                'content-range': 'bytes 0-$end/${bytes.length}',
              },
            );
          }
          if (request.url.path == '/key.bin') {
            return http.Response.bytes(List.filled(16, 1), 200);
          }
          return http.Response.bytes(
            List.generate(512, (i) => (i * 73) & 255),
            206,
            headers: {'content-type': 'application/octet-stream'},
          );
        }),
      );
      final checked = await resolver.verifyPlaybackLine(
        line: _networkLine('https://cdn.example.com/known.m3u8'),
        enrichMetadata: false,
      );
      expect(checked.available, isTrue);
      expect(calls, ['/known.m3u8', '/key.bin', '/segment.ts']);
    },
  );

  group('page request contract', () {
    for (final redirect in <int, String>{
      301: 'GET',
      302: 'GET',
      303: 'GET',
      307: 'POST',
      308: 'POST',
    }.entries) {
      test(
        'POST ${redirect.key} follows the expected method and body',
        () async {
          final seen = <http.Request>[];
          final client = MockClient((request) async {
            seen.add(request);
            expect(request.followRedirects, isFalse);
            if (request.url.path == '/search.html') {
              return http.Response(
                '',
                redirect.key,
                headers: {'location': '/after'},
              );
            }
            return _html('');
          });
          final config = _xbpqRule.xbpq!;
          final rule = _xbpqRule.copyWith(
            permissionManifest: _kazumiRule.permissionManifest,
            requestHeaders: const {
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            xbpq: XbpqParserConfig.fromJson({
              ...config.toJson(),
              'searchPostBody': 'wd={wd}',
            }),
          );
          await RulePlaybackResolver(client: client).resolveRule(
            rule: rule,
            subject: _equivalentTitleSubject,
            episode: _episode,
            verifyPlayable: false,
          );
          expect(seen, hasLength(2));
          expect(seen.first.method, 'POST');
          expect(seen.first.body, 'wd=Test+Anime');
          expect(seen.last.url.path, '/after');
          expect(seen.last.method, redirect.value);
          if (redirect.value == 'GET') {
            expect(seen.last.body, isEmpty);
            expect(
              seen.last.headers.keys.map((key) => key.toLowerCase()),
              isNot(contains('content-type')),
            );
          } else {
            expect(seen.last.body, 'wd=Test+Anime');
            expect(
              seen.last.headers['content-type'],
              startsWith('application/x-www-form-urlencoded'),
            );
          }
        },
      );
    }

    test('an allowed redirect to a different origin strips cookies', () async {
      final seen = <http.Request>[];
      final client = MockClient((request) async {
        seen.add(request);
        if (seen.length == 1) {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://example.com:8443/after'},
          );
        }
        return _html('');
      });
      await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _equivalentTitleSubject,
        episode: _episode,
        verifyPlayable: false,
      );
      expect(seen, hasLength(2));
      expect(seen.first.headers['cookie'], 'session=user-value');
      expect(seen.last.url.port, 8443);
      expect(
        seen.last.headers.keys.map((key) => key.toLowerCase()),
        isNot(contains('cookie')),
      );
    });

    test('a failed page response is not cached', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        return http.Response('', 500);
      });
      final resolver = RulePlaybackResolver(client: client);
      for (var attempt = 0; attempt < 2; attempt++) {
        final result = await resolver.resolveRule(
          rule: _kazumiRule,
          subject: _equivalentTitleSubject,
          episode: _episode,
          verifyPlayable: false,
        );
        expect(result.single.available, isFalse);
      }
      expect(requests, 2);
    });

    test('rejected page redirects release their response stream', () async {
      var streamCancelled = false;
      var requests = 0;
      final body = StreamController<List<int>>(
        onCancel: () => streamCancelled = true,
      );
      addTearDown(() async {
        if (!streamCancelled) await body.stream.listen(null).cancel();
        await body.close();
      });
      final client = MockClient.streaming((request, _) async {
        requests++;
        return http.StreamedResponse(
          body.stream,
          302,
          headers: {'location': 'https://attacker.test/blocked'},
        );
      });
      final result = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _equivalentTitleSubject,
        episode: _episode,
        verifyPlayable: false,
      );
      expect(result.single.available, isFalse);
      expect(requests, 1);
      expect(streamCancelled, isTrue);
    });

    test(
      'follows same-brand TLD mirror redirect without leaking cookies and allows its detail links in scope',
      () async {
        final seen = <http.Request>[];
        final didaRule = _kazumiRule.copyWith(
          id: 'kazumi:dida-mirror',
          baseUrl: 'https://www.didahd.pro/',
          searchUrl: 'https://www.didahd.pro/search?wd=@keyword',
          permissionManifest: _kazumiRule.effectiveManifest.copyWith(
            pageDomains: const ['www.didahd.pro'],
          ),
        );
        final client = MockClient((request) async {
          seen.add(request);
          if (request.url.host == 'www.didahd.pro') {
            return http.Response(
              '',
              301,
              headers: {
                'location':
                    'https://www.didahd.xyz${request.url.path}?${request.url.query}',
              },
            );
          }
          if (request.url.path == '/search') {
            return _html(
              '<div class="item"><strong>Test Anime</strong>'
              '<a class="detail" href="https://www.didahd.xyz/detail/1">go</a></div>',
            );
          }
          if (request.url.path == '/detail/1') {
            return _html(
              '<ul class="line"><li><a href="https://www.didahd.xyz/play/1-1">EP1</a></li></ul>',
            );
          }
          if (request.url.path == '/play/1-1') {
            return _html(
              '<script>var u="https://cdn.example.com/ok.m3u8";</script>',
            );
          }
          if (request.url.path == '/seg0.ts') return _playableSegment();
          return http.Response(
            '#EXTM3U\n#EXTINF:6.0,\nseg0.ts\n#EXT-X-ENDLIST\n',
            200,
          );
        });
        final lines = await RulePlaybackResolver(client: client).resolveRule(
          rule: didaRule,
          subject: _equivalentTitleSubject,
          episode: _episode,
          verifyPlayable: false,
        );
        expect(lines.any((l) => l.available), isTrue);
        final redirected = seen.firstWhere(
          (r) => r.url.host == 'www.didahd.xyz',
        );
        expect(
          redirected.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('cookie')),
        );
      },
    );

    test(
      'upgrades same-host http links embedded inside an https search page to https',
      () async {
        final seenUris = <Uri>[];
        final ageRule = _kazumiRule.copyWith(
          id: 'kazumi:age-https-upgrade',
          baseUrl: 'https://www.agedm.io/',
          searchUrl: 'https://www.agedm.io/search?query=@keyword',
          permissionManifest: _kazumiRule.effectiveManifest.copyWith(
            pageDomains: const ['www.agedm.io'],
            cleartextHttp: false,
          ),
        );
        final client = MockClient((request) async {
          seenUris.add(request.url);
          if (request.url.path == '/search') {
            return _html(
              '<div class="item"><strong>Test Anime</strong>'
              '<a class="detail" href="http://www.agedm.io/detail/20230207">go</a></div>',
            );
          }
          if (request.url.path == '/detail/20230207') {
            return _html(
              '<ul class="line"><li><a href="http://www.agedm.io/play/20230207/1/1">EP1</a></li></ul>',
            );
          }
          if (request.url.path == '/play/20230207/1/1') {
            return _html(
              '<script>var u="https://cdn.example.com/ok.m3u8";</script>',
            );
          }
          if (request.url.path == '/seg0.ts') return _playableSegment();
          return http.Response(
            '#EXTM3U\n#EXTINF:6.0,\nseg0.ts\n#EXT-X-ENDLIST\n',
            200,
          );
        });
        final lines = await RulePlaybackResolver(client: client).resolveRule(
          rule: ageRule,
          subject: _equivalentTitleSubject,
          episode: _episode,
          verifyPlayable: false,
        );
        expect(lines.any((l) => l.available), isTrue);
        expect(seenUris.every((u) => u.scheme == 'https'), isTrue);
        expect(seenUris.any((u) => u.path == '/detail/20230207'), isTrue);
      },
    );

    test('reuses cached pages until clearCaches', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        return _html('');
      });
      final resolver = RulePlaybackResolver(client: client);
      Future<List<PlaybackLine>> lookup() => resolver.resolveRule(
        rule: _kazumiRule,
        subject: _equivalentTitleSubject,
        episode: _episode,
        verifyPlayable: false,
      );

      await lookup();
      expect(requests, 1);
      await lookup();
      expect(requests, 1);
      resolver.clearCaches();
      await lookup();
      expect(requests, 2);
    });

    test('late pages cannot repopulate a cleared cache', () async {
      var requests = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final client = MockClient((request) async {
        requests++;
        if (requests == 1) {
          started.complete();
          await release.future;
        }
        return _html('');
      });
      final resolver = RulePlaybackResolver(client: client);
      Future<List<PlaybackLine>> lookup() => resolver.resolveRule(
        rule: _kazumiRule,
        subject: _equivalentTitleSubject,
        episode: _episode,
        verifyPlayable: false,
      );

      final oldLookup = lookup();
      await started.future.timeout(const Duration(seconds: 1));
      resolver.clearCaches();
      release.complete();
      await oldLookup;
      await lookup();
      expect(requests, 2);
      await lookup();
      expect(requests, 2);
    });

    test(
      'cancelling one lookup preserves an identical concurrent lookup',
      () async {
        var requests = 0;
        final started = Completer<void>();
        final cancelled = Completer<void>();
        final token = RulePlaybackCancellationToken();
        addTearDown(token.cancel);
        final client = MockClient.streaming((request, _) async {
          requests++;
          if (requests == 1) {
            expect(request, isA<http.AbortableRequest>());
            started.complete();
            await (request as http.AbortableRequest).abortTrigger;
            cancelled.complete();
            throw http.RequestAbortedException(request.url);
          }
          return http.StreamedResponse(Stream.value(<int>[]), 200);
        });
        final resolver = RulePlaybackResolver(client: client);
        Future<List<PlaybackLine>> lookup([
          RulePlaybackCancellationToken? token,
        ]) => resolver.resolveRule(
          rule: _kazumiRule,
          subject: _equivalentTitleSubject,
          episode: _episode,
          verifyPlayable: false,
          cancellationToken: token,
        );

        final first = lookup(token);
        await started.future.timeout(const Duration(seconds: 1));
        final second = lookup();
        token.cancel();
        expect(await first.timeout(const Duration(seconds: 1)), isEmpty);
        final remaining = await second.timeout(const Duration(seconds: 1));
        expect(remaining, hasLength(1));
        expect(remaining.single.available, isFalse);
        await cancelled.future.timeout(const Duration(seconds: 1));
        expect(requests, 2);
        await lookup();
        expect(requests, 2);
      },
    );

    test(
      'timeout aborts the page request without closing the shared client',
      () async {
        final aborted = Completer<void>();
        final client = _PageContractClient(
          MockClient.streaming((request, _) async {
            expect(request, isA<http.AbortableRequest>());
            await (request as http.AbortableRequest).abortTrigger;
            aborted.complete();
            throw http.RequestAbortedException(request.url);
          }),
        );
        addTearDown(client.close);
        final resolver = RulePlaybackResolver(
          client: client,
          timeout: const Duration(milliseconds: 50),
        );
        final result = await resolver
            .resolveRule(
              rule: _kazumiRule,
              subject: _equivalentTitleSubject,
              episode: _episode,
              verifyPlayable: false,
            )
            .timeout(const Duration(seconds: 2));

        expect(result, hasLength(1));
        expect(result.single.available, isFalse);
        await aborted.future.timeout(const Duration(seconds: 1));
        expect(client.closeCalls, 0);
      },
    );
  });

  test(
    'cancellation aborts requests on a shared client without closing it',
    () async {
      final searchStarted = Completer<void>();
      final releaseSearch = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sharedClient = http.Client();
      addTearDown(() async {
        if (!releaseSearch.isCompleted) releaseSearch.complete();
        sharedClient.close();
        await server.close(force: true);
      });
      server.listen((request) async {
        if (request.uri.path == '/health') {
          request.response
            ..statusCode = 200
            ..write('ok');
          await request.response.close();
          return;
        }
        if (request.uri.path == '/vod/search.html') {
          if (!searchStarted.isCompleted) searchStarted.complete();
          await releaseSearch.future;
          try {
            request.response
              ..statusCode = 200
              ..write('<html></html>');
            await request.response.close();
          } catch (_) {
            // The client is expected to abort this individual request.
          }
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });

      final origin = 'http://${server.address.address}:${server.port}';
      final resolver = RulePlaybackResolver(
        client: sharedClient,
        timeout: const Duration(seconds: 5),
      );
      final cancellationToken = RulePlaybackCancellationToken();
      final resolving = resolver.verifyPlaybackLine(
        line: _networkLine('$origin/vod/search.html'),
        enrichMetadata: false,
        cancellationToken: cancellationToken,
      );

      await searchStarted.future.timeout(const Duration(seconds: 2));
      final stopwatch = Stopwatch()..start();
      cancellationToken.cancel();
      final line = await resolving.timeout(const Duration(seconds: 1));
      stopwatch.stop();

      expect(line.url, '$origin/vod/search.html');
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 800)));
      final health = await sharedClient.get(Uri.parse('$origin/health'));
      expect(health.statusCode, 200);
      expect(health.body, 'ok');
      releaseSearch.complete();
    },
  );

  test(
    'Kazumi resolves an allowed iframe before declaring no playable source',
    () async {
      final client = MockClient((request) async {
        return switch (request.url.path) {
          '/vod/search.html' => _html(
            '<div class="item"><strong>测试番剧</strong><a class="detail" href="/detail/test.html">详情</a></div>',
          ),
          '/detail/test.html' => _html(
            '<ul class="line"><li><a href="/play/1.html">第1集</a></li></ul>',
          ),
          '/play/1.html' => _html('<iframe src="/embed/1.html"></iframe>'),
          '/embed/1.html' => _html(
            '<video src="https://cdn.example.com/test/01.m3u8"></video>',
          ),
          '/test/01.m3u8' => _playableHls(),
          '/test/segment-1.ts' => _playableSegment(),
          _ => http.Response('not found', 404),
        };
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _animeSubject,
        episode: _episode,
      );
      expect(
        lines.any((line) => line.available && line.clientVerified),
        isTrue,
      );
      expect(
        lines.first.headers['Referer'],
        'https://example.com/embed/1.html',
      );
    },
  );

  test('Kazumi uses permitted WebView discovery for script-only media', () async {
    final sniffer = _FakeAnimekoWebViewSniffer(
      observedUrl: 'https://cdn.example.com/test/01.m3u8',
    );
    final client = MockClient(
      (request) async => switch (request.url.path) {
        '/vod/search.html' => _html(
          '<div class="item"><strong>测试番剧</strong><a class="detail" href="/detail/test.html">详情</a></div>',
        ),
        '/detail/test.html' => _html(
          '<ul class="line"><li><a href="/play/1.html">第1集</a></li></ul>',
        ),
        '/play/1.html' => _html('<script src="/player.js"></script>'),
        '/test/01.m3u8' => _playableHls(),
        '/test/segment-1.ts' => _playableSegment(),
        _ => http.Response('not found', 404),
      },
    );
    final rule = _kazumiRule.copyWith(
      permissionManifest: _kazumiRule.effectiveManifest.copyWith(
        javascript: true,
        webViewSniffing: true,
      ),
    );
    final lines = await RulePlaybackResolver(
      client: client,
      animekoWebViewSniffer: sniffer,
    ).resolveRule(rule: rule, subject: _animeSubject, episode: _episode);
    expect(sniffer.calls, 1);
    expect(lines.any((line) => line.available && line.clientVerified), isTrue);
  });

  test('Kazumi resolver extracts current episode playable url', () async {
    var playPageRequests = 0;
    var probeRequests = 0;
    final client = MockClient((request) async {
      expect(request.headers['Cookie'], 'session=user-value');
      expect(request.headers, isNot(contains('Authorization')));
      switch (request.url.path) {
        case '/test/01.m3u8':
          expect(request.headers['Range'], 'bytes=0-524287');
          probeRequests++;
          return _playableHls();
        case '/test/segment-1.ts':
          return _playableSegment();
        case '/vod/search.html':
          return _html('''
            <div class="item">
              <strong>测试番剧</strong>
              <a class="detail" href="/detail/test.html">详情</a>
            </div>
          ''');
        case '/detail/test.html':
          return _html('''
            <ul class="line"><li><a href="/play/1.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/1.html">备用1</a></li></ul>
          ''');
        case '/play/1.html':
          playPageRequests++;
          return _html('''
            <script>
              var player_aaaa={"flag":"play","encrypt":0,"url":"https://cdn.example.com/test/01.m3u8"};
            </script>
          ''');
      }
      return http.Response('not found', 404);
    });

    final resolver = RulePlaybackResolver(client: client);
    final quickLines = await resolver.resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
      verifyPlayable: false,
    );

    expect(quickLines, hasLength(1));
    expect(quickLines.every((line) => line.available), isTrue);
    expect(quickLines.every((line) => line.clientVerified), isTrue);
    expect(playPageRequests, 1);
    expect(probeRequests, 1);

    final lines = await resolver.resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
    );

    expect(lines, hasLength(2));
    expect(lines.first.available, isTrue);
    expect(lines.every((line) => line.clientVerified), isTrue);
    expect(lines.first.url, 'https://cdn.example.com/test/01.m3u8');
    expect(lines.first.format, 'HLS');
    expect(lines.first.sizeLabel, isNull);
    expect(lines.first.isLive, isFalse);
    expect(playPageRequests, 1);
    expect(probeRequests, 1);

    final cachedLines = await resolver.resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
    );

    expect(cachedLines, hasLength(2));
    expect(playPageRequests, 1);
    expect(probeRequests, 1);
  });

  test('page redirect cannot escape approved rule domains', () async {
    var attackerRequests = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'attacker.test') attackerRequests++;
      if (request.url.path == '/vod/search.html') {
        return http.Response(
          '',
          302,
          headers: {'location': 'https://attacker.test/search'},
        );
      }
      return http.Response('not found', 404);
    });

    final lines = await RulePlaybackResolver(client: client).resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
      verifyPlayable: false,
    );

    expect(lines, hasLength(1));
    expect(lines.single.available, isFalse);
    expect(attackerRequests, 0);
  });

  for (final destination in <String, String>{
    'denied': 'https://127.0.0.1/video.m3u8',
    'malformed': 'https://[invalid/video.m3u8',
  }.entries) {
    test('CORE-001 ${destination.key} media redirect releases once', () async {
      var cancellations = 0;
      final seen = <Uri>[];
      final body = StreamController<List<int>>(onCancel: () => cancellations++);
      addTearDown(() async {
        if (cancellations == 0) await body.stream.listen(null).cancel();
        await body.close();
      });
      final client = _PageContractClient(
        MockClient.streaming((request, _) async {
          seen.add(request.url);
          String content;
          switch (request.url.path) {
            case '/vod/search.html':
              content =
                  '<div class="item"><strong>测试番剧</strong>'
                  '<a class="detail" href="/detail/cleanup.html">详情</a></div>';
            case '/detail/cleanup.html':
              content =
                  '<ul class="line"><li>'
                  '<a href="/play/cleanup.html">第1集</a></li></ul>';
            case '/play/cleanup.html':
              content =
                  '<script>var player={"url":'
                  '"https://cdn.example.com/cleanup.m3u8"};</script>';
            case '/cleanup.m3u8':
              return http.StreamedResponse(
                body.stream,
                302,
                headers: {'location': destination.value},
              );
            default:
              content = 'ok';
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(content)),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _animeSubject,
        episode: _episode,
      );
      expect(lines.single.available, isFalse);
      expect(seen.map((uri) => uri.host), isNot(contains('127.0.0.1')));
      expect(seen.where((uri) => uri.path == '/cleanup.m3u8'), hasLength(1));
      expect(cancellations, 1);
      expect(client.closeCalls, 0);
      final health = await client.get(Uri.parse('https://example.com/health'));
      expect(health.body, 'ok');
      expect(cancellations, 1);
    });
  }

  test('media redirect cannot escape into private SSRF hosts', () async {
    var forbiddenRequests = 0;
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/redirect.m3u8',
      probe: (request) {
        if (request.url.host == '169.254.169.254') forbiddenRequests++;
        return http.Response(
          '',
          302,
          headers: {'location': 'https://169.254.169.254/video.m3u8'},
        );
      },
    );

    expect(line.available, isFalse);
    expect(forbiddenRequests, 0);
  });

  test('quick lookup rejects a dead explicit media url', () async {
    var probeRequests = 0;
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/vod/search.html':
          return _html('''
            <div class="item">
              <strong>测试番剧</strong>
              <a class="detail" href="/detail/dead.html">详情</a>
            </div>
          ''');
        case '/detail/dead.html':
          return _html('''
            <ul class="line"><li><a href="/play/dead.html">第1集</a></li></ul>
          ''');
        case '/play/dead.html':
          return _html('''
            <script>var player={"url":"https://cdn.example.com/dead.m3u8"};</script>
          ''');
        case '/dead.m3u8':
          probeRequests++;
          return http.Response('gone', 404);
      }
      return http.Response('not found', 404);
    });
    final resolver = RulePlaybackResolver(client: client);

    final quick = await resolver.resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
      verifyPlayable: false,
    );
    expect(quick.single.available, isFalse);
    expect(quick.single.message, contains('404'));
    expect(probeRequests, 1);

    final verified = await resolver.resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
    );

    expect(verified.single.available, isFalse);
    expect(verified.single.id, quick.single.id);
    expect(probeRequests, 2);
  });

  test('quick lookup rejects a 200 HTML media response', () async {
    final client = _singleLineClient(
      mediaResponse: () => _html('<html><body>Access denied</body></html>'),
      mediaPath: '/blocked.m3u8',
    );

    final lines = await RulePlaybackResolver(client: client).resolveRule(
      rule: _kazumiRule,
      subject: _animeSubject,
      episode: _episode,
      verifyPlayable: false,
    );

    expect(lines, hasLength(1));
    expect(lines.single.available, isFalse);
    expect(lines.single.message, contains('不是媒体内容'));
  });

  test(
    'quick lookup rejects an HLS manifest without media references',
    () async {
      final client = _singleLineClient(
        mediaResponse: () => http.Response(
          '#EXTM3U\n#EXT-X-VERSION:3\n',
          200,
          headers: {'content-type': 'application/vnd.apple.mpegurl'},
        ),
        mediaPath: '/empty.m3u8',
      );

      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _animeSubject,
        episode: _episode,
        verifyPlayable: false,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isFalse);
      expect(lines.single.message, contains('没有媒体分片'));
    },
  );

  for (final mode in ['quick', 'preferred', 'fallback']) {
    test(
      '$mode lookup returns the first playback road without waiting',
      () async {
        final slowProbe = Completer<http.Response>();
        final secondSlowProbe = Completer<http.Response>();
        var fourthRoadRequests = 0;
        final client = MockClient((request) async {
          switch (request.url.path) {
            case '/vod/search.html':
              return _html('''
            <div class="item">
              <strong>测试番剧</strong>
              <a class="detail" href="/detail/race.html">详情</a>
            </div>
          ''');
            case '/detail/race.html':
              return _html('''
            <ul class="line"><li><a href="/play/slow.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/fast.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/slow-two.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/not-started.html">第1集</a></li></ul>
          ''');
            case '/play/slow.html':
              return _html('''
            <script>var player={"url":"https://cdn.example.com/slow-stream?id=1"};</script>
          ''');
            case '/play/fast.html':
              return _html('''
            <script>var player={"url":"https://cdn.example.com/fast.m3u8"};</script>
          ''');
            case '/fast.m3u8':
              return _playableHls();
            case '/segment-1.ts':
              return _playableSegment();
            case '/play/slow-two.html':
              return _html('''
            <script>var player={"url":"https://cdn.example.com/slow-stream-two?id=1"};</script>
          ''');
            case '/play/not-started.html':
              fourthRoadRequests++;
              return _html('''
            <script>var player={"url":"https://cdn.example.com/fourth.m3u8"};</script>
          ''');
            case '/slow-stream':
              return slowProbe.future;
            case '/slow-stream-two':
              return secondSlowProbe.future;
          }
          return http.Response('not found', 404);
        });

        addTearDown(() {
          if (!slowProbe.isCompleted) {
            slowProbe.complete(http.Response('cancelled', 503));
          }
          if (!secondSlowProbe.isCompleted) {
            secondSlowProbe.complete(http.Response('cancelled', 503));
          }
          RulePlaybackSourceRepository.clearRuntimeCaches();
          client.close();
        });
        final resolver = RulePlaybackResolver(client: client);
        final repository = RulePlaybackSourceRepository(
          repository: RulePluginRepository(extraRules: [_kazumiRule]),
          ruleState: RulePluginState(
            installedIds: {_kazumiRule.id},
            enabledIds: {_kazumiRule.id},
            approvedPermissionDigests: {
              _kazumiRule.id: _kazumiRule.effectiveManifest.permissionDigest,
            },
            customRules: [_kazumiRule],
          ),
          resolver: resolver,
          cacheNamespace: 'startup-race-$mode',
        );
        final lookup = switch (mode) {
          'preferred' => repository.verifiedLinesForProvider(
            _animeSubject,
            _episode,
            providerId: _kazumiRule.id,
          ),
          'fallback' => repository.verifiedFallbackLinesExcludingProvider(
            _animeSubject,
            _episode,
            excludedProviderId: 'other',
          ),
          _ => resolver.resolveRule(
            rule: _kazumiRule,
            subject: _animeSubject,
            episode: _episode,
            verifyPlayable: false,
          ),
        };
        final lines = await lookup.timeout(const Duration(milliseconds: 500));

        expect(lines, hasLength(1));
        expect(lines.single.url, 'https://cdn.example.com/fast.m3u8');
        expect(fourthRoadRequests, 0);
        slowProbe.complete(http.Response('cancelled', 503));
        secondSlowProbe.complete(http.Response('cancelled', 503));
      },
    );
  }

  test(
    'quick lookup does not let a dead road beat a playable sibling',
    () async {
      final deadProbed = Completer<void>();
      final fastPlayPage = Completer<http.Response>();
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/vod/search.html':
            return _html('''
            <div class="item">
              <strong>测试番剧</strong>
              <a class="detail" href="/detail/dead-race.html">详情</a>
            </div>
          ''');
          case '/detail/dead-race.html':
            return _html('''
            <ul class="line"><li><a href="/play/dead-first.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/good-later.html">第1集</a></li></ul>
          ''');
          case '/play/dead-first.html':
            return _html('''
            <script>var player={"url":"https://cdn.example.com/dead.mp4"};</script>
          ''');
          case '/play/good-later.html':
            return fastPlayPage.future;
          case '/dead.mp4':
            if (!deadProbed.isCompleted) deadProbed.complete();
            return http.Response('gone', 404);
          case '/good.mp4':
            return http.Response.bytes(
              _mp4ProbeSample(),
              206,
              headers: {
                'content-type': 'video/mp4',
                'content-range': 'bytes 0-1/2',
              },
            );
        }
        return http.Response('not found', 404);
      });

      var completed = false;
      final resolving = RulePlaybackResolver(client: client)
          .resolveRule(
            rule: _kazumiRule,
            subject: _animeSubject,
            episode: _episode,
            verifyPlayable: false,
          )
          .whenComplete(() => completed = true);

      await deadProbed.future.timeout(const Duration(milliseconds: 500));
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);

      fastPlayPage.complete(
        _html('''
        <script>var player={"url":"https://cdn.example.com/good.mp4"};</script>
      '''),
      );
      final lines = await resolving.timeout(const Duration(milliseconds: 500));
      expect(lines.single.url, 'https://cdn.example.com/good.mp4');
      expect(lines.single.available, isTrue);
    },
  );

  test(
    'quick Kazumi lookup prefers HLS that succeeds inside the grace window',
    () async {
      final mp4Probed = Completer<void>();
      final hlsProbe = Completer<http.Response>();
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/vod/search.html':
            return _html('''
              <div class="item">
                <strong>测试番剧</strong>
                <a class="detail" href="/detail/prefer-hls.html">详情</a>
              </div>
            ''');
          case '/detail/prefer-hls.html':
            return _html('''
              <ul class="line"><li><a href="/play/fast-mp4.html">第1集</a></li></ul>
              <ul class="line"><li><a href="/play/preferred-hls.html">第1集</a></li></ul>
            ''');
          case '/play/fast-mp4.html':
            return _html('''
              <script>var player={"url":"https://cdn.example.com/fast.mp4"};</script>
            ''');
          case '/play/preferred-hls.html':
            return _html('''
              <script>var player={"url":"https://cdn.example.com/preferred.m3u8"};</script>
            ''');
          case '/fast.mp4':
            if (!mp4Probed.isCompleted) mp4Probed.complete();
            return http.Response.bytes(
              _mp4ProbeSample(),
              206,
              headers: {'content-type': 'video/mp4'},
            );
          case '/preferred.m3u8':
            return hlsProbe.future;
          case '/segment-1.ts':
            return _playableSegment();
        }
        return http.Response('not found', 404);
      });

      var completed = false;
      final resolving = RulePlaybackResolver(client: client)
          .resolveRule(
            rule: _kazumiRule,
            subject: _animeSubject,
            episode: _episode,
            verifyPlayable: false,
          )
          .whenComplete(() => completed = true);

      await mp4Probed.future.timeout(const Duration(milliseconds: 500));
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      hlsProbe.complete(_playableHls());

      final lines = await resolving.timeout(const Duration(milliseconds: 500));
      expect(lines.single.url, 'https://cdn.example.com/preferred.m3u8');
      expect(lines.single.format, 'HLS');
    },
  );

  test(
    'quick Kazumi lookup returns MP4 when HLS exceeds the grace window',
    () async {
      final hlsProbe = Completer<http.Response>();
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/vod/search.html':
            return _html('''
              <div class="item">
                <strong>测试番剧</strong>
                <a class="detail" href="/detail/hls-timeout.html">详情</a>
              </div>
            ''');
          case '/detail/hls-timeout.html':
            return _html('''
              <ul class="line"><li><a href="/play/fallback-mp4.html">第1集</a></li></ul>
              <ul class="line"><li><a href="/play/slow-hls.html">第1集</a></li></ul>
            ''');
          case '/play/fallback-mp4.html':
            return _html('''
              <script>var player={"url":"https://cdn.example.com/fallback.mp4"};</script>
            ''');
          case '/play/slow-hls.html':
            return _html('''
              <script>var player={"url":"https://cdn.example.com/slow.m3u8"};</script>
            ''');
          case '/fallback.mp4':
            return http.Response.bytes(
              _mp4ProbeSample(),
              206,
              headers: {'content-type': 'video/mp4'},
            );
          case '/slow.m3u8':
            return hlsProbe.future;
        }
        return http.Response('not found', 404);
      });

      final stopwatch = Stopwatch()..start();
      final lines = await RulePlaybackResolver(client: client)
          .resolveRule(
            rule: _kazumiRule,
            subject: _animeSubject,
            episode: _episode,
            verifyPlayable: false,
          )
          .timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(lines.single.url, 'https://cdn.example.com/fallback.mp4');
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 1600)));
      hlsProbe.complete(http.Response('late', 503));
    },
  );

  test('web media proxy keeps child URI and forwards protected headers', () {
    final base = Uri.parse('http://127.0.0.1:5174/');
    final upstream = Uri.parse('https://cdn.example.com/master.m3u8');
    final proxy = ruleRequestUriForWebTest(upstream, base);
    final childProxy = base.resolve(
      '/media-proxy?url=${Uri.encodeQueryComponent('https://cdn.example.com/child.m3u8')}',
    );

    expect(proxy.path, '/media-proxy');
    expect(proxy.queryParameters['url'], upstream.toString());
    expect(ruleRequestUriForWebTest(childProxy, base), childProxy);

    final headers = ruleRequestHeadersForWebTest(childProxy, const {
      'user-agent': 'Fixture Agent',
      'Referer': 'https://source.example/watch',
      'authorization': 'Bearer secret',
      'Cookie': 'sid=secret',
      'X-AppId': 'must-not-leave-client',
      'X-Timestamp': '1700000000',
      'X-Signature': 'must-not-leave-client',
      'X-Upstream-X-AppId': 'must-not-pass-through',
      'X-Upstream-X-Timestamp': 'must-not-pass-through',
      'X-Upstream-X-Signature': 'must-not-pass-through',
      'Range': 'bytes=0-524287',
    }, base);
    expect(headers['X-Upstream-User-Agent'], 'Fixture Agent');
    expect(headers['X-Upstream-Referer'], 'https://source.example/watch');
    expect(headers['X-Upstream-Authorization'], 'Bearer secret');
    expect(headers['X-Upstream-Cookie'], 'sid=secret');
    expect(headers['Range'], 'bytes=0-524287');
    expect(headers, isNot(contains('Cookie')));
    expect(headers, isNot(contains('authorization')));
    expect(headers, isNot(contains('X-AppId')));
    expect(headers, isNot(contains('X-Timestamp')));
    expect(headers, isNot(contains('X-Signature')));
    expect(headers, isNot(contains('X-Upstream-X-AppId')));
    expect(headers, isNot(contains('X-Upstream-X-Timestamp')));
    expect(headers, isNot(contains('X-Upstream-X-Signature')));
  });

  test('Kazumi probes independent playback lines concurrently', () async {
    final bothProbesStarted = Completer<void>();
    var probeRequests = 0;
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/vod/search.html':
          return _html('''
            <div class="item">
              <strong>测试番剧</strong>
              <a class="detail" href="/detail/parallel.html">详情</a>
            </div>
          ''');
        case '/detail/parallel.html':
          return _html('''
            <ul class="line"><li><a href="/play/a.html">第1集</a></li></ul>
            <ul class="line"><li><a href="/play/b.html">第1集</a></li></ul>
          ''');
        case '/play/a.html':
          return _html('''
            <script>var player={"url":"https://cdn.example.com/a.m3u8"};</script>
          ''');
        case '/play/b.html':
          return _html('''
            <script>var player={"url":"https://cdn.example.com/b.m3u8"};</script>
          ''');
        case '/a.m3u8':
        case '/b.m3u8':
          probeRequests++;
          if (probeRequests == 2) bothProbesStarted.complete();
          await bothProbesStarted.future.timeout(const Duration(seconds: 1));
          return _playableHls();
        case '/segment-1.ts':
          return _playableSegment();
      }
      return http.Response('not found', 404);
    });

    final lines = await RulePlaybackResolver(
      client: client,
    ).resolveRule(rule: _kazumiRule, subject: _animeSubject, episode: _episode);

    expect(lines, hasLength(2));
    expect(lines.every((line) => line.available), isTrue);
    expect(probeRequests, 2);
  });

  test('inventory probes leave one of the wire slots for playback', () async {
    final firstWaveStarted = Completer<void>();
    final releaseFirstWave = Completer<void>();
    var started = 0;
    var active = 0;
    var maxActive = 0;
    const expectedBackgroundSlots = 9;
    const totalRoads = 11;
    final client = MockClient((request) async {
      if (request.url.path == '/vod/search.html') {
        return _html('''
          <div class="item">
            <strong>测试番剧</strong>
            <a class="detail" href="/detail/limited.html">详情</a>
          </div>
        ''');
      }
      if (request.url.path == '/detail/limited.html') {
        return _html(
          List.generate(
            totalRoads,
            (index) =>
                '<ul class="line"><li><a href="/play/$index.html">第1集</a></li></ul>',
          ).join(),
        );
      }
      if (request.url.path.startsWith('/play/')) {
        final index = request.url.pathSegments[1].split('.').first;
        return _html('''
          <script>var player={"url":"https://cdn.example.com/probe-$index.mp4"};</script>
        ''');
      }
      if (request.url.path.startsWith('/probe-')) {
        expect(request.headers['Range'], 'bytes=0-2048');
        started++;
        active++;
        if (active > maxActive) maxActive = active;
        if (started == expectedBackgroundSlots) firstWaveStarted.complete();
        await releaseFirstWave.future;
        active--;
        return http.Response.bytes(
          _mp4ProbeSample(),
          200,
          headers: {'content-type': 'video/mp4'},
        );
      }
      return http.Response('not found', 404);
    });

    // Spawn multiple concurrent road resolves on the same resolver so we
    // actually saturate the global background probe limiter (9 slots).
    final resolver = RulePlaybackResolver(client: client);
    final resolving = Future.wait([
      for (var i = 0; i < 3; i++)
        resolver.resolveRule(
          rule: _kazumiRule,
          subject: _animeSubject,
          episode: _episode,
        ),
    ]);
    await firstWaveStarted.future.timeout(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(started, expectedBackgroundSlots);
    releaseFirstWave.complete();

    final allLines = await resolving;
    expect(allLines.first, hasLength(totalRoads));
    expect(allLines.first.every((line) => line.available), isTrue);
    expect(started, greaterThanOrEqualTo(totalRoads));
    expect(maxActive, expectedBackgroundSlots);
  });

  test(
    'playable probe cancels an open stream after a bounded sample',
    () async {
      final client = _StreamingProbeClient();

      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _animeSubject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(client.probeRange, 'bytes=0-524287');
      expect(client.probeStreamCancelled, isTrue);
    },
  );

  test('single-file probe reads real size and MP4 resolution', () async {
    final sample = _mp4TkhdSample(width: 1920, height: 1080);
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/video.mp4',
      probe: (request) {
        expect(request.headers['Range'], 'bytes=0-2048');
        return http.Response.bytes(
          sample,
          206,
          headers: {
            'content-type': 'video/mp4',
            'content-range': 'bytes 0-65535/52428800',
            'content-length': '${sample.length}',
          },
        );
      },
    );

    expect(line.available, isTrue);
    expect(line.latency, isNotNull);
    expect(line.format, 'MP4');
    expect(line.sizeBytes, 50 * 1024 * 1024);
    expect(line.sizeLabel, '50.0 MB');
    expect(line.videoWidth, 1920);
    expect(line.videoHeight, 1080);
    expect(line.quality, '1080P');
  });

  test('single-file probe falls back to 200 Content-Length', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/video.webm',
      probe: (request) => http.Response.bytes(
        const [0x1A, 0x45, 0xDF, 0xA3],
        200,
        headers: {
          'content-type': 'video/webm',
          'content-length': '${10 * 1024 * 1024}',
        },
      ),
    );

    expect(line.available, isTrue);
    expect(line.format, 'WebM');
    expect(line.sizeBytes, 10 * 1024 * 1024);
    expect(line.sizeLabel, '10.0 MB');
  });

  test(
    'HLS master exposes highest resolution and estimated VOD size',
    () async {
      final paths = <String>[];
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/master.m3u8',
        probe: (request) {
          paths.add(request.url.path);
          switch (request.url.path) {
            case '/master.m3u8':
              return http.Response(
                '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480,CODECS="avc1.4d401f,mp4a.40.2"
480/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,AVERAGE-BANDWIDTH=4000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
/media-proxy?url=https%3A%2F%2Fcdn.example.com%2F1080%2Findex.m3u8&referer=https%3A%2F%2Fexample.com%2F
''',
                200,
                headers: {'content-type': 'application/vnd.apple.mpegurl'},
              );
            case '/1080/index.m3u8':
              expect(request.headers['Range'], 'bytes=0-524287');
              return http.Response(
                '''
#EXTM3U
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
segment-1.ts
#EXTINF:10.0,
segment-2.ts
#EXT-X-ENDLIST
''',
                200,
                headers: {'content-type': 'application/vnd.apple.mpegurl'},
              );
            case '/1080/segment-1.ts':
              return http.Response.bytes(
                _mpegTsSample(),
                206,
                headers: {
                  'content-type': 'video/mp2t',
                  'content-range': 'bytes 0-2048/5000000',
                },
              );
          }
          return http.Response('not found', 404);
        },
      );

      expect(line.available, isTrue);
      expect(line.format, 'HLS');
      expect(line.videoWidth, 1920);
      expect(line.videoHeight, 1080);
      expect(line.quality, '1080P');
      expect(line.adaptive, isTrue);
      expect(line.isLive, isFalse);
      expect(line.bitrate, 4000000);
      expect(line.codecs, 'avc1.640028,mp4a.40.2');
      expect(line.sizeEstimated, isTrue);
      expect(line.sizeBytes, 10000000);
      expect(line.sizeLabel, '约 9.5 MB');
      expect(paths, ['/master.m3u8', '/1080/index.m3u8', '/1080/segment-1.ts']);
    },
  );

  test('HLS master with a 404 child playlist is rejected', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/dead-master.m3u8',
      probe: (request) {
        if (request.url.path == '/dead-master.m3u8') {
          return http.Response(
            '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480
dead-child.m3u8
''',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }
        return http.Response('gone', 404);
      },
    );

    expect(line.available, isFalse);
    expect(line.message, contains('子清单'));
  });

  test('HLS media playlist with a 404 first segment is rejected', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/dead-segment.m3u8',
      probe: (request) {
        if (request.url.path == '/dead-segment.m3u8') {
          return _playableHls();
        }
        return http.Response('gone', 404);
      },
    );

    expect(line.available, isFalse);
    expect(line.message, contains('媒体分片'));
  });

  for (final missingKey in [false, true]) {
    test(
      'VOD HLS rejects an unreadable first ${missingKey ? 'key' : 'segment'} even when later segments work',
      () async {
        final requested = <String>[];
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            requested.add(request.url.path);
            if (request.url.path == '/vod.m3u8') {
              return http.Response(
                '#EXTM3U\n'
                '${missingKey ? '#EXT-X-KEY:METHOD=AES-128,URI="missing.key"\n' : ''}'
                '#EXTINF:10,\nfirst.ts\n'
                '#EXT-X-KEY:METHOD=NONE\n'
                '#EXTINF:10,\nlater.ts\n#EXT-X-ENDLIST\n',
                200,
                headers: {'content-type': 'application/vnd.apple.mpegurl'},
              );
            }
            if (request.url.path == '/later.ts') return _playableSegment();
            return http.Response('gone', 404);
          }),
        );
        final verified = await resolver.verifyPlaybackLine(
          line: _networkLine('https://cdn.example.com/vod.m3u8'),
          enrichMetadata: false,
        );
        expect(verified.available, isFalse);
        expect(requested, isNot(contains('/later.ts')));
      },
    );
  }

  test(
    'HLS metadata timeout retries during required reachability check',
    () async {
      final never = Completer<http.Response>();
      var variantRequests = 0;
      addTearDown(() {
        if (!never.isCompleted) never.complete(http.Response('late', 503));
      });
      final stopwatch = Stopwatch()..start();
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/slow-master.m3u8',
        probe: (request) {
          if (request.url.path == '/slow-master.m3u8') {
            return http.Response(
              '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
slow-variant.m3u8
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          if (request.url.path == '/slow-variant.m3u8') {
            variantRequests++;
            return variantRequests == 1 ? never.future : _playableHls();
          }
          if (request.url.path == '/segment-1.ts') {
            return _playableSegment();
          }
          return http.Response('not found', 404);
        },
      );
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 4)));
      expect(line.available, isTrue);
      expect(line.videoWidth, 1920);
      expect(line.videoHeight, 1080);
      expect(line.bitrate, 5000000);
      expect(line.sizeBytes, isNull);
    },
  );

  test(
    'malformed HLS child URI is rejected instead of bypassing reachability',
    () async {
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/malformed-master.m3u8',
        probe: (request) => http.Response(
          '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
http://[
''',
          200,
          headers: {'content-type': 'application/vnd.apple.mpegurl'},
        ),
      );

      expect(line.available, isFalse);
      expect(line.format, 'HLS');
    },
  );

  test('cross-origin HLS children do not inherit source credentials', () async {
    final requestedHosts = <String>[];
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/protected/master.m3u8',
      probe: (request) {
        requestedHosts.add(request.url.host);
        switch (request.url.host) {
          case 'cdn.example.com':
            expect(request.headers['Cookie'], 'session=user-value');
            expect(request.headers, isNot(contains('Authorization')));
            expect(request.headers['Range'], 'bytes=0-524287');
            return http.Response(
              '''
#EXTM3U
#EXT-X-STREAM-INF:RESOLUTION=1920x1080
https://variants.example.net/media.m3u8
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          case 'variants.example.net':
            expect(request.headers, isNot(contains('Cookie')));
            expect(request.headers, isNot(contains('Authorization')));
            expect(request.headers['Range'], 'bytes=0-524287');
            return http.Response(
              '''
#EXTM3U
#EXTINF:10.0,
https://segments.example.org/segment.ts
#EXT-X-ENDLIST
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          case 'segments.example.org':
            expect(request.headers, isNot(contains('Cookie')));
            expect(request.headers, isNot(contains('Authorization')));
            expect(request.headers['Range'], 'bytes=0-2048');
            return http.Response.bytes(
              _mpegTsSample(),
              206,
              headers: {'content-range': 'bytes 0-2048/1048576'},
            );
        }
        return http.Response('not found', 404);
      },
    );

    expect(line.available, isTrue);
    expect(
      requestedHosts,
      containsAll(<String>[
        'cdn.example.com',
        'variants.example.net',
        'segments.example.org',
      ]),
    );
  });

  test('chunked HLS manifests are read through EOF without length', () async {
    final lines = await RulePlaybackResolver(
      client: _ChunkedPlaylistProbeClient(),
    ).resolveRule(rule: _kazumiRule, subject: _animeSubject, episode: _episode);

    expect(lines, hasLength(1));
    final line = lines.single;
    expect(line.available, isTrue);
    expect(line.videoWidth, 1920);
    expect(line.videoHeight, 1080);
    expect(line.isLive, isFalse);
    expect(line.sizeEstimated, isTrue);
    expect(line.sizeBytes, 10000000);
  });

  test('HLS VOD reads an end marker beyond the first 64 KB', () async {
    final padding = List.generate(
      9000,
      (index) => '# manifest padding $index',
    ).join('\n');
    final manifest =
        '''
#EXTM3U
#EXTINF:10.0,
segment-1.ts
$padding
#EXTINF:10.0,
segment-2.ts
#EXT-X-ENDLIST
''';
    final manifestBytes = utf8.encode(manifest);
    var manifestRequests = 0;
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/long-media.m3u8',
      probe: (request) {
        if (request.url.path == '/long-media.m3u8') {
          manifestRequests++;
          if (request.headers['Range'] == 'bytes=0-2048') {
            return http.Response.bytes(
              manifestBytes.take(2049).toList(growable: false),
              206,
              headers: {
                'content-type': 'application/vnd.apple.mpegurl',
                'content-range': 'bytes 0-2048/${manifestBytes.length}',
              },
            );
          }
          expect(request.headers['Range'], 'bytes=0-524287');
          return http.Response.bytes(
            manifestBytes,
            206,
            headers: {
              'content-type': 'application/vnd.apple.mpegurl',
              'content-range':
                  'bytes 0-${manifestBytes.length - 1}/${manifestBytes.length}',
            },
          );
        }
        expect(request.url.path, '/segment-1.ts');
        expect(request.headers['Range'], 'bytes=0-2048');
        return http.Response.bytes(
          _mpegTsSample(),
          206,
          headers: {
            'content-type': 'video/mp2t',
            'content-range': 'bytes 0-524287/5242880',
          },
        );
      },
    );

    expect(line.available, isTrue);
    expect(line.isLive, isFalse);
    expect(line.sizeEstimated, isTrue);
    expect(line.sizeBytes, 10 * 1024 * 1024);
    expect(manifestRequests, 1);
  });

  test('HLS media playlist estimates size from one segment', () async {
    var reads = 0;
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/media.m3u8',
      probe: (request) {
        if (request.url.path == '/media.m3u8') {
          return http.Response(
            '''
#EXTM3U
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
segment-1.ts
#EXTINF:10.0,
segment-2.ts
#EXT-X-ENDLIST
''',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }
        expect(request.url.path, '/segment-1.ts');
        reads++;
        return http.Response.bytes(
          _mpegTsSample(),
          206,
          headers: {
            'content-type': 'video/mp2t',
            'content-range': 'bytes 0-65535/5242880',
          },
        );
      },
    );

    expect(line.available, isTrue);
    expect(line.format, 'HLS');
    expect(line.isLive, isFalse);
    expect(line.sizeEstimated, isTrue);
    expect(line.sizeBytes, 10 * 1024 * 1024);
    expect(line.sizeLabel, '约 10.0 MB');
    expect(reads, 1);
  });

  test(
    'HLS ranges are estimates and URL quality is not measured resolution',
    () async {
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/1080p/ranges.m3u8',
        probe: (request) {
          if (request.url.path.endsWith('ranges.m3u8')) {
            return http.Response(
              '#EXTM3U\n#EXTINF:10,\n#EXT-X-BYTERANGE:1024@0\nshared.ts\n#EXTINF:10,\n#EXT-X-BYTERANGE:1024@1024\nshared.ts\n#EXT-X-ENDLIST\n',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          return _playableSegment();
        },
      );
      expect(line.available, isTrue);
      expect(line.sizeBytes, 2048);
      expect(line.sizeEstimated, isTrue);
      expect(line.videoWidth, isNull);
      expect(line.videoHeight, isNull);
    },
  );

  test(
    'mixed HLS byte ranges are not reported as an exact total size',
    () async {
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/mixed-ranges.m3u8',
        probe: (request) {
          if (request.url.path == '/mixed-ranges.m3u8') {
            return http.Response(
              '''
#EXTM3U
#EXTINF:10.0,
#EXT-X-BYTERANGE:1024@0
shared.ts
#EXTINF:10.0,
standalone.ts
#EXT-X-ENDLIST
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          if (request.url.path == '/shared.ts') {
            return _playableSegment();
          }
          return http.Response('not found', 404);
        },
      );

      expect(line.available, isTrue);
      expect(line.sizeBytes, isNull);
      expect(line.sizeEstimated, isFalse);
      expect(line.sizeLabel, isNull);
    },
  );

  test(
    'live HLS verifies a recent segment instead of requiring ENDLIST',
    () async {
      final requestedSegments = <String>[];
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/live.m3u8',
        probe: (request) {
          if (request.url.path == '/live.m3u8') {
            return http.Response(
              '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:100
#EXTINF:6.0,
old.ts
#EXTINF:6.0,
current.ts
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          requestedSegments.add(request.url.path);
          if (request.url.path == '/current.ts') return _playableSegment();
          return http.Response('expired', 404);
        },
      );

      expect(line.available, isTrue);
      expect(line.isLive, isTrue);
      expect(requestedSegments, contains('/current.ts'));
      expect(requestedSegments, isNot(contains('/old.ts')));
    },
  );

  test('HLS master falls back when its highest variant is dead', () async {
    var lowerVariantRequests = 0;
    var deadRequests = 0;
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/fallback-master.m3u8',
      probe: (request) {
        switch (request.url.path) {
          case '/fallback-master.m3u8':
            return http.Response(
              '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
dead-1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720
working-720.m3u8
''',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          case '/dead-1080.m3u8':
            deadRequests++;
            return http.Response('gone', 404);
          case '/working-720.m3u8':
            lowerVariantRequests++;
            return _playableHls();
          case '/segment-1.ts':
            return _playableSegment();
        }
        return http.Response('not found', 404);
      },
    );

    expect(line.available, isTrue);
    expect(lowerVariantRequests, 1);
    expect(line.videoHeight, 720);
    expect(line.videoWidth, 1280);
    expect(line.quality, '720P');
    expect(line.bitrate, 2000000);
    expect(line.sizeBytes, 2500000);
    expect(line.vodSeconds, 10);
    expect(deadRequests, 1);
  });

  test('media MIME and octet-stream do not make text playable', () async {
    for (final entry in <(String, String, String)>[
      (
        'https://cdn.example.com/fake.mp4',
        'video/mp4',
        '{"error":"access denied"}',
      ),
      (
        'https://cdn.example.com/blob',
        'application/octet-stream',
        'not a media file',
      ),
    ]) {
      final resolver = RulePlaybackResolver(
        client: MockClient(
          (_) async =>
              http.Response(entry.$3, 200, headers: {'content-type': entry.$2}),
        ),
      );
      final verified = await resolver.verifyPlaybackLine(
        line: _networkLine(entry.$1),
      );
      expect(verified.available, isFalse, reason: entry.$1);
    }
  });

  test('a short fake MPEG-TS response is rejected', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/short-ts.m3u8',
      probe: (request) {
        if (request.url.path == '/short-ts.m3u8') return _playableHls();
        return http.Response.bytes(
          const <int>[0x47, 0x40, 0x00, 0x10],
          206,
          headers: {'content-type': 'video/mp2t'},
        );
      },
    );

    expect(line.available, isFalse);
    expect(line.message, contains('媒体分片'));
  });

  test(
    'AES-128 HLS accepts an opaque segment only after key verification',
    () async {
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/encrypted.m3u8',
        probe: (request) {
          switch (request.url.path) {
            case '/encrypted.m3u8':
              return http.Response(
                '''
#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="key.bin"
#EXTINF:10.0,
encrypted-segment.ts
#EXT-X-ENDLIST
''',
                200,
                headers: {'content-type': 'application/vnd.apple.mpegurl'},
              );
            case '/key.bin':
              return http.Response.bytes(
                List<int>.generate(16, (index) => index),
                206,
                headers: {'content-type': 'application/octet-stream'},
              );
            case '/encrypted-segment.ts':
              return http.Response.bytes(
                List<int>.generate(512, (index) => (index * 73) & 0xff),
                206,
                headers: {'content-type': 'application/octet-stream'},
              );
          }
          return http.Response('not found', 404);
        },
      );

      expect(line.available, isTrue);
    },
  );

  test('AES-128 HLS is rejected when its key cannot be fetched', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/missing-key.m3u8',
      probe: (request) {
        if (request.url.path == '/missing-key.m3u8') {
          return http.Response(
            '''
#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="missing.bin"
#EXTINF:10.0,
encrypted-segment.ts
#EXT-X-ENDLIST
''',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }
        if (request.url.path == '/encrypted-segment.ts') {
          fail('Encrypted segment must not be trusted before its key');
        }
        return http.Response('gone', 404);
      },
    );

    expect(line.available, isFalse);
  });

  test(
    'binary signature split across response chunks is still detected',
    () async {
      final verified =
          await RulePlaybackResolver(
            client: _SplitSignatureProbeClient(),
          ).verifyPlaybackLine(
            line: _networkLine('https://cdn.example.com/video.mp4'),
          );

      expect(verified.available, isTrue);
      expect(verified.format, 'MP4');
    },
  );

  test('MP4 probe distinguishes fast-start and tail-moov containers', () async {
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        return http.Response.bytes(
          _mp4StartupSample(
            moovBeforeMdat: request.url.path.contains('fast-start'),
          ),
          206,
          headers: {'content-type': 'video/mp4'},
        );
      }),
    );

    final fastStart = await resolver.verifyPlaybackLine(
      line: _networkLine('https://cdn.example.com/fast-start.mp4'),
      enrichMetadata: false,
    );
    final tailMoov = await resolver.verifyPlaybackLine(
      line: _networkLine('https://cdn.example.com/tail-moov.mp4'),
      enrichMetadata: false,
    );

    expect(fastStart.startupProfile, PlaybackStartupProfile.mp4FastStart);
    expect(tailMoov.startupProfile, PlaybackStartupProfile.mp4TailMoov);
  });

  test('fragmented and incomplete MP4 samples keep startup unknown', () async {
    final samples = <String, List<int>>{
      '/moof-only.mp4': <int>[..._isoBox('moof'), ..._isoBox('mdat')],
      '/media-segment.m4s': <int>[
        ..._isoBox('styp', size: 24),
        ..._isoBox('moof'),
        ..._isoBox('mdat'),
      ],
      '/fragmented.mp4': <int>[
        ..._isoBox('ftyp', size: 24),
        ..._isoBox('moov'),
        ..._isoBox('moof'),
        ..._isoBox('mdat'),
      ],
      '/incomplete.mp4': <int>[
        ..._isoBox('ftyp', size: 24),
        0,
        0,
        4,
        0,
        ...ascii.encode('mdat'),
        ...List<int>.filled(16, 0),
      ],
    };
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        return http.Response.bytes(
          samples[request.url.path]!,
          206,
          headers: {'content-type': 'video/mp4'},
        );
      }),
    );

    for (final entry in samples.entries) {
      final verified = await resolver.verifyPlaybackLine(
        line: _networkLine('https://cdn.example.com${entry.key}'),
        enrichMetadata: false,
      );
      expect(verified.available, isTrue, reason: entry.key);
      expect(
        verified.startupProfile,
        PlaybackStartupProfile.unknown,
        reason: entry.key,
      );
    }
  });

  test('unknown client startup probe preserves a known profile', () async {
    final resolver = RulePlaybackResolver(
      client: MockClient((_) async {
        return http.Response.bytes(
          <int>[..._isoBox('moof'), ..._isoBox('mdat')],
          206,
          headers: {'content-type': 'video/mp4'},
        );
      }),
    );

    final verified = await resolver.verifyPlaybackLine(
      line: _networkLine(
        'https://cdn.example.com/known.mp4',
        startupProfile: PlaybackStartupProfile.mp4FastStart,
      ),
      enrichMetadata: false,
    );

    expect(verified.startupProfile, PlaybackStartupProfile.mp4FastStart);
  });

  test('HLS latency includes the first media segment verification', () async {
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.path == '/latency.m3u8') return _playableHls();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return _playableSegment();
      }),
    );

    final verified = await resolver.verifyPlaybackLine(
      line: _networkLine('https://cdn.example.com/latency.m3u8'),
      enrichMetadata: false,
    );

    expect(verified.available, isTrue);
    expect(verified.startupProfile, PlaybackStartupProfile.hls);
    expect(
      verified.latency,
      greaterThanOrEqualTo(const Duration(milliseconds: 70)),
    );
  });

  test('Range rejection retries one bounded GET without Range', () async {
    var requests = 0;
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        requests++;
        if (requests == 1) {
          expect(request.headers['Range'], 'bytes=0-2048');
          return http.Response('range unsupported', 416);
        }
        expect(request.headers, isNot(contains('Range')));
        return http.Response.bytes(
          _mp4ProbeSample(),
          200,
          headers: {'content-type': 'video/mp4'},
        );
      }),
    );

    final verified = await resolver.verifyPlaybackLine(
      line: _networkLine('https://cdn.example.com/no-range.mp4'),
    );
    expect(verified.available, isTrue);
    expect(requests, 2);
  });

  test(
    'truncated HLS sample expands before checking media references',
    () async {
      final padding = List<String>.generate(
        180,
        (index) => '# padding $index',
      ).join('\n');
      final manifest =
          '''
#EXTM3U
$padding
#EXTINF:10.0,
segment-1.ts
#EXT-X-ENDLIST
''';
      final bytes = utf8.encode(manifest);
      var manifestRequests = 0;
      final line = await _resolveSinglePlayableLine(
        'https://cdn.example.com/padded-before-segment',
        probe: (request) {
          if (request.url.path == '/padded-before-segment') {
            manifestRequests++;
            if (request.headers['Range'] == 'bytes=0-2048') {
              return http.Response.bytes(
                bytes.take(2049).toList(growable: false),
                206,
                headers: {
                  'content-type': 'application/vnd.apple.mpegurl',
                  'content-range': 'bytes 0-2048/${bytes.length}',
                },
              );
            }
            return http.Response.bytes(
              bytes,
              206,
              headers: {
                'content-type': 'application/vnd.apple.mpegurl',
                'content-range': 'bytes 0-${bytes.length - 1}/${bytes.length}',
              },
            );
          }
          return _playableSegment();
        },
      );

      expect(line.available, isTrue);
      expect(manifestRequests, 2);
    },
  );

  test(
    'forceRefresh bypasses a cached successful probe before playback',
    () async {
      var requests = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((_) async {
          requests++;
          if (requests == 1) {
            return http.Response.bytes(
              _mp4ProbeSample(),
              206,
              headers: {'content-type': 'video/mp4'},
            );
          }
          return http.Response('expired', 404);
        }),
      );
      final candidate = _networkLine('https://cdn.example.com/expiring.mp4');

      expect(
        (await resolver.verifyPlaybackLine(line: candidate)).available,
        isTrue,
      );
      expect(
        (await resolver.verifyPlaybackLine(line: candidate)).available,
        isTrue,
      );
      expect(requests, 1);
      final refreshed = await resolver.verifyPlaybackLine(
        line: candidate,
        forceRefresh: true,
      );
      expect(refreshed.available, isFalse);
      expect(requests, 2);
    },
  );

  test('static DASH manifest exposes resolution and estimated size', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/video.mpd',
      probe: (request) {
        if (request.url.path != '/video.mpd') {
          expect(
            request.url.path,
            anyOf('/init-v1080.m4s', '/chunk-v1080-1.m4s'),
          );
          return http.Response.bytes(
            _mp4ProbeSample(),
            206,
            headers: {'content-type': 'video/mp4'},
          );
        }
        return http.Response(
          '''
<MPD type="static" mediaPresentationDuration="PT60S">
  <Period>
    <AdaptationSet contentType="video" mimeType="video/mp4">
      <SegmentTemplate initialization="init-\$RepresentationID\$.m4s" media="chunk-\$RepresentationID\$-\$Number\$.m4s" startNumber="1" />
      <Representation id="v720" width="1280" height="720" bandwidth="3000000" codecs="avc1.4d401f" />
      <Representation id="v1080" width="1920" height="1080" bandwidth="8000000" codecs="hev1.1.6.L120" />
    </AdaptationSet>
    <AdaptationSet contentType="audio" mimeType="audio/mp4">
      <Representation bandwidth="128000" codecs="mp4a.40.2" />
    </AdaptationSet>
  </Period>
</MPD>
''',
          200,
          headers: {'content-type': 'application/dash+xml'},
        );
      },
    );

    expect(line.available, isTrue);
    expect(line.format, 'DASH');
    expect(line.videoWidth, 1920);
    expect(line.videoHeight, 1080);
    expect(line.quality, '1080P');
    expect(line.adaptive, isTrue);
    expect(line.bitrate, 8128000);
    expect(line.codecs, 'hev1.1.6.L120,mp4a.40.2');
    expect(line.sizeEstimated, isTrue);
    expect(line.sizeBytes, 60960000);
    expect(line.startupProfile, PlaybackStartupProfile.unknown);
    expect(line.sizeLabel, '约 58.1 MB');
  });

  test('DASH manifest is rejected when its media segment is dead', () async {
    final line = await _resolveSinglePlayableLine(
      'https://cdn.example.com/dead-video.mpd',
      probe: (request) {
        if (request.url.path == '/dead-video.mpd') {
          return http.Response(
            '''
<MPD type="static">
  <Period>
    <AdaptationSet contentType="video" mimeType="video/mp4">
      <SegmentTemplate initialization="init.m4s" media="chunk-\$Number\$.m4s" />
      <Representation id="video" bandwidth="1000000" />
    </AdaptationSet>
  </Period>
</MPD>
''',
            200,
            headers: {'content-type': 'application/dash+xml'},
          );
        }
        if (request.url.path == '/init.m4s') {
          return http.Response.bytes(
            _mp4ProbeSample(),
            206,
            headers: {'content-type': 'video/mp4'},
          );
        }
        return http.Response('gone', 404);
      },
    );

    expect(line.available, isFalse);
    expect(line.message, contains('媒体分片'));
  });

  test(
    'equivalent keywords are de-duplicated and unrelated hits exit early',
    () async {
      var searchRequests = 0;
      final client = MockClient((request) async {
        if (request.url.path == '/vod/search.html') {
          searchRequests++;
          return _html('''
            <div class="item">
              <strong>ZZZZ</strong>
              <a class="detail" href="/detail/unrelated.html">详情</a>
            </div>
          ''');
        }
        fail('Unrelated search result should not request ${request.url.path}');
      });

      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _kazumiRule,
        subject: _equivalentTitleSubject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isFalse);
      expect(searchRequests, 1);
    },
  );

  test('distinct fallback keywords search concurrently on failure', () async {
    final bothSearchesStarted = Completer<void>();
    var searchRequests = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/vod/search.html') {
        searchRequests++;
        if (searchRequests == 2) bothSearchesStarted.complete();
        await bothSearchesStarted.future.timeout(const Duration(seconds: 1));
        return _html('<div class="empty"></div>');
      }
      return http.Response('not found', 404);
    });

    final lines = await RulePlaybackResolver(
      client: client,
    ).resolveRule(rule: _kazumiRule, subject: _animeSubject, episode: _episode);

    expect(lines, hasLength(1));
    expect(lines.single.available, isFalse);
    expect(searchRequests, 2);
  });

  test('XBPQ resolver extracts current episode playable url', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/movie.mp4':
          return http.Response.bytes(
            const [0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70],
            206,
            headers: {
              'content-type': 'video/mp4',
              'content-range': 'bytes 0-7/1024',
            },
          );
        case '/search.html':
          return _html('''
            <div class="module-item-pic">
              <a href="/movie/test.html" title="测试电影">测试电影</a>
            </div>
          ''');
        case '/movie/test.html':
          return _html('''
            <div class="scroll-content">
              <a href="/play/movie-1.html"><span>正片</span></a>
            </div>
          ''');
        case '/play/movie-1.html':
          return _html('''
            <script>
              var player_aaaa={"flag":"play","encrypt":0,"url":"https://cdn.example.com/movie.mp4"};
            </script>
          ''');
      }
      return http.Response('not found', 404);
    });

    final resolver = RulePlaybackResolver(client: client);
    final lines = await resolver.resolveRule(
      rule: _xbpqRule,
      subject: _movieSubject,
      episode: _movieEpisode,
    );

    expect(lines, hasLength(1));
    expect(lines.single.available, isTrue);
    expect(lines.single.clientVerified, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/movie.mp4');
    expect(lines.single.providerId, _xbpqRule.id);
  });

  test('captcha and js rules return explicit unsupported line', () async {
    final resolver = RulePlaybackResolver(
      client: MockClient((_) async => http.Response('', 200)),
    );
    final lines = await resolver.resolveRule(
      rule: _captchaRule,
      subject: _animeSubject,
      episode: _episode,
    );

    expect(lines, hasLength(1));
    expect(lines.single.available, isFalse);
    expect(lines.single.message, contains('验证码'));
  });

  test(
    'Animeko importer marks rss as unsupported and web selector playable',
    () {
      const animekoExport = '''
      {
        "exportedMediaSourceDataList": {
          "mediaSources": [
            {
              "factoryId": "rss",
              "version": 2,
              "arguments": {
                "name": "AnimeGarden",
                "tier": 9,
                "description": "BT 资源聚合站",
                "searchConfig": {
                  "searchUrl": "https://garden.example/feed.xml?q={keyword}"
                }
              }
            },
            {
              "factoryId": "web-selector",
              "version": 2,
              "arguments": {
                "name": "在线源",
                "tier": 2,
                "searchConfig": {
                  "searchUrl": "https://example.com/search?wd={keyword}",
                  "subjectFormatId": "a",
                  "selectorSubjectFormatA": {"selectLists": ".result a"},
                  "channelFormatId": "index-grouped",
                  "selectorChannelFormatFlattened": {
                    "selectEpisodeLists": ".playlist",
                    "selectEpisodesFromList": "a",
                    "matchEpisodeSortFromName": "(?<ep>\\\\d+)"
                  },
                  "defaultResolution": "1080P",
                  "matchVideo": {
                    "enableNestedUrl": false,
                    "matchNestedUrl": "never-match",
                    "matchVideoUrl": "url=(?<v>https?:\\\\/\\\\/.+\\\\.(m3u8|mp4))",
                    "cookies": "quality=1080",
                    "addHeadersToVideo": {"referer": ""}
                  }
                }
              }
            }
          ]
        }
      }
    ''';
      const importer = RuleImporter();
      final bundle = importer.importFromText(animekoExport);

      expect(bundle.rules, hasLength(2));
      final rss = bundle.rules.firstWhere(
        (rule) => rule.engine == 'animeko-rss',
      );
      final web = bundle.rules.firstWhere(
        (rule) => rule.engine == 'animeko-web-selector',
      );
      expect(rss.canResolveNatively, isFalse);
      expect(rss.unsupportedReason, contains('BT/RSS'));
      expect(rss.priority, 9);
      expect(rss.groupId, isNotEmpty);
      expect(web.canResolveNatively, isTrue);
      expect(web.animeko?.matchVideoUrl, contains('url='));
      expect(web.animeko?.cookies, 'quality=1080');
      expect(web.priority, 2);
      expect(web.groupId, isNotEmpty);
      expect(rss.id, startsWith('rule:v1:'));
      expect(web.id, startsWith('rule:v1:'));

      final reversedExport = jsonDecode(animekoExport) as Map<String, dynamic>;
      final exported =
          reversedExport['exportedMediaSourceDataList'] as Map<String, dynamic>;
      final sources = exported['mediaSources'] as List<dynamic>;
      exported['mediaSources'] = sources.reversed.toList(growable: false);
      final reversed = importer.importFromText(jsonEncode(reversedExport));
      expect(
        {for (final rule in reversed.rules) rule.name: rule.id},
        {for (final rule in bundle.rules) rule.name: rule.id},
      );
    },
  );

  test(
    'rule importer keeps runtime credentials but scrubs persisted state',
    () {
      const importer = RuleImporter();

      final credentialBundle = importer.importFromText('''
        {
          "name": "credential-rule",
          "baseUrl": "https://example.com",
          "searchUrl": "https://example.com/search?q=@keyword",
          "chapterRoads": "//ul",
          "chapterResult": "//a",
          "cookies": "session=user-value",
          "token": "user-token",
          "headers": {
            "Authorization": "Bearer user-value"
          }
        }
      ''');
      final credentialRule = credentialBundle.rules.single;
      expect(credentialRule.requestHeaders['Cookie'], 'session=user-value');
      expect(
        credentialRule.requestHeaders['Authorization'],
        'Bearer user-value',
      );
      expect(credentialRule.rawConfig['token'], 'user-token');
      final restoredCredential = RulePlugin.fromJson(credentialRule.toJson());
      expect(restoredCredential.rawConfig, isNot(contains('token')));
      expect(
        restoredCredential.requestHeaders,
        isNot(contains('Authorization')),
      );
      expect(restoredCredential.requestHeaders, isNot(contains('Cookie')));

      final tvBoxBundle = importer.importFromText('''
        {
          "sites": [
            {
              "key": "drpy-test",
              "name": "DRPY Test",
              "type": 3,
              "api": "csp_DRPY",
              "ext": "https://example.com/rule.js"
            }
          ],
          "spider": "https://example.com/remote.jar",
          "parses": [{"url": "https://parser.example/?url="}]
        }
      ''');
      expect(tvBoxBundle.rules, hasLength(1));
      expect(tvBoxBundle.rules.single.engine, 'csp_DRPY');
      expect(
        (tvBoxBundle.rules.single.rawConfig['site'] as Map)['ext'],
        'https://example.com/rule.js',
      );
      expect(
        tvBoxBundle.rules.single.rawConfig['spider'],
        'https://example.com/remote.jar',
      );

      final xbpqBundle = importer.importFromText('''
        {
          "sites": [
            {"type": 3, "api": "csp_XBPQ", "ext": {}}
          ],
          "parses": [{"url": "https://parser.example/?url="}]
        }
      ''');
      expect(xbpqBundle.rules.single.engine, 'XBPQ');

      final repositoryBundle = importer.importFromText('''
        {
          "urls": [
            {"name": "多仓", "url": "https://example.com/store.json"}
          ]
        }
      ''');
      expect(repositoryBundle.rules.single.engine, 'repository-link');
      expect(
        repositoryBundle.rules.single.rawConfig['url'],
        'https://example.com/store.json',
      );
    },
  );

  test('safe inline XBPQ data remains importable', () {
    final bundle = const RuleImporter().importFromText('''
      {
        "name": "安全规则",
        "sites": [
          {
            "key": "safe-xbpq",
            "name": "安全 XBPQ",
            "type": 1,
            "api": "XBPQ",
            "searchable": 1,
            "ext": {
              "主页url": "https://example.com/",
              "搜索url": "https://example.com/search?wd={wd}",
              "搜索数组": "<div&&</div>",
              "搜索标题": "title=&&",
              "搜索链接": "href=&&",
              "播放数组": "<section&&</section>",
              "播放列表": "<a&&/a>",
              "播放标题": ">&&<",
              "播放链接": "href=&&"
            }
          }
        ]
      }
    ''');

    expect(bundle.rules, hasLength(1));
    expect(bundle.rules.single.engine, 'XBPQ');
    expect(bundle.rules.single.canResolveNatively, isTrue);
  });

  test(
    'rule importer requires raw JSON instead of a GitHub repository page',
    () async {
      await expectLater(
        const RuleImporter().importFromUrl('https://github.com/example/rules'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('raw JSON'),
          ),
        ),
      );
    },
  );

  test('Animeko web selector resolver extracts current episode url', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/anime/02.m3u8':
          return _playableHls();
        case '/anime/segment-1.ts':
          return _playableSegment();
        case '/search':
          expect(request.url.query, contains('wd='));
          return _html('''
            <div class="result">
              <a title="测试番剧" href="/detail/anime.html">测试番剧</a>
            </div>
          ''');
        case '/detail/anime.html':
          return _html('''
            <div class="playlist">
              <a href="/play/1.html">第1集</a>
              <a href="/play/2.html">第2集</a>
            </div>
          ''');
        case '/play/2.html':
          return _html('''
            <script>
              window.player = {url: "https://cdn.example.com/anime/02.m3u8"};
            </script>
          ''');
      }
      return http.Response('not found', 404);
    });

    final resolver = RulePlaybackResolver(client: client);
    final lines = await resolver.resolveRule(
      rule: _animekoRule,
      subject: _animeSubject,
      episode: _episode2,
    );

    expect(lines, hasLength(1));
    expect(lines.single.available, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/anime/02.m3u8');
    expect(lines.single.clientVerified, isTrue);
    expect(lines.single.quality, '1080P');
    expect(lines.single.headers['Cookie'], 'quality=1080');
  });

  test('Animeko web selector falls back to WebView network sniffing', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/anime/02.m3u8':
          return _playableHls();
        case '/anime/segment-1.ts':
          return _playableSegment();
        case '/search':
          return _html('''
            <div class="result">
              <a title="测试番剧" href="/detail/anime.html">测试番剧</a>
            </div>
          ''');
        case '/detail/anime.html':
          return _html('''
            <div class="playlist"><a href="/play/2.html">第2集</a></div>
          ''');
        case '/play/2.html':
          return _html('<div id="player">JavaScript player</div>');
      }
      return http.Response('not found', 404);
    });
    final sniffer = _FakeAnimekoWebViewSniffer(
      observedUrl: 'https://cdn.example.com/anime/02.m3u8',
      cookieHeader: 'session=active',
    );
    final resolver = RulePlaybackResolver(
      client: client,
      animekoWebViewSniffer: sniffer,
    );

    final lines = await resolver.resolveRule(
      rule: _animekoRule,
      subject: _animeSubject,
      episode: _episode2,
    );

    expect(sniffer.calls, 1);
    expect(lines.single.available, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/anime/02.m3u8');
    expect(lines.single.headers['Cookie'], 'quality=1080; session=active');
  });

  for (final (label, entries, hit) in [
    ('sparse', ['第01集', '第03集'], -1),
    ('reordered', ['第02集', '第01集'], 0),
    ('special', ['第1集', 'SP02', '第02集'], 2),
    ('unlabelled', ['前篇', '后篇'], 1),
    ('single different episode', ['第1集'], -1),
  ]) {
    test('Aikanbot keeps the selected episode in a $label group', () async {
      final media = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/search') {
          return _html(
            '<div class="media"><a class="title-text" href="/play/722004">测试番剧 2022</a></div>',
          );
        }
        if (path == '/play/722004') {
          return _html(
            '<input id="current_id" value="722004"/><input id="e_token" value="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"/><input id="mtype" value="18"/>',
          );
        }
        if (path == '/api/getResN') {
          final urls = [
            for (final (index, title) in entries.indexed)
              '$title\$https://cdn.example.com/gap/$index.m3u8',
          ];
          return _json(
            jsonEncode({
              'state': 1,
              'data': {
                'list': [
                  {
                    'resData': jsonEncode([
                      {'url': urls.join('#')},
                    ]),
                  },
                ],
              },
            }),
          );
        }
        if (path.endsWith('.m3u8')) {
          media.add(path);
          return _playableHls();
        }
        return _playableSegment();
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _aikanbotRule,
        subject: _animeSubject,
        episode: _episode2,
      );
      expect(media.toSet(), <String>{if (hit >= 0) '/gap/$hit.m3u8'});
      expect(lines.any((l) => l.available), hit >= 0);
    });
  }

  group('split broadcast follows the selected result', () {
    const part = '作品 第２クール';
    const series = '作品';
    final api = _kazumiRule.copyWith(
      kazumi: KazumiParserConfig.fromJson({
        ..._kazumiRule.kazumi!.toJson(),
        'chapterMode': 'api',
        'chapterApiConfig': {
          'request': {'url': 'https://example.com/detail/7'},
          'format': 'delimited',
          'roadNamesPath': r'$.names',
          'roadEpisodesPath': r'$.urls',
        },
      }),
    );
    final xg = _aikanbotRule.copyWith(
      engine: 'xgcartoon-api',
      rawConfig: const {
        'videoBaseUrl': 'https://example.com',
        'mediaBaseUrl': 'https://cdn.example.com',
      },
    );
    final routes = [
      _animekoRule,
      _kazumiRule,
      _xbpqRule,
      api,
      _aikanbotRule,
      xg,
      _soraniRule,
    ];

    Future<void> check(
      RulePlugin rule,
      String candidate,
      List<String> labels, {
      int? first,
      int? season,
      bool split = true,
      bool useOrder = false,
      bool entryMatches = true,
      bool race = false,
      int? regularNumber,
      String? middleLink,
      String? soraniAlias,
    }) async {
      final seen = <int>{};
      final started = Completer<void>();
      final released = Completer<void>();
      var searches = 0, details = 0;
      final links = [
        for (final (i, name) in labels.indexed)
          '$name\$https://cdn.example.com/watch/$i.m3u8',
      ].join('#');
      final client = MockClient((r) async {
        final path = r.url.path;
        if (path.contains('search') || path == '/api/video') searches++;
        if (path == '/detail/7' || path == '/api/video/7') details++;
        if (path.contains('search')) {
          final lateAlias = race && r.url.queryParameters['wd'] == series;
          if (lateAlias) {
            await started.future;
            released.complete();
          }
          final title = lateAlias
              ? (candidate == part ? series : part)
              : candidate;
          return _html('''
            <div class="item"><strong>$title</strong><a class="detail" href="/detail/7">详情</a></div>
            <div class="result"><a href="/detail/7" title="$title">$title</a></div>
            <div class="module-item-pic"><a href="/detail/7" title="$title">$title</a></div>
            <div class="topic-list-box"><a href="/detail/7">$title</a></div>
            <a class="title-text" href="/detail/7">$title</a>
          ''');
        }
        if (path == '/detail/7') {
          if (race) {
            started.complete();
            await released.future;
          }
          if (rule == api) {
            return _json(jsonEncode({'names': 'a', 'urls': links}));
          }
          if (rule == _aikanbotRule) {
            return _html(
              '<input id="current_id" value="722004"/>'
              '<input id="e_token" value="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"/>'
              '<input id="mtype" value="18"/>',
            );
          }
          final rows = [
            for (final (i, name) in labels.indexed)
              '<li><a class="goto-chapter" '
                  '${i == 1 && middleLink != null ? middleLink : 'href="/watch/$i?chapter_id=$i"'}>'
                  '<span>$name</span></a></li>',
          ].join();
          return _html(
            '<div class="scroll-content"><div class="playlist"><ul class="line">$rows</ul></div></div>',
          );
        }
        if (path == '/api/getResN') {
          return _json(
            jsonEncode({
              'state': 1,
              'data': {
                'list': [
                  {
                    'resData': jsonEncode([
                      {'url': links},
                    ]),
                  },
                ],
              },
            }),
          );
        }
        if (path == '/api/video') {
          return _json(
            jsonEncode({
              'data': {
                'records': [
                  {'id': 7, 'title': candidate, 'alias': ?soraniAlias},
                ],
              },
            }),
          );
        }
        if (path == '/api/video/7') {
          return _json(
            jsonEncode({
              'data': {
                'episodes': [
                  for (final (i, name) in labels.indexed)
                    {
                      'episodeId': i + 1,
                      'episodeName': name,
                      if (useOrder) 'episodeOrder': i + 1,
                    },
                ],
              },
            }),
          );
        }
        if (path.startsWith('/api/video/episode/')) {
          seen.add(int.parse(r.url.pathSegments[3]) - 1);
        } else if (path.endsWith('/content_pframe_url')) {
          seen.add(int.parse(r.url.queryParameters['chapter_id']!));
        } else if (path.startsWith('/watch/')) {
          seen.add(int.parse(r.url.pathSegments.last.split('.').first));
        }
        return http.Response('end of fixture', 404);
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: rule,
        subject: AnimeSubject.fromJson({
          ..._animeSubject.toJson(),
          'title': split ? '作品 第2部分' : series,
          'originalTitle': series,
          'totalEpisodes': 13,
        }),
        episode: AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'number': regularNumber ?? 13,
          'seasonEpisodeNumber': regularNumber ?? 1,
          'seasonNumber': season,
        }),
        verifyPlayable: false,
      );
      for (final line in lines) {
        expect(line.episodeId, _episode.id);
        final path = Uri.tryParse(line.url ?? '')?.path ?? '';
        if (path.startsWith('/watch/')) {
          seen.add(int.parse(path.split('/').last.split('.').first));
        }
      }
      expect(searches, race ? 2 : greaterThan(0));
      expect(details, entryMatches ? 1 : 0);
      expect(seen, <int>{?first});
      if (!entryMatches) {
        expect(lines, isNotEmpty);
        expect(
          lines.map((line) => line.diagnosticStatus),
          everyElement(
            candidate.isEmpty
                ? isNot(PlaybackDiscoveryStatus.searchMiss)
                : equals(PlaybackDiscoveryStatus.searchMiss),
          ),
        );
      }
      if (season == 2 && candidate == '作品 第二季' && first == null) {
        expect(lines, isNotEmpty);
        expect(
          lines.map((line) => line.diagnosticStatus),
          everyElement(PlaybackDiscoveryStatus.matchedNoEpisode),
        );
      }
    }

    for (final rule in [_animekoRule, xg]) {
      test(
        '${rule.engine} keeps empty episode slots before resolving links',
        () async {
          const titles = ['启航', '归途', '终点'];
          for (final middle in [
            '',
            'href=""',
            if (rule == xg) 'href="/watch?chapter_id=!"',
          ]) {
            await check(
              rule,
              series,
              titles,
              regularNumber: 2,
              split: false,
              middleLink: middle,
            );
            await check(
              rule,
              series,
              titles,
              regularNumber: 3,
              split: false,
              middleLink: middle,
              first: 2,
            );
          }
          await check(
            rule,
            series,
            titles,
            regularNumber: 2,
            split: false,
            first: 1,
          );
        },
      );
    }
    test('a repeated chapter id cannot turn episode three into two', () async {
      const repeated = 'href="/watch?chapter_id=0"';
      await check(
        xg,
        series,
        ['启航', '归途', '终点'],
        regularNumber: 2,
        split: false,
        middleLink: repeated,
      );
      await check(
        xg,
        series,
        ['第1集', '第2集', '第3集'],
        regularNumber: 3,
        split: false,
        middleLink: repeated,
        first: 2,
      );
    });

    for (final rule in routes) {
      group(rule == api ? 'chapter API' : rule.engine, () {
        test(
          'a returned unrelated title is a search miss, not a supplier outage',
          () async {
            await check(rule, '其他作品', ['第1集'], entryMatches: false);
            await check(rule, '', ['第1集'], entryMatches: false);
          },
        );
        test('an alias cannot lend another title its part number', () async {
          await check(rule, '作品 / 番外 第2部分', ['第1集'], entryMatches: false);
          await check(rule, '作品 / 作品 第2部分', ['第1集'], first: 0);
        });
        test('two different parts cannot identify one result', () async {
          await check(rule, '作品 第3部分 / 作品 第2部分', ['第1集'], entryMatches: false);
        });
        if (rule == _kazumiRule || rule == _animekoRule || rule == _xbpqRule) {
          test('late alias leaves the selected numbering unchanged', () async {
            await check(rule, part, ['第1集'], first: 0, race: true);
            await check(rule, series, ['第1集'], race: true);
          });
        }
        test(
          'only a matched season detail may use bare local chapter numbers',
          () async {
            const labels = ['第1集', '第2集'];
            await check(rule, series, labels, season: 2, split: false);
            await check(rule, '作品 / 番外 第二季', labels, season: 2, split: false);
            await check(
              rule,
              '作品 第二季',
              labels,
              season: 2,
              split: false,
              first: 0,
            );
            await check(
              rule,
              '作品 第二季',
              ['第2集', '第13集'],
              season: 2,
              split: false,
            );
          },
        );
        test('named part with season-wide chapters', () async {
          final rows = [for (var n = 13; n <= 25; n++) 'S01E$n'];
          await check(rule, part, rows, first: 0);
          await check(rule, part, rows, first: 0, season: 1);
        });
        test('named part with restarted numbering', () async {
          await check(rule, part, [
            for (var n = 1; n <= 13; n++) '第$n集',
          ], first: 0);
        });
        test('bare alias cannot supply local one', () async {
          await check(rule, series, ['第1集', '第2集']);
          await check(rule, series, ['第1集', '第13集'], first: 1);
        });
        test(
          'reject wrong part, conflicting season and unsupported guesses',
          () async {
            await check(rule, '作品 第3部分', ['第1集'], entryMatches: false);
            await check(rule, part, ['S02E01', 'S02E13'], season: 1);
            await check(rule, series, ['S01E13'], split: false);
            await check(rule, part, ['第13集']);
          },
        );
      });
    }
    for (final title in [part, '作品 第2部分']) {
      test(
        'Sorani preserves $title when alias repeats the exact base',
        () async {
          await check(
            _soraniRule,
            title,
            [for (var n = 13; n <= 25; n++) 'S01E$n'],
            soraniAlias: series,
            first: 0,
          );
          await check(_soraniRule, title, ['第13集'], soraniAlias: series);
        },
      );
    }
    test(
      'Sorani needs direct part evidence, not subtitle text or other names',
      () async {
        for (final (title, alias) in [
          ('作品 第3部分', series),
          ('作品 全集 字幕提及 第2部分', series),
          ('作品 第2部分 预告', series),
          ('续作 第2部分', series),
          (part, '另一部'),
          (part, '作品 第3部分'),
          (part, '作品 第二季'),
        ]) {
          await check(
            _soraniRule,
            title,
            ['第1集'],
            soraniAlias: alias,
            entryMatches: false,
          );
        }
      },
    );
    test(
      'provider order remains authoritative inside the selected part',
      () async {
        await check(
          _soraniRule,
          part,
          [for (var n = 13; n <= 25; n++) '第$n集'],
          first: 0,
          useOrder: true,
        );
      },
    );
  });

  group('selected season', () {
    AnimeSubject entry(String title) => AnimeSubject.fromJson({
      ..._animeSubject.toJson(),
      'title': title,
      'originalTitle': '作品',
    });
    AnimeEpisode target(int? season) => AnimeEpisode.fromJson({
      ..._episode2.toJson(),
      'seasonNumber': season,
      'seasonEpisodeNumber': 2,
    });

    for (final (label, title, season, result, chapter, detail, play) in [
      ('wrong entry', '作品', 1, '作品第二季', '第2集', false, false),
      ('wrong order label', '作品', 1, '作品', 'S02E02', true, false),
      ('named season', '作品 第一季', null, '作品', '第二季 第2集', true, false),
      ('same season', '作品', 2, '作品第二季', 'S02E02', true, true),
      ('unknown season', '作品', null, '作品第二季', 'S02E02', true, true),
      ('programme number', '作品', 1, '作品', '第2期', true, true),
    ]) {
      test('Sorani $label', () async {
        final paths = <String>[];
        final client = MockClient((request) async {
          final path = request.url.path;
          paths.add(path);
          final data = switch (path) {
            '/api/video' => {
              'records': [
                {'id': 10, 'title': result},
              ],
            },
            '/api/video/10' => {
              'episodes': [
                {'episodeId': 20, 'episodeOrder': 2, 'episodeName': chapter},
              ],
            },
            _ => {'canPlay': false},
          };
          return _json(jsonEncode({'data': data}));
        });
        await RulePlaybackResolver(client: client).resolveRule(
          rule: _soraniRule,
          subject: entry(title),
          episode: target(season),
          verifyPlayable: false,
        );
        expect(paths, contains('/api/video'));
        expect(paths.contains('/api/video/10'), detail);
        expect(paths.contains('/api/video/episode/20/play'), play);
      });
    }

    for (final (label, title, season, result, chapter, hit) in [
      ('wrong chapter', '作品 第一季', null, '作品第一季', 'S02E02', false),
      ('named chapter', '作品 第一季', null, '作品第一季', 'S01E02', true),
      ('unknown season', '作品', null, '作品第二季', '第2集', false),
      ('wrong series name', '作品 第一季', 2, '作品第一季', '第2集', false),
      ('explicit sequel', '作品 第一季', 2, '作品第二季', '第2集', true),
    ]) {
      test('TVBox $label', () async {
        final client = MockClient(
          (_) async => _json(
            jsonEncode({
              'list': [
                {
                  'vod_id': '101',
                  'vod_name': result,
                  'type_name': '国产动漫',
                  'vod_play_url': '$chapter\$https://media.example/item.mp4',
                },
              ],
            }),
          ),
        );
        final lines = await RulePlaybackResolver(client: client).resolveRule(
          rule: _soraniRule.copyWith(
            engine: 'tvbox-json-api',
            baseUrl: 'https://catalog.example/api.php',
            rawConfig: const {'searchAction': 'detail'},
          ),
          subject: entry(title),
          episode: target(season),
          verifyPlayable: false,
        );
        expect(lines.any((line) => line.url?.isNotEmpty == true), hit);
      });
    }

    for (final rule in [_animekoRule, _kazumiRule, _xbpqRule]) {
      for (final (label, episode) in [
        ('field', target(1)),
        (
          'chapter',
          AnimeEpisode.fromJson({...target(null).toJson(), 'title': 'S01E02'}),
        ),
      ]) {
        test(
          '${rule.name} $label ignores wrong seasons even when returned first',
          () async {
            final details = <String>[];
            final client = MockClient((request) async {
              final path = request.url.path;
              if (!path.contains('search')) {
                details.add(path);
                return http.Response('not found', 404);
              }
              return _html(
                [
                  for (final n in [2, 1]) ...[
                    '<div class="item"><strong>作品第$n季</strong><a class="detail" href="/d$n">详情</a></div>',
                    '<div class="result"><a href="/d$n" title="作品第$n季">作品第$n季</a></div>',
                    '<div class="module-item-pic"><a href="/d$n" title="作品第$n季">作品第$n季</a></div>',
                  ],
                ].join(),
              );
            });
            await RulePlaybackResolver(
              client: client,
            ).resolveRule(rule: rule, subject: entry('作品'), episode: episode);
            expect(details, ['/d1']);
          },
        );
      }
    }
  });

  for (final (label, orders, hit) in [
    ('sparse', <Object>[1, 3], -1),
    ('fraction', <Object>[1, 1.5, 3], -1),
    ('string', <Object>['02', '01'], 0),
    ('integer decimal', <Object>[2.0, 1], 0),
    ('ambiguous', <Object>[1, 2, 2], -1),
    ('invalid', <Object>[1, '??'], -1),
    ('ordered', <Object?>[null, null], 1),
  ]) {
    test('Sorani preserves identity for $label episode orders', () async {
      final played = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/video') {
          return _json(
            '{"data":{"records":[{"id":4550,"title":"测试番剧","alias":"Test Anime"}]}}',
          );
        }
        if (path == '/api/video/4550') {
          return _json(
            jsonEncode({
              'data': {
                'episodes': [
                  for (final (i, order) in orders.indexed)
                    {
                      'episodeId': i + 10,
                      'episodeOrder': ?order,
                      'isVip': false,
                    },
                ],
              },
            }),
          );
        }
        if (path.startsWith('/api/video/episode/')) {
          played.add(path);
          return _json(
            '{"data":{"canPlay":true,"playUrl":"https://cdn.example.com/sorani/02.m3u8"}}',
          );
        }
        return path.endsWith('.m3u8') ? _playableHls() : _playableSegment();
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _soraniRule,
        subject: _animeSubject,
        episode: _episode2,
      );
      expect(played.toSet(), <String>{
        if (hit >= 0) '/api/video/episode/${hit + 10}/play',
      });
      expect(lines.any((l) => l.available), hit >= 0);
    });
  }

  test('Aikanbot full inventory keeps more than eight independent routes', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/search':
          return _html(
            '<a class="title-text" href="/play/722004">${_animeSubject.title} 2022</a>',
          );
        case '/play/722004':
          return _html(
            '<input id="current_id" value="722004"/><input id="e_token" value="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"/><input id="mtype" value="18"/>',
          );
        case '/api/getResN':
          return http.Response(
            jsonEncode({
              'state': 1,
              'data': {
                'list': List.generate(
                  12,
                  (_) => {
                    'resData': jsonEncode([
                      {
                        'url':
                            r'第01集$https://cdn.example.com/aikan/all.m3u8#第02集$https://cdn.example.com/aikan/all.m3u8',
                      },
                    ]),
                  },
                ),
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        case '/aikan/all.m3u8':
          return _playableHls();
        case '/aikan/segment-1.ts':
          return _playableSegment();
      }
      return http.Response('not found', 404);
    });
    final lines = await RulePlaybackResolver(client: client).resolveRule(
      rule: _aikanbotRule,
      subject: _animeSubject,
      episode: _episode2,
    );
    expect(lines, hasLength(12));
    expect(lines.map((l) => l.id).toSet(), hasLength(12));
  });

  test(
    'Aikanbot API resolves the selected episode without loading its player',
    () async {
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/search':
            expect(request.url.queryParameters['q'], _animeSubject.title);
            return _html('''
            <div class="media">
              <a class="title-text" href="/play/722004">${_animeSubject.title} 2022</a>
            </div>
          ''');
          case '/play/722004':
            return _html('''
            <input id="current_id" value="722004"/>
            <input id="e_token" value="abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"/>
            <input id="mtype" value="18"/>
          ''');
          case '/api/getResN':
            expect(request.url.queryParameters['videoId'], '722004');
            expect(request.url.queryParameters['mtype'], '18');
            expect(request.url.queryParameters['token'], isNotEmpty);
            return http.Response(
              '{"state":1,"data":{"list":[{"resData":"[{\\"url\\":\\"第01集\$https://cdn.example.com/aikan/01.m3u8#第02集\$https://cdn.example.com/aikan/02.m3u8\\"}]"}]}}',
              200,
              headers: const {
                'content-type': 'application/json; charset=utf-8',
              },
            );
          case '/aikan/02.m3u8':
            return _playableHls();
          case '/aikan/segment-1.ts':
            return _playableSegment();
        }
        return http.Response('not found', 404);
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _aikanbotRule,
        subject: _animeSubject,
        episode: _episode2,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/aikan/02.m3u8');
      expect(
        lines.single.headers['Referer'],
        'https://example.com/play/722004',
      );
    },
  );

  test('DBKU XBPQ rule decodes its page-provided HLS address', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/vodsearch/-------------.html':
          return _html('''
            <li class="clearfix">
              <a class="searchkey" href="/voddetail/4209.html">测试番剧</a>
            </li>
          ''');
        case '/voddetail/4209.html':
          return _html('''
            <ul class="myui-content__list"><li><a href="/vodplay/4209-1-1.html">第2集</a></li></ul>
          ''');
        case '/vodplay/4209-1-1.html':
          return _html('''
            <script>
              var player_test={"encrypt":2,"url":"aHR0cHMlM0ElMkYlMkZjZG4uZXhhbXBsZS5jb20lMkZkYmt1JTJGaW5kZXgubTN1OA=="};
            </script>
          ''');
        case '/dbku/index.m3u8':
          return _playableHls();
        case '/dbku/segment-1.ts':
          return _playableSegment();
      }
      return http.Response('not found', 404);
    });

    final lines = await RulePlaybackResolver(
      client: client,
    ).resolveRule(rule: _dbkuRule, subject: _animeSubject, episode: _episode2);

    expect(lines, hasLength(1));
    expect(lines.single.available, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/dbku/index.m3u8');
  });

  test('Nivod XBPQ rule probes its page-provided HLS playlist', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/s/-------------/':
          return _html('''
            <div class="module-card-item-title"><a href="/nivod/55947/"><strong>测试番剧</strong></a></div>
          ''');
        case '/nivod/55947/':
          return _html('''
            <div class="module-play-list-content"><a class="module-play-list-link" href="/niplay/55947-1-1/"><span>第2集</span></a></div>
          ''');
        case '/niplay/55947-1-1/':
          return _html('''
            <script>var player_test={"encrypt":0,"url":"https://cdn.example.com/nivod/index"};</script>
          ''');
        case '/nivod/index':
          return _playableHls();
        case '/nivod/segment-1.ts':
          return _playableSegment();
      }
      return http.Response('not found', 404);
    });

    final lines = await RulePlaybackResolver(
      client: client,
    ).resolveRule(rule: _nivodRule, subject: _animeSubject, episode: _episode2);

    expect(lines, hasLength(1));
    expect(lines.single.available, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/nivod/index');
  });

  test(
    'Sorani API resolves a fresh HLS playlist for the selected episode',
    () async {
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/api/video':
            expect(request.url.queryParameters['keyword'], _animeSubject.title);
            expect(request.headers['origin'], 'https://www.sorani.net');
            return _json('''
            {"data":{"records":[{"id":4550,"title":"测试番剧","alias":"Test Anime"}]}}
          ''');
          case '/api/video/4550':
            return _json('''
            {"data":{"episodes":[
              {"episodeId":10,"episodeOrder":1,"isVip":false},
              {"episodeId":20,"episodeOrder":2,"isVip":false}
            ]}}
          ''');
          case '/api/video/episode/20/play':
            expect(request.url.queryParameters['lineCode'], 'anime_jp_m3u8');
            return _json('''
            {"data":{"canPlay":true,"playUrl":"https://cdn.example.com/sorani/02.m3u8"}}
          ''');
          case '/sorani/02.m3u8':
            return _playableHls();
          case '/sorani/segment-1.ts':
            return _playableSegment();
        }
        return http.Response('not found', 404);
      });

      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _soraniRule,
        subject: _animeSubject,
        episode: _episode2,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/sorani/02.m3u8');
      expect(lines.single.headers['Referer'], 'https://www.sorani.net/');
    },
  );

  test(
    'Animeko json-path-indexed search resolves the current episode',
    () async {
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/anime/02.m3u8':
            return _playableHls();
          case '/anime/segment-1.ts':
            return _playableSegment();
          case '/api/videos/search':
            expect(request.url.query, contains('q='));
            return http.Response(
              '{"data":{"videos":['
              '{"name":"测试番剧","slug":"anime"},'
              '{"name":"其他作品","slug":"other"}'
              ']}}',
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          case '/video/anime':
            return _html('''
            <div class="playlist">
              <a href="/play/1.html">第1集</a>
              <a href="/play/2.html">第2集</a>
            </div>
          ''');
          case '/play/2.html':
            return _html('''
            <script>
              window.player = {url: "https://cdn.example.com/anime/02.m3u8"};
            </script>
          ''');
        }
        return http.Response('not found', 404);
      });

      final resolver = RulePlaybackResolver(client: client);
      final lines = await resolver.resolveRule(
        rule: _animekoJsonRule,
        subject: _animeSubject,
        episode: _episode2,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/anime/02.m3u8');
    },
  );

  for (final incomplete in [
    {'slug': 'wrong'},
    {'name': '  ', 'slug': 'wrong'},
    {'name': '另一部'},
    {'name': '另一部', 'slug': null},
  ]) {
    test('Animeko keeps search rows aligned after $incomplete', () async {
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/videos/search') {
          return _json(
            jsonEncode({
              'data': {
                'videos': [
                  {'name': '其他条目', 'slug': 'other'},
                  incomplete,
                  {'name': _animeSubject.title, 'slug': 'right'},
                  {'name': '另一个条目', 'slug': 'following'},
                ],
              },
            }),
          );
        }
        final slug = request.url.pathSegments.last;
        if (path.startsWith('/video/')) {
          return _html(
            '<div class="playlist"><a href="/play/$slug">第1集</a></div>',
          );
        }
        if (path.startsWith('/play/')) {
          return _html(
            '<script>var cfg={url: "https://cdn.example.com/$slug.m3u8"};</script>',
          );
        }
        return path.endsWith('.m3u8') ? _playableHls() : _playableSegment();
      });
      final resolver = RulePlaybackResolver(client: client);
      addTearDown(resolver.clearCaches);
      final lines = await resolver.resolveRule(
        rule: _animekoJsonRule,
        subject: _animeSubject,
        episode: _episode,
      );
      expect(lines.single.url, 'https://cdn.example.com/right.m3u8');
    });
  }

  test(
    'Animeko json-path-indexed applies linkTemplate, bracket keys, inline flag, and encrypt=2 percent-encoded base64',
    () async {
      // Base64 of percent-encoded "https://cdn.example.com/anime/01.mp4"
      // (%68%74%74%70%73%3A%2F%2Fcdn.example.com%2Fanime%2F01.mp4)
      final percentEncoded =
          '%68%74%74%70%73%3A%2F%2Fcdn.example.com%2Fanime%2F01.mp4';
      final b64Payload = base64Encode(utf8.encode(percentEncoded));
      final rule = RulePlugin(
        id: 'custom:animeko:template',
        name: 'AnimekoTemplateTest',
        version: '2',
        source: RuleSourceKind.custom,
        contentType: RuleContentType.anime,
        engine: 'animeko-web-selector',
        updatedAt: _date,
        qualityScore: 90,
        tags: const ['Animeko'],
        baseUrl: 'https://example.com',
        searchUrl: 'https://api.example.com/search?wd={keyword}',
        searchable: true,
        quickSearch: true,
        filterable: false,
        permissionManifest: const RulePermissionManifest.official(
          id: 'custom:animeko:template',
          name: 'AnimekoTemplateTest',
          version: '2',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['example.com', 'api.example.com'],
          mediaDomains: ['cdn.example.com'],
          customReferer: true,
        ),
        animeko: const AnimekoWebSelectorConfig(
          searchUrl: 'https://api.example.com/search?wd={keyword}',
          rawBaseUrl: 'https://example.com',
          subjectFormatId: 'json-path-indexed',
          channelFormatId: 'index-grouped',
          subjectJsonPathIndexed: AnimekoSubjectJsonPathIndexedConfig(
            selectNames: r"$.list[*]['name']",
            selectLinks: r"$.list[*]['id']",
            linkTemplate: '/GV{value}/',
          ),
          channelFlattened: AnimekoChannelFlattenedConfig(
            selectEpisodeLists: '.playlist',
            selectEpisodesFromList: 'a',
            matchEpisodeSortFromName: r'第\s*(?<ep>\d+)',
          ),
          matchVideoUrl: r'(?i)(?<v>https?://[^\s]+\.(?:mp4|m3u8))',
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/anime/01.mp4') {
          return http.Response.bytes(
            _mp4ProbeSample(),
            206,
            headers: {
              'content-type': 'video/mp4',
              'content-range': 'bytes 0-23/104857600',
            },
          );
        }
        switch (request.url.path) {
          case '/search':
            return _json('{"list":[{"id":26879,"name":"测试番剧"}]}');
          case '/GV26879/':
            return _html(
              '<div class="playlist"><a href="/playGV26879-1-1/">第1集</a></div>',
            );
          case '/playGV26879-1-1/':
            return _html(
              '<script>var player_aaaa={"flag":"play","encrypt":2,"url":"$b64Payload"};</script>',
            );
        }
        return http.Response('not found', 404);
      });

      final resolver = RulePlaybackResolver(client: client);
      final lines = await resolver.resolveRule(
        rule: rule,
        subject: _animeSubject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/anime/01.mp4');
    },
  );

  test(
    'opaque player token and same-origin HTML url do not short-circuit WebView sniffing',
    () async {
      final sniffer = _FakeAnimekoWebViewSniffer(
        observedUrl: 'https://cdn.example.com/sniffed/01.m3u8',
      );
      final rule = _animekoRule.copyWith(
        requiresWebView: true,
        permissionManifest: const RulePermissionManifest.official(
          id: 'custom:animeko:test',
          name: 'AnimekoTest',
          version: '2',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['example.com'],
          mediaDomains: ['cdn.example.com'],
          javascript: true,
          webViewSniffing: true,
          customReferer: true,
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/sniffed/01.m3u8') return _playableHls();
        if (request.url.path == '/sniffed/segment-1.ts') {
          return _playableSegment();
        }
        switch (request.url.path) {
          case '/search':
            return _html(
              '<div class="result"><a href="/detail/1.html">测试番剧</a></div>',
            );
          case '/detail/1.html':
            return _html(
              '<div class="playlist"><a href="/play/1/1">第1集</a></div>',
            );
          case '/play/1/1':
            return _html('''
              <script type="application/ld+json">{"url":"https://example.com/play/1/1"}</script>
              <script>var player_aaaa={"encrypt":0,"url":"Tuzimi-1754759450"};</script>
            ''');
        }
        return http.Response('not found', 404);
      });

      final resolver = RulePlaybackResolver(
        client: client,
        animekoWebViewSniffer: sniffer,
      );
      final lines = await resolver.resolveRule(
        rule: rule,
        subject: _animeSubject,
        episode: _episode,
      );

      expect(sniffer.calls, 1);
      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/sniffed/01.m3u8');
    },
  );

  test(
    'xgcartoon-api resolves search, chapter id, pframe vid, and verified HLS playlist',
    () async {
      final rule = RulePlugin(
        id: 'managed:xgcartoon-test',
        name: 'XgCartoonTest',
        version: '1.0',
        source: RuleSourceKind.custom,
        contentType: RuleContentType.anime,
        engine: 'xgcartoon-api',
        updatedAt: _date,
        qualityScore: 95,
        tags: const ['clean'],
        baseUrl: 'https://catalog.example.com',
        searchUrl: 'https://catalog.example.com/search?q={keyword}',
        searchable: true,
        quickSearch: true,
        filterable: false,
        rawConfig: const {
          'videoBaseUrl': 'https://video.example.com',
          'playerHost': 'pframe.example.com',
          'mediaBaseUrl': 'https://cdn.example.com',
        },
        permissionManifest: const RulePermissionManifest.official(
          id: 'managed:xgcartoon-test',
          name: 'XgCartoonTest',
          version: '1.0',
          engine: 'xgcartoon-api',
          contentTypes: ['anime'],
          pageDomains: ['catalog.example.com', 'video.example.com'],
          mediaDomains: ['cdn.example.com'],
          customReferer: true,
          customOrigin: true,
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/vid-abc-123/playlist.m3u8') {
          return _playableHls();
        }
        if (request.url.path == '/vid-abc-123/segment-1.ts') {
          return _playableSegment();
        }
        switch (request.url.path) {
          case '/search':
            return _html('''
              <div class="topic-list-box">
                <a href="/detail/test-anime">
                  <div class="topic-list-item__info"><div class="h3">测试番剧</div></div>
                </a>
              </div>
            ''');
          case '/detail/test-anime':
            return _html('''
              <div class="detail-right__volumes">
                <a class="goto-chapter" href="/user/page_direct?cartoon_id=test&chapter_id=ep01id">第01话 开篇</a>
              </div>
            ''');
          case '/user/amp/content_pframe_url':
            expect(request.url.queryParameters['chapter_id'], 'ep01id');
            return _json(
              '{"result":true,"data":"https://pframe.example.com/pframe/player.htm?vid=vid-abc-123"}',
            );
        }
        return http.Response('not found', 404);
      });

      final resolver = RulePlaybackResolver(client: client);
      final lines = await resolver.resolveRule(
        rule: rule,
        subject: _animeSubject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(
        lines.single.url,
        'https://cdn.example.com/vid-abc-123/playlist.m3u8',
      );
    },
  );

  test(
    'verifyPlaybackLine preserves retryable requiresClientProbe on transient 403/timeout but clears terminal 404',
    () async {
      final candidate = const PlaybackLine(
        id: 'probe-retry-line',
        episodeId: 1,
        providerId: 'provider-a',
        providerName: 'Provider A',
        title: '第1集',
        quality: '1080P',
        format: 'HLS',
        url: 'https://cdn.example.com/ep1.m3u8',
        available: false,
        requiresClientProbe: true,
      );

      final transientResolver = RulePlaybackResolver(
        client: MockClient((_) async => http.Response('rate limited', 403)),
      );
      final retryable = await transientResolver.verifyPlaybackLine(
        line: candidate,
        enrichMetadata: false,
        forceRefresh: true,
      );
      expect(retryable.available, isFalse);
      expect(retryable.requiresClientProbe, isTrue);
      expect(retryable.url, candidate.url);
      expect(retryable.sourceErrorCategory, 'http_403');

      final notFoundResolver = RulePlaybackResolver(
        client: MockClient((_) async => http.Response('not found', 404)),
      );
      final terminal = await notFoundResolver.verifyPlaybackLine(
        line: candidate,
        enrichMetadata: false,
        forceRefresh: true,
      );
      expect(terminal.available, isFalse);
      expect(terminal.requiresClientProbe, isFalse);
      expect(terminal.url, isNull);
      expect(terminal.sourceErrorCategory, 'http_404');
    },
  );

  test(
    'same-origin extensionless stream URL inside var player_aaaa is accepted and probed',
    () async {
      final rule = _animekoRule.copyWith(
        permissionManifest: const RulePermissionManifest.official(
          id: 'custom:animeko:test',
          name: 'AnimekoTest',
          version: '2',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['example.com'],
          mediaDomains: ['example.com'],
          customReferer: true,
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/stream/ep01') {
          return http.Response.bytes(
            _mp4ProbeSample(),
            206,
            headers: {
              'content-type': 'video/mp4',
              'content-range': 'bytes 0-23/104857600',
            },
          );
        }
        switch (request.url.path) {
          case '/search':
            return _html(
              '<div class="result"><a href="/detail/1.html">测试番剧</a></div>',
            );
          case '/detail/1.html':
            return _html(
              '<div class="playlist"><a href="/play/1/1">第1集</a></div>',
            );
          case '/play/1/1':
            return _html(
              '<script>var player_aaaa={"encrypt":0,"url":"https://example.com/stream/ep01"};</script>',
            );
        }
        return http.Response('not found', 404);
      });

      final resolver = RulePlaybackResolver(client: client);
      final lines = await resolver.resolveRule(
        rule: rule,
        subject: _animeSubject,
        episode: _episode,
      );
      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://example.com/stream/ep01');
    },
  );

  test(
    'verifyPlaybackLine clears stale clientVerified when force-refresh probe fails transiently',
    () async {
      final previouslyVerified = const PlaybackLine(
        id: 'stale-client-verified',
        episodeId: 1,
        providerId: 'provider-a',
        providerName: 'Provider A',
        title: '第1集',
        quality: '1080P',
        format: 'HLS',
        url: 'https://cdn.example.com/ep1.m3u8',
        available: true,
        clientVerified: true,
        queryLocation: 'hybrid',
        diagnosticStatus: PlaybackDiscoveryStatus.matched,
      );

      final resolver = RulePlaybackResolver(
        client: MockClient((_) async => http.Response('rate limited', 403)),
      );
      final failed = await resolver.verifyPlaybackLine(
        line: previouslyVerified,
        enrichMetadata: false,
        forceRefresh: true,
      );
      expect(failed.available, isFalse);
      expect(failed.clientVerified, isFalse);
      expect(failed.requiresClientProbe, isTrue);
      expect(
        failed.diagnosticStatus,
        PlaybackDiscoveryStatus.clientProbeRequired,
      );
      expect(failed.url, previouslyVerified.url);
    },
  );

  test(
    'JSON-LD poster URLs and schema roots do not hijack playable URL extraction, and unpadded encrypt=2 with %uXXXX decodes cleanly',
    () async {
      // Unpadded base64 of JS-escaped URL with %uXXXX Chinese character.
      final escaped =
          'https%3A%2F%2Fcdn.example.com%2F%u7B2C1%u96C6%2Findex.m3u8';
      final unpaddedB64 = base64Encode(
        utf8.encode(escaped),
      ).replaceAll('=', '');
      final rule = _animekoRule.copyWith(
        permissionManifest: const RulePermissionManifest.official(
          id: 'custom:animeko:test',
          name: 'AnimekoTest',
          version: '2',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['example.com'],
          mediaDomains: ['cdn.example.com'],
          customReferer: true,
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/index.m3u8')) return _playableHls();
        if (request.url.path.endsWith('/segment-1.ts')) {
          return _playableSegment();
        }
        switch (request.url.path) {
          case '/search':
            return _html(
              '<div class="result"><a href="/detail/1.html">测试番剧</a></div>',
            );
          case '/detail/1.html':
            return _html(
              '<div class="playlist"><a href="/play/1/1">第1集</a></div>',
            );
          case '/play/1/1':
            return _html('''
              <script type="application/ld+json">
                {"@context":"https://schema.org","url":"https://img.cdn.example/cover.jpg"}
              </script>
              <script>var player_aaaa={"encrypt":2,"url":"$unpaddedB64"};</script>
            ''');
        }
        return http.Response('not found', 404);
      });

      final lines = await RulePlaybackResolver(
        client: client,
      ).resolveRule(rule: rule, subject: _animeSubject, episode: _episode);
      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(
        lines.single.url,
        'https://cdn.example.com/${Uri.encodeComponent("第1集")}/index.m3u8',
      );

      // Without var player_*, a JSON-LD image URL or schema root must not
      // hijack extraction before a later direct .m3u8 URL.
      final jsonLdClient = MockClient((request) async {
        if (request.url.path == '/real/index.m3u8') return _playableHls();
        if (request.url.path == '/real/segment-1.ts') return _playableSegment();
        switch (request.url.path) {
          case '/search':
            return _html(
              '<div class="result"><a href="/detail/2.html">测试番剧</a></div>',
            );
          case '/detail/2.html':
            return _html(
              '<div class="playlist"><a href="/play/2/1">第1集</a></div>',
            );
          case '/play/2/1':
            return _html('''
              <script type="application/ld+json">
                {"url":"https://schema.org","image":{"url":"https://img.cdn.example/cover.jpg"}}
              </script>
              <script>window.stream = "https://cdn.example.com/real/index.m3u8";</script>
            ''');
        }
        return http.Response('not found', 404);
      });
      final jsonLdLines = await RulePlaybackResolver(
        client: jsonLdClient,
      ).resolveRule(rule: rule, subject: _animeSubject, episode: _episode);
      expect(jsonLdLines, hasLength(1));
      expect(jsonLdLines.single.available, isTrue);
      expect(jsonLdLines.single.url, 'https://cdn.example.com/real/index.m3u8');
    },
  );

  group(
    'xgcartoon-api with derived video domain and protocol-relative frame',
    () {
      final rule = RulePlugin(
        id: 'custom:xgcartoon:auto-manifest',
        name: 'XgCartoonAuto',
        version: '1.0',
        source: RuleSourceKind.custom,
        contentType: RuleContentType.anime,
        engine: 'xgcartoon-api',
        updatedAt: _date,
        qualityScore: 90,
        tags: const ['anime'],
        baseUrl: 'https://www.xgcartoon.example',
        searchUrl: 'https://www.xgcartoon.example/search?q={keyword}',
        searchable: true,
        quickSearch: true,
        filterable: false,
        rawConfig: const {
          'videoBaseUrl': 'https://video.xgcartoon.example',
          'mediaBaseUrl': 'https://cdn.example.com',
          'playerHost': 'pframe.example.com',
        },
      );
      Future<PlaybackLine> resolve(http.Response Function() playlist) async {
        final client = MockClient((request) async {
          if (request.url.path == '/vid-proto/playlist.m3u8') {
            return playlist();
          }
          if (request.url.path == '/vid-proto/segment-1.ts') {
            return _playableSegment();
          }
          switch (request.url.path) {
            case '/search':
              return _html('''
              <div class="topic-list-box">
                <a href="/detail/test-anime">
                  <div class="topic-list-item__info"><div class="h3">测试番剧</div></div>
                </a>
              </div>
            ''');
            case '/detail/test-anime':
              return _html('''
              <div class="detail-right__volumes">
                <a class="goto-chapter" href="/user/page_direct?chapter_id=ep01">第01话</a>
              </div>
            ''');
            case '/user/amp/content_pframe_url':
              return _json(
                '{"result":true,"data":"//pframe.example.com/player?foo=1&amp;vid=vid-proto"}',
              );
          }
          return http.Response('not found', 404);
        });

        final resolver = RulePlaybackResolver(client: client);
        addTearDown(resolver.clearCaches);
        final lines = await resolver.resolveRule(
          rule: rule,
          subject: _animeSubject,
          episode: _episode,
        );
        return lines.single;
      }

      test('resolves a valid HLS playlist', () async {
        expect(
          rule.effectiveManifest.pageDomains,
          contains('video.xgcartoon.example'),
        );
        final line = await resolve(_playableHls);
        expect(line.available, isTrue);
        expect(line.url, 'https://cdn.example.com/vid-proto/playlist.m3u8');
      });

      for (final (code, category, retry) in [
        (200, 'invalid_media', false),
        (403, 'http_403', true),
        (404, 'http_404', false),
        (410, 'http_410', false),
      ]) {
        test('first probe handles $category without an extra open', () async {
          final line = await resolve(
            () => http.Response(
              '<html><body>Error</body></html>',
              code,
              headers: {'content-type': 'text/html'},
            ),
          );
          expect(line.available, isFalse);
          expect(line.sourceErrorCategory, category);
          expect(line.requiresClientProbe, retry);
          expect(line.url, retry ? isNotNull : isNull);
        });
      }
    },
  );

  test(
    'Animeko JSONPath supports bracketed dotted keys and numeric array indices',
    () async {
      final rule = _animekoJsonRule.copyWith(
        animeko: AnimekoWebSelectorConfig(
          searchUrl: 'https://example.com/api/search?q={keyword}',
          rawBaseUrl: 'https://example.com/',
          subjectFormatId: 'json-path-indexed',
          channelFormatId: 'index-grouped',
          defaultResolution: '1080P',
          subjectJsonPathIndexed: const AnimekoSubjectJsonPathIndexedConfig(
            selectNames: r"$['vod.groups'][0]['vod.items'][*]['vod.title']",
            selectLinks: r"$['vod.groups'][0]['vod.items'][*]['vod.slug']",
            linkTemplate: '/detail/{value}.html',
          ),
          channelFlattened: const AnimekoChannelFlattenedConfig(
            selectEpisodeLists: '.playlist',
            selectEpisodesFromList: 'a',
            matchEpisodeSortFromName: r'第\s*(?<ep>\d+)',
          ),
          matchVideoUrl: r'url:\s*"(?<v>https?:\/\/.+\.(m3u8|mp4))"',
        ),
        permissionManifest: const RulePermissionManifest.official(
          id: 'custom:animeko:json',
          name: 'AnimekoJsonTest',
          version: '2',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['example.com'],
          mediaDomains: ['cdn.example.com'],
          customReferer: true,
        ),
      );
      final client = MockClient((request) async {
        if (request.url.path == '/ep1.m3u8') return _playableHls();
        if (request.url.path == '/segment-1.ts') return _playableSegment();
        switch (request.url.path) {
          case '/api/search':
            return _json(
              '{"vod.groups":[{"vod.items":[{"vod.title":"测试番剧","vod.slug":"s1"}]}]}',
            );
          case '/detail/s1.html':
            return _html(
              '<div class="playlist"><a href="/play/s1/1">第1集</a></div>',
            );
          case '/play/s1/1':
            return _html(
              '<script>var cfg={url: "https://cdn.example.com/ep1.m3u8"};</script>',
            );
        }
        return http.Response('not found', 404);
      });

      final lines = await RulePlaybackResolver(
        client: client,
      ).resolveRule(rule: rule, subject: _animeSubject, episode: _episode);
      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/ep1.m3u8');
    },
  );
}

class _FakeAnimekoWebViewSniffer implements AnimekoWebViewSniffer {
  _FakeAnimekoWebViewSniffer({
    required this.observedUrl,
    this.cookieHeader = '',
  });

  final String observedUrl;
  final String cookieHeader;
  int calls = 0;

  @override
  bool get supported => true;

  @override
  Future<AnimekoWebViewSniffResult?> sniff(
    AnimekoWebViewSniffRequest request,
  ) async {
    calls += 1;
    return AnimekoWebViewSniffResult(
      videoUrl: await request.matchVideo(
        observedUrl,
        request.pageUrl.toString(),
      ),
      cookieHeader: cookieHeader,
    );
  }
}

const _playableHlsManifest = '''
#EXTM3U
#EXT-X-TARGETDURATION:10
#EXTINF:10.0,
segment-1.ts
#EXT-X-ENDLIST
''';

http.Response _playableHls() => http.Response(
  _playableHlsManifest,
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

http.Response _playableSegment() => http.Response.bytes(
  _mpegTsSample(),
  206,
  headers: {'content-type': 'video/mp2t'},
);

List<int> _mpegTsSample() {
  final bytes = List<int>.filled(188 * 2, 0);
  bytes[0] = 0x47;
  bytes[188] = 0x47;
  return bytes;
}

List<int> _mp4ProbeSample() {
  return <int>[
    0,
    0,
    0,
    24,
    ...ascii.encode('ftyp'),
    ...List<int>.filled(16, 0),
  ];
}

List<int> _mp4StartupSample({required bool moovBeforeMdat}) {
  return <int>[
    ..._isoBox('ftyp', size: 24),
    if (moovBeforeMdat) ..._isoBox('moov'),
    ..._isoBox('mdat'),
    if (!moovBeforeMdat) ..._isoBox('moov'),
  ];
}

List<int> _isoBox(String type, {int size = 8}) => <int>[
  (size >> 24) & 0xff,
  (size >> 16) & 0xff,
  (size >> 8) & 0xff,
  size & 0xff,
  ...ascii.encode(type),
  ...List<int>.filled(size - 8, 0),
];

MockClient _singleLineClient({
  required String mediaPath,
  required http.Response Function() mediaResponse,
}) {
  return MockClient((request) async {
    if (request.url.path == mediaPath) return mediaResponse();
    switch (request.url.path) {
      case '/vod/search.html':
        return _html('''
          <div class="item">
            <strong>测试番剧</strong>
            <a class="detail" href="/detail/probe.html">详情</a>
          </div>
        ''');
      case '/detail/probe.html':
        return _html('''
          <ul class="line"><li><a href="/play/probe.html">第1集</a></li></ul>
        ''');
      case '/play/probe.html':
        return _html('''
          <script>var player={"url":"https://cdn.example.com$mediaPath"};</script>
        ''');
    }
    return http.Response('not found', 404);
  });
}

http.Response _html(String body) => http.Response(
  body,
  200,
  headers: {'content-type': 'text/html; charset=utf-8'},
);

http.Response _json(String body) => http.Response(
  body,
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<PlaybackLine> _resolveSinglePlayableLine(
  String playableUrl, {
  required FutureOr<http.Response> Function(http.Request request) probe,
}) async {
  final client = MockClient((request) async {
    switch (request.url.path) {
      case '/vod/search.html':
        return _html('''
          <div class="item">
            <strong>测试番剧</strong>
            <a class="detail" href="/detail/metadata.html">详情</a>
          </div>
        ''');
      case '/detail/metadata.html':
        return _html('''
          <ul class="line"><li><a href="/play/metadata.html">第1集</a></li></ul>
        ''');
      case '/play/metadata.html':
        return _html('''
          <script>var player={"url":"$playableUrl"};</script>
        ''');
      default:
        return await probe(request);
    }
  });
  final lines = await RulePlaybackResolver(
    client: client,
  ).resolveRule(rule: _kazumiRule, subject: _animeSubject, episode: _episode);
  expect(lines, hasLength(1));
  return lines.single;
}

PlaybackLine _networkLine(
  String url, {
  String startupProfile = PlaybackStartupProfile.unknown,
  String catalogRuntime = '',
}) => PlaybackLine(
  id: 'probe-line',
  catalogRuntime: catalogRuntime,
  episodeId: 1,
  providerId: 'probe',
  providerName: 'Probe',
  title: 'Probe line',
  quality: '',
  format: '',
  url: url,
  startupProfile: startupProfile,
  available: true,
);

Uint8List _mp4TkhdSample({required int width, required int height}) {
  final bytes = Uint8List(104);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, 12, Endian.big);
  bytes.setRange(4, 8, ascii.encode('ftyp'));
  data.setUint32(12, 92, Endian.big);
  bytes.setRange(16, 20, ascii.encode('tkhd'));
  bytes[20] = 0;
  data.setUint32(96, width << 16, Endian.big);
  data.setUint32(100, height << 16, Endian.big);
  return bytes;
}

class _StreamingProbeClient extends http.BaseClient {
  String? probeRange;
  bool probeStreamCancelled = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path == '/segment-1.ts') {
      final response = _playableSegment();
      return http.StreamedResponse(
        Stream.value(response.bodyBytes),
        response.statusCode,
        headers: response.headers,
      );
    }
    if (path == '/stream.m3u8') {
      probeRange ??= request.headers['Range'];
      late final StreamController<List<int>> controller;
      controller = StreamController<List<int>>(
        onListen: () => controller.add(utf8.encode(_playableHlsManifest)),
        onCancel: () {
          probeStreamCancelled = true;
          return controller.close();
        },
      );
      return http.StreamedResponse(controller.stream, 200);
    }

    final body = switch (path) {
      '/vod/search.html' =>
        '''
        <div class="item">
          <strong>测试番剧</strong>
          <a class="detail" href="/detail/stream.html">详情</a>
        </div>
      ''',
      '/detail/stream.html' =>
        '''
        <ul class="line"><li><a href="/play/stream.html">第1集</a></li></ul>
      ''',
      '/play/stream.html' =>
        '''
        <script>var player={"url":"https://cdn.example.com/stream.m3u8"};</script>
      ''',
      _ => 'not found',
    };
    final statusCode = body == 'not found' ? 404 : 200;
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      statusCode,
      headers: {'content-type': 'text/html; charset=utf-8'},
    );
  }
}

class _SplitSignatureProbeClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final sample = _mp4ProbeSample();
    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(<List<int>>[
        sample.take(2).toList(growable: false),
        sample.skip(2).toList(growable: false),
      ]),
      206,
      headers: {'content-type': 'video/mp4'},
    );
  }
}

class _ChunkedPlaylistProbeClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path == '/chunked/segment-1.ts') {
      final response = _playableSegment();
      return http.StreamedResponse(
        Stream.value(response.bodyBytes),
        response.statusCode,
        headers: response.headers,
      );
    }
    final chunks = switch (request.url.path) {
      '/vod/search.html' => [
        '<div class="item"><strong>测试番剧</strong>',
        '<a class="detail" href="/detail/chunked.html">详情</a></div>',
      ],
      '/detail/chunked.html' => [
        '<ul class="line"><li>',
        '<a href="/play/chunked.html">第1集</a></li></ul>',
      ],
      '/play/chunked.html' => [
        '<script>var player={"url":"https://cdn.example.com/chunked/master.m3u8"',
        '};</script>',
      ],
      '/chunked/master.m3u8' => [
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,',
        'AVERAGE-BANDWIDTH=4000000,RESOLUTION=1920x1080\nvariant.m3u8\n',
      ],
      '/chunked/variant.m3u8' => [
        '#EXTM3U\n#EXTINF:10.0,\nsegment-1.ts\n',
        '#EXTINF:10.0,\nsegment-2.ts\n#EXT-X-ENDLIST\n',
      ],
      _ => const ['not found'],
    };
    final notFound = chunks.length == 1 && chunks.single == 'not found';
    final playlist = request.url.path.endsWith('.m3u8');
    return http.StreamedResponse(
      Stream<List<int>>.fromIterable(chunks.map(utf8.encode)),
      notFound ? 404 : 200,
      headers: {
        'content-type': playlist
            ? 'application/vnd.apple.mpegurl'
            : 'text/html; charset=utf-8',
      },
    );
  }
}

final _kazumiRule = RulePlugin(
  id: 'kazumi:test',
  name: 'KazumiTest',
  version: '1.0',
  source: RuleSourceKind.kazumi,
  contentType: RuleContentType.anime,
  engine: 'native',
  updatedAt: _date,
  qualityScore: 100,
  tags: ['native'],
  baseUrl: 'https://example.com/',
  searchUrl: 'https://example.com/vod/search.html?wd=@keyword',
  searchable: true,
  quickSearch: true,
  filterable: true,
  requestHeaders: const {
    'Cookie': 'session=user-value',
    'Authorization': 'Bearer user-value',
  },
  permissionManifest: const RulePermissionManifest(
    id: 'kazumi:test',
    name: 'KazumiTest',
    version: '1.0',
    engine: 'native',
    contentTypes: ['anime'],
    sourceRepository: 'test-fixture',
    contentHash: 'computed-at-runtime',
    signature: '',
    trustLevel: RuleTrustLevel.untrusted,
    pageDomains: ['example.com'],
    mediaDomains: [
      'cdn.example.com',
      'variants.example.net',
      'segments.example.org',
    ],
    javascript: false,
    webViewSniffing: false,
    cookiePolicy: RuleCookiePolicy.taskScoped,
    cleartextHttp: false,
    customReferer: true,
    customOrigin: false,
    customUserAgent: false,
    minimumCoreVersion: '1.0.0',
  ),
  kazumi: KazumiParserConfig(
    searchList: "//div[@class='item']",
    searchName: '//strong',
    searchResult: "//a[@class='detail']",
    chapterRoads: "//ul[@class='line']",
    chapterResult: '//li/a',
  ),
);

final _xbpqRule = RulePlugin(
  id: 'tvbox:test',
  name: 'XbpqTest',
  version: '1.0',
  source: RuleSourceKind.tvbox,
  contentType: RuleContentType.movie,
  engine: 'XBPQ',
  updatedAt: _date,
  qualityScore: 100,
  tags: ['XBPQ'],
  baseUrl: 'https://example.com/',
  searchUrl: 'https://example.com/search.html?wd={wd}',
  searchable: true,
  quickSearch: true,
  filterable: true,
  xbpq: XbpqParserConfig(
    searchArray: '<div class="module-item-pic">&&</div>',
    searchTitle: 'title="&&"',
    searchLink: 'href="&&"',
    playArray: '<div class="scroll-content">&&</div>',
    playList: '<a&&/a>',
    playTitle: '<span>&&</span>',
    playLink: 'href="&&"',
    jumpPlayLink: 'var player_*"url":"&&"',
  ),
);

final _captchaRule = RulePlugin(
  id: 'kazumi:captcha',
  name: 'Captcha',
  version: '1.0',
  source: RuleSourceKind.kazumi,
  contentType: RuleContentType.anime,
  engine: 'native',
  updatedAt: _date,
  qualityScore: 80,
  tags: ['native'],
  baseUrl: 'https://example.com/',
  searchUrl: 'https://example.com/search?wd=@keyword',
  searchable: true,
  quickSearch: true,
  filterable: true,
  requiresCaptcha: true,
  unsupportedReason: '该规则启用了验证码验证，需要 WebView 手动处理。',
);

final _animekoRule = RulePlugin(
  id: 'custom:animeko:test',
  name: 'AnimekoTest',
  version: '2',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'animeko-web-selector',
  updatedAt: _date,
  qualityScore: 80,
  tags: ['Animeko', 'CSS'],
  baseUrl: 'https://example.com/',
  searchUrl: 'https://example.com/search?wd={keyword}',
  searchable: true,
  quickSearch: true,
  filterable: false,
  animeko: AnimekoWebSelectorConfig(
    searchUrl: 'https://example.com/search?wd={keyword}',
    subjectFormatId: 'a',
    channelFormatId: 'index-grouped',
    defaultResolution: '1080P',
    subjectA: AnimekoSubjectAConfig(selectLists: '.result a'),
    channelFlattened: AnimekoChannelFlattenedConfig(
      selectEpisodeLists: '.playlist',
      selectEpisodesFromList: 'a',
      matchEpisodeSortFromName: r'第\s*(?<ep>\d+)',
    ),
    matchVideoUrl: r'url:\s*"(?<v>https?:\/\/.+\.(m3u8|mp4))"',
    cookies: 'quality=1080',
  ),
);

final _aikanbotRule = RulePlugin(
  id: 'custom:aikanbot:test',
  name: 'AikanbotTest',
  version: '1.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'aikanbot-api',
  updatedAt: _date,
  qualityScore: 100,
  tags: const ['web'],
  baseUrl: 'https://example.com',
  searchUrl: 'https://example.com/search?q={keyword}',
  searchable: true,
  quickSearch: true,
  filterable: false,
);

final _dbkuRule = RulePlugin(
  id: 'custom:dbku:test',
  name: 'DBKUTest',
  version: '1.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.movie,
  engine: 'XBPQ',
  updatedAt: _date,
  qualityScore: 88,
  tags: const ['movie'],
  baseUrl: 'https://example.com',
  searchUrl: 'https://example.com/vodsearch/-------------.html?wd={wd}',
  searchable: true,
  quickSearch: true,
  filterable: false,
  xbpq: const XbpqParserConfig(
    searchArray: '<li class="clearfix">&&</li>',
    searchTitle: '">&&</a>',
    searchLink: 'href="&&"',
    playArray: '<ul class="myui-content__list&&</ul>',
    playList: '<li&&</li>',
    playTitle: '">&&</a>',
    playLink: 'href="&&"',
  ),
);

final _nivodRule = RulePlugin(
  id: 'custom:nivod:test',
  name: 'NivodTest',
  version: '1.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.movie,
  engine: 'XBPQ',
  updatedAt: _date,
  qualityScore: 87,
  tags: const ['movie'],
  baseUrl: 'https://example.com',
  searchUrl: 'https://example.com/s/-------------/?wd={wd}',
  searchable: true,
  quickSearch: true,
  filterable: false,
  xbpq: const XbpqParserConfig(
    searchArray: 'class="module-card-item-title">&&</div>',
    searchTitle: '<strong>&&</strong>',
    searchLink: 'href="&&"',
    playArray: '<div class="module-play-list-content&&</div>',
    playList: '<a&&</a>',
    playTitle: '><span>&&</span>',
    playLink: 'href="&&"',
  ),
);

final _soraniRule = RulePlugin(
  id: 'custom:sorani:test',
  name: 'SoraniTest',
  version: '1.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'sorani-api',
  updatedAt: _date,
  qualityScore: 90,
  tags: const ['web'],
  baseUrl: 'https://example.com',
  searchUrl: 'https://www.sorani.net/',
  searchable: true,
  quickSearch: true,
  filterable: false,
  rawConfig: const {'lineCode': 'anime_jp_m3u8'},
);

final _animekoJsonRule = RulePlugin(
  id: 'custom:animeko:json',
  name: 'AnimekoJsonTest',
  version: '2',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'animeko-web-selector',
  updatedAt: _date,
  qualityScore: 80,
  tags: ['Animeko', 'JSON'],
  baseUrl: 'https://example.com/',
  searchUrl: 'https://example.com/api/videos/search?q={keyword}',
  searchable: true,
  quickSearch: true,
  filterable: false,
  animeko: AnimekoWebSelectorConfig(
    searchUrl: 'https://example.com/api/videos/search?q={keyword}',
    rawBaseUrl: 'https://example.com/video/',
    subjectFormatId: 'json-path-indexed',
    channelFormatId: 'index-grouped',
    defaultResolution: '1080P',
    subjectJsonPathIndexed: AnimekoSubjectJsonPathIndexedConfig(
      selectNames: r'$.data.videos[*].name',
      selectLinks: r'$.data.videos[*].slug',
    ),
    channelFlattened: AnimekoChannelFlattenedConfig(
      selectEpisodeLists: '.playlist',
      selectEpisodesFromList: 'a',
      matchEpisodeSortFromName: r'第\s*(?<ep>\d+)',
    ),
    matchVideoUrl: r'url:\s*"(?<v>https?:\/\/.+\.(m3u8|mp4))"',
  ),
);

const _animeSubject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全12集',
  categories: [AnimeCategory(name: '动画')],
  tags: [AnimeTag(name: '番剧')],
  totalEpisodes: 12,
);

const _equivalentTitleSubject = AnimeSubject(
  id: 3,
  title: 'Test Anime',
  originalTitle: 'test-anime',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: 'English',
  region: 'US',
  status: '12 episodes',
  categories: [AnimeCategory(name: 'Animation')],
  tags: [AnimeTag(name: 'Anime')],
  totalEpisodes: 12,
);

const _movieSubject = AnimeSubject(
  id: 2,
  title: '测试电影',
  originalTitle: 'Test Movie',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'Movie',
  language: '中文',
  region: '中国',
  status: '电影',
  categories: [AnimeCategory(name: '电影')],
  tags: [AnimeTag(name: '电影')],
  totalEpisodes: 1,
  source: 'wikidata',
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '第一集',
);

const _episode2 = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '第二集',
);

const _movieEpisode = AnimeEpisode(
  id: 201,
  subjectId: 2,
  number: 1,
  title: '正片',
  airdate: '2026-01-01',
  duration: '120:00',
  description: '正片',
);

final _date = DateTime(2026, 5, 5);

class _PageContractClient extends http.BaseClient {
  _PageContractClient(this.delegate);

  final http.Client delegate;
  int closeCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      delegate.send(request);

  @override
  void close() {
    closeCalls++;
    delegate.close();
  }
}
