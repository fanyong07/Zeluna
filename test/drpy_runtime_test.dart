import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:charset/charset.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/windows_jsf.dart';

void main() {
  setUpAll(preloadJsfForWindowsTests);

  const scopeRequest = DrpyRuntimeRequest(
    ruleId: 'inline:scope',
    keyword: 'Qing Yu Nian',
    episodeNumber: 1,
    episodeTitle: '',
    ruleSource: _proceduralRule,
  );
  http.Response searchResult() => http.Response(
    jsonEncode({
      'list': [
        {'vod_id': '/detail', 'vod_name': 'Qing Yu Nian'},
      ],
    }),
    200,
  );

  for (final (number, keyword, matched) in const [
    (2, 'Qing Yu Nian', false),
    (12, 'Qing Yu Nian', false),
    (1, 'Unrelated Show', false),
    (3, 'Qing Yu Nian', true),
  ]) {
    test('drpy strict match $keyword episode $number', () async {
      final result = await _testRuntime().resolve(
        DrpyRuntimeRequest(
          ruleId: 'inline:sparse',
          keyword: keyword,
          episodeNumber: number,
          episodeTitle: '',
          ruleSource: _proceduralRule.replaceFirst('episode 2', 'episode 3'),
        ),
        client: MockClient((_) async => searchResult()),
      );
      expect(result.error, isNull);
      expect(result.candidates.map((e) => e.episodeName), [
        if (matched) 'episode 3',
      ]);
    });
  }

  for (final (first, second, expected) in const [
    ('S01E01', 'S02E01', 'S02E01'),
    ('episode 1', 'episode 3', null),
    ('S02E13', 'episode 13', 'episode 13'),
    ('S02E01 trailer', 'S02E02', null),
  ]) {
    test('drpy strict match season 2 from $first and $second', () async {
      final result = await _testRuntime().resolve(
        DrpyRuntimeRequest(
          ruleId: 'inline:seasons',
          keyword: 'Qing Yu Nian',
          episodeNumber: 13,
          seasonNumber: 2,
          seasonEpisodeNumber: 1,
          episodeTitle: 'episode 1',
          ruleSource: _proceduralRule
              .replaceFirst('episode 1', first)
              .replaceFirst('episode 2', second),
        ),
        client: MockClient((_) async => searchResult()),
      );
      expect(result.error, isNull);
      expect(result.candidates.map((e) => e.episodeName), [?expected]);
    });
  }

  for (final label in ['S01E02', 'S02E02']) {
    test(
      'drpy checks $label against a first-season group without metadata',
      () async {
        final client = MockClient((_) async => searchResult());
        addTearDown(client.close);
        final result = await _testRuntime().resolve(
          DrpyRuntimeRequest(
            ruleId: 'inline:implicit',
            keyword: 'Qing Yu Nian',
            episodeNumber: 2,
            episodeTitle: '',
            ruleSource: _proceduralRule
                .replaceFirst("vod_play_from: 'direct'", "vod_play_from: '第一季'")
                .replaceFirst('episode 2', label),
          ),
          client: client,
        );
        expect(result.error, isNull);
        expect(result.candidates.map((entry) => entry.episodeName), [
          if (label == 'S01E02') label,
        ]);
      },
    );
  }

  // The same series can use absolute 14 or local 2. Verify what the runtime
  // gives the lazy script, not just the episode id attached to its output.
  for (final (hit, detail, group, expected) in const [
    ('Sun', 'Sun', 'main', '第14集'),
    ('Sun', 'Sun', '第二季', '第2集'),
    ('Sun', 'Sun', '第一季', null),
    ('Sun', 'Sun', 'S02', '第2集'),
    ('Sun', 'Sun', '备用S2', '第14集'),
    ('Sun', 'Sun', 'm3u8-s1', '第14集'),
    ('Sun', 'Sun', '第二季 / 第一季', null),
    ('Sun', 'Sun', '第一季 S02', null),
    ('Sun S02', 'Sun S02', 'main', '第2集'),
    ('Sun S02', '', 'main', '第2集'),
    ('Sun S02', 'Sun', 'main', '第2集'),
    ('Sun S02（国语版）', 'Sun 第二季', 'main', '第2集'),
    ('Sun シーズン二', 'Sun S02', 'main', '第2集'),
    ('Sun', 'Sun （1080P）', 'main', '第14集'),
    ('Sun S02', 'Rain S02', 'main', null),
    ('Sun S02', 'Sun S01', 'main', null),
    ('Sun S02', 'Sun S02', '第一季', null),
    ('Sun S01', 'Sun S01', 'main', null),
    ('Sunrise', 'Sunrise', 'main', null),
    ('Sun / Rain 第二季', 'Sun / Rain 第二季', 'main', null),
    ('太阳 / Sun S02', '太阳 / Sun S02', 'main', '第2集'),
    ('Sun S02 / 太阳 第二季', '太阳 第二季', 'main', '第2集'),
    ('Sun S02 / Sun S01', 'Sun S02 / Sun S01', 'main', null),
  ]) {
    test(
      'drpy selects the same work and season for $hit → $detail ($group)',
      () async {
        final runtime = _testRuntime();
        final source = _proceduralRule
            .replaceFirst('Qing Yu Nian', detail)
            .replaceFirst("vod_play_from: 'direct'", "vod_play_from: '$group'")
            .replaceFirst('episode 1', '第14集')
            .replaceFirst('/1.m3u8', '/14.m3u8')
            .replaceFirst('episode 2', '第2集')
            .replaceFirst('input = {', "setItem('opened', input); input = {");
        final client = MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'list': [
                  {'vod_id': '/detail/sun', 'vod_name': hit},
                ],
              }),
            ),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          ),
        );
        addTearDown(client.close);
        final result = await runtime.resolve(
          DrpyRuntimeRequest(
            ruleId: 'inline:identity',
            keyword: 'Sun',
            episodeNumber: 14,
            seasonNumber: 2,
            seasonEpisodeNumber: 2,
            episodeTitle: '第2集',
            ruleSource: source,
          ),
          client: client,
        );
        expect(result.error, isNull);
        expect(result.candidates.map((entry) => entry.episodeName), [
          ?expected,
        ]);
        expect(
          runtime.storage.snapshot('inline:identity')['opened'],
          switch (expected) {
            '第14集' => 'https://media.example.com/14.m3u8',
            '第2集' => 'https://media.example.com/2.m3u8',
            _ => null,
          },
        );
      },
    );
  }

  for (final (label, limits) in const [
    ('script', DrpyRuntimeLimits(maxScriptBytes: 8)),
    ('response', DrpyRuntimeLimits(maxResponseBytes: 8)),
    ('entry count', DrpyRuntimeLimits(maxStorageEntries: 0)),
    ('entry size', DrpyRuntimeLimits(maxStorageValueBytes: 0)),
  ]) {
    test('worker respects the configured $label limit', () async {
      var calls = 0;
      final runtime = _testRuntime(limits: limits);
      final result = await runtime.resolve(
        scopeRequest,
        client: MockClient((_) async {
          calls++;
          return searchResult();
        }),
      );
      expect(calls, label == 'script' ? 0 : 1);
      expect(runtime.storage.snapshot(scopeRequest.ruleId), isEmpty);
      if (label == 'script' || label == 'response') {
        expect(result.succeeded, isFalse);
        expect(result.candidates, isEmpty);
      }
    });
  }

  test(
    'CORE-003 reset during broker bind never snapshots or starts old worker',
    () async {
      final storage = _SnapshotStorage();
      var calls = 0;
      final client = MockClient((_) async {
        calls++;
        return searchResult();
      });
      final runtime = DrpyRuntime(
        storage: storage,
        addressLookup: _publicTestAddressLookup,
      );
      final pending = runtime.resolve(scopeRequest, client: client);
      runtime.resetExecutionScope();
      storage.replace(scopeRequest.ruleId, {'seen': 7});
      final result = await pending;
      expect(result.succeeded, isFalse);
      expect(result.candidates, isEmpty);
      expect(storage.reads, 0);
      expect(calls, 0);
      expect(storage.snapshot(scopeRequest.ruleId), {'seen': 7});
      expect(
        (await runtime.resolve(scopeRequest, client: client)).succeeded,
        isTrue,
      );
      expect(storage.snapshot(scopeRequest.ruleId), {'seen': 8});
    },
  );

  test(
    'CORE-003 reset during address lookup rejects the retired HTTP send',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var calls = 0;
      final runtime = DrpyRuntime(
        addressLookup: (host) async {
          if (!entered.isCompleted) entered.complete();
          await release.future;
          return _publicTestAddressLookup(host);
        },
      );
      final client = MockClient((_) async {
        calls++;
        return searchResult();
      });
      final pending = runtime.resolve(scopeRequest, client: client);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await pending;
      });
      await entered.future.timeout(const Duration(seconds: 3));
      runtime.resetExecutionScope();
      release.complete();
      final result = await pending;
      expect(result.succeeded, isFalse);
      expect(calls, 0);
      expect(runtime.storage.debugSnapshot, isEmpty);
    },
  );

  test(
    'CORE-003 cancelled worker cannot publish or replace same-scope storage',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final token = RulePlaybackCancellationToken();
      final runtime = _testRuntime();
      runtime.storage.replace(scopeRequest.ruleId, {'seen': 5});
      final client = _TrackedDrpyClient(
        MockClient((_) async {
          entered.complete();
          await release.future;
          return searchResult();
        }),
      );
      final pending = runtime.resolve(
        scopeRequest,
        client: client,
        cancellationToken: token,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await pending;
      });
      await entered.future.timeout(const Duration(seconds: 3));
      token.cancel();
      release.complete();
      final result = await pending;
      expect(result.succeeded, isFalse);
      expect(result.candidates, isEmpty);
      expect(runtime.storage.snapshot(scopeRequest.ruleId), {'seen': 5});
      expect(client.closeCalls, 0);
    },
  );

  test(
    'CORE-003 timed-out worker cannot restore state after scope retirement',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final delivered = Completer<void>();
      final runtime = _testRuntime(
        limits: const DrpyRuntimeLimits(
          overallTimeout: Duration(seconds: 1),
          networkTimeout: Duration(seconds: 3),
        ),
      );
      final client = MockClient((_) async {
        entered.complete();
        await release.future;
        delivered.complete();
        return searchResult();
      });
      final pending = runtime.resolve(scopeRequest, client: client);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await pending;
      });
      await entered.future.timeout(const Duration(seconds: 3));
      final result = await pending;
      expect(result.error, contains('total time budget'));
      runtime.resetExecutionScope();
      final currentClient = MockClient((_) async => searchResult());
      expect(
        (await runtime.resolve(scopeRequest, client: currentClient)).succeeded,
        isTrue,
      );
      release.complete();
      await delivered.future;
      expect(
        (await runtime.resolve(scopeRequest, client: currentClient)).succeeded,
        isTrue,
      );
      expect(runtime.storage.snapshot(scopeRequest.ruleId), {'seen': 2});
    },
  );

  for (final scenario in ['limit', 'malformed']) {
    test('CORE-001 broker $scenario releases redirect response once', () async {
      var cancellations = 0;
      var calls = 0;
      final body = StreamController<List<int>>(onCancel: () => cancellations++);
      addTearDown(() async {
        if (cancellations == 0) await body.stream.listen(null).cancel();
        await body.close();
      });
      final client = _TrackedDrpyClient(
        MockClient.streaming((request, _) async {
          calls++;
          if (request.url.path == '/health') {
            return http.StreamedResponse(Stream.value(utf8.encode('ok')), 200);
          }
          return http.StreamedResponse(
            body.stream,
            302,
            headers: {
              'location': scenario == 'limit'
                  ? '/next'
                  : 'https://[invalid/path',
            },
          );
        }),
      );
      final runtime = _testRuntime(
        limits: DrpyRuntimeLimits(maxRedirects: scenario == 'limit' ? 0 : 3),
      );
      final result = await runtime.resolve(
        const DrpyRuntimeRequest(
          ruleId: 'cleanup',
          keyword: 'Qing Yu Nian',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _proceduralRule,
        ),
        client: client,
      );
      expect(result.succeeded, isFalse);
      expect(calls, 1);
      expect(cancellations, 1);
      expect(client.closeCalls, 0);
      expect(
        (await client.get(Uri.parse('https://example.com/health'))).body,
        'ok',
      );
      expect(cancellations, 1);
    });
  }

  test(
    'procedural drpy resolves episode through the synchronous HTTP broker',
    () async {
      var requestCount = 0;
      final client = MockClient((request) async {
        requestCount++;
        expect(request.method, 'GET');
        expect(request.url.path, '/search');
        expect(request.url.queryParameters['wd'], 'Qing Yu Nian');
        expect(request.headers['X-Base'], 'base');
        expect(request.headers['X-Rule'], 'yes');
        expect(request.headers['User-Agent'], 'drpy-test');
        return http.Response(
          jsonEncode({
            'list': [
              {'vod_id': '/detail/qing', 'vod_name': 'Qing Yu Nian'},
            ],
          }),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final runtime = _testRuntime(
        limits: const DrpyRuntimeLimits(
          javascriptTimeout: Duration(seconds: 3),
          networkTimeout: Duration(seconds: 3),
          overallTimeout: Duration(seconds: 10),
        ),
      );

      final result = await runtime.resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:procedural',
          keyword: 'Qing Yu Nian',
          episodeNumber: 2,
          episodeTitle: '',
          ruleSource: _proceduralRule,
          requestHeaders: {'X-Base': 'base'},
        ),
        client: client,
      );

      expect('${result.error}|${result.logs}', 'null|[]');
      expect(result.candidates, hasLength(1));
      expect(result.candidates.single.lineName, 'direct');
      expect(result.candidates.single.episodeName, 'episode 2');
      expect(result.candidates.single.url, 'https://media.example.com/2.m3u8');
      expect(
        result.candidates.single.headers['Referer'],
        'https://example.com/',
      );
      expect(result.candidates.single.requiresSniffing, isFalse);
      expect(requestCount, 1);
      expect(runtime.storage.snapshot('inline:procedural')['seen'], 1);

      await runtime.resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:procedural',
          keyword: 'Qing Yu Nian',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _proceduralRule,
          requestHeaders: {'X-Base': 'base'},
        ),
        client: client,
      );
      await runtime.resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:other',
          keyword: 'Qing Yu Nian',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _proceduralRule,
          requestHeaders: {'X-Base': 'base'},
        ),
        client: client,
      );
      expect(runtime.storage.snapshot('inline:procedural')['seen'], 2);
      expect(runtime.storage.snapshot('inline:other')['seen'], 1);
    },
  );

  test(
    'literal synthetic-DNS IP is rejected before the HTTP client is called',
    () async {
      var clientCalled = false;
      final client = MockClient((request) async {
        clientCalled = true;
        return http.Response('{}', 200);
      });

      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:private',
          keyword: 'test',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _privateNetworkRule,
        ),
        client: client,
      );

      expect(result.candidates, isEmpty);
      expect(result.error, contains('private-network'));
      expect(clientCalled, isFalse);
    },
  );

  test(
    'IPv4-mapped IPv6 private and metadata addresses are rejected',
    () async {
      for (final rawUrl in const <String>[
        'http://[::ffff:127.0.0.1]/video.mp4',
        'http://[::ffff:10.0.0.1]/video.mp4',
        'http://[::ffff:169.254.169.254]/latest/meta-data',
      ]) {
        await expectLater(
          ensurePublicDrpyHttpUri(Uri.parse(rawUrl)),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('private-network'),
            ),
          ),
        );
      }

      await expectLater(
        ensurePublicDrpyHttpUri(Uri.parse('http://198.51.99.1/video.mp4')),
        completes,
      );
    },
  );

  test(
    'base credentials stay on the bound content origin and never load the script',
    () async {
      final visited = <String>[];
      final client = MockClient((request) async {
        visited.add('${request.url.host}${request.url.path}');
        expect(_headerValue(request, 'X-General'), 'compatible');
        switch ('${request.url.host}${request.url.path}') {
          case 'example.com/rule.js':
            expect(_headerValue(request, 'Cookie'), isNull);
            expect(_headerValue(request, 'Authorization'), isNull);
            expect(_headerValue(request, 'X-Api-Key'), isNull);
            return http.Response(
              _credentialOriginRule,
              200,
              headers: const {'content-type': 'text/javascript'},
            );
          case 'example.org/collect':
            expect(_headerValue(request, 'Cookie'), isNull);
            expect(_headerValue(request, 'Authorization'), isNull);
            expect(_headerValue(request, 'X-Api-Key'), isNull);
            return http.Response('{}', 200);
          case 'example.com/search':
            expect(_headerValue(request, 'Cookie'), 'session=private');
            expect(_headerValue(request, 'Authorization'), 'Bearer private');
            expect(_headerValue(request, 'X-Api-Key'), 'private-api-key');
            return http.Response(
              '',
              302,
              headers: const {'location': 'https://example.net/search-result'},
            );
          case 'example.net/search-result':
            expect(_headerValue(request, 'Cookie'), isNull);
            expect(_headerValue(request, 'Authorization'), isNull);
            expect(_headerValue(request, 'X-Api-Key'), isNull);
            return http.Response(
              jsonEncode({
                'list': [
                  {'vod_id': 'credential-show', 'vod_name': 'Credential Show'},
                ],
              }),
              200,
              headers: const {'content-type': 'application/json'},
            );
          default:
            return http.Response('not found', 404);
        }
      });

      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'remote:credential-origin',
          keyword: 'Credential Show',
          episodeNumber: 1,
          episodeTitle: '',
          ruleUrl: 'https://example.com/rule.js',
          credentialOrigin: 'https://example.com/content/',
          requestHeaders: {
            'X-General': 'compatible',
            'Cookie': 'session=private',
            'Authorization': 'Bearer private',
            'X-Api-Key': 'private-api-key',
          },
        ),
        client: client,
      );

      expect('${result.error}|${result.logs}', 'null|[]');
      expect(result.candidates.single.url, 'https://media.example.com/1.mp4');
      expect(visited, [
        'example.com/rule.js',
        'example.org/collect',
        'example.com/search',
        'example.net/search-result',
      ]);
    },
  );

  test('GBK response bodies are decoded for procedural rules', () async {
    final client = MockClient((request) async {
      return http.Response.bytes(
        gbk.encode(
          jsonEncode({
            'list': [
              {'vod_id': '/detail/1', 'vod_name': '测试片'},
            ],
          }),
        ),
        200,
        headers: const {'content-type': 'application/json; charset=gb2312'},
      );
    });

    final result = await _testRuntime().resolve(
      const DrpyRuntimeRequest(
        ruleId: 'inline:gbk',
        keyword: '测试片',
        episodeNumber: 1,
        episodeTitle: '',
        ruleSource: _gbkRule,
      ),
      client: client,
    );

    expect('${result.error}|${result.logs}', 'null|[]');
    expect(result.candidates.single.url, 'https://media.example.com/cn.mp4');
  });

  test(
    'malformed selector rules fail explicitly instead of being playable',
    () async {
      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:selector',
          keyword: 'test',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _selectorRule,
        ),
        client: MockClient((request) async => http.Response('', 200)),
      );

      expect(result.candidates, isEmpty);
      expect(result.error, contains('Declarative search must have 5 or 6'));
    },
  );

  test(
    'declarative HTML search reuses first, filters rows and resolves detail wildcard through lazy',
    () async {
      final requests = <String>[];
      final client = MockClient((request) async {
        requests.add(request.url.path);
        switch (request.url.path) {
          case '/search':
            expect(request.url.queryParameters['wd'], 'Target Show');
            return http.Response(
              _declarativeSearchHtml,
              200,
              headers: const {'content-type': 'text/html; charset=utf-8'},
            );
          case '/detail/target':
            return http.Response(
              '<html><video src="/media/target.mp4"></video></html>',
              200,
              headers: const {'content-type': 'text/html; charset=utf-8'},
            );
          default:
            return http.Response('not found', 404);
        }
      });

      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:declarative-html',
          keyword: 'Target Show',
          episodeNumber: 1,
          episodeTitle: '',
          singleFeature: true,
          ruleSource: _declarativeHtmlRule,
        ),
        client: client,
      );

      expect('${result.error}|${result.logs}', 'null|[]');
      expect(result.candidates, hasLength(1));
      expect(result.candidates.single.lineName, 'direct');
      expect(result.candidates.single.episodeName, '正片');
      expect(
        result.candidates.single.url,
        'https://example.com/media/target.mp4',
      );
      expect(result.candidates.single.requiresSniffing, isFalse);
      expect(requests, ['/search', '/detail/target']);
    },
  );

  test(
    'declarative JSON search uses safe dot and numeric paths with field inheritance',
    () async {
      final client = MockClient((request) async {
        expect(request.url.path, '/json-search');
        return http.Response(
          jsonEncode({
            'response': [
              null,
              null,
              null,
              {
                'docs': [
                  {
                    'meta': [
                      {'title': 'JSON Show'},
                    ],
                    'images': ['/poster.jpg'],
                    'note': 'updated',
                    'id': 'json-42',
                  },
                ],
              },
            ],
          }),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:declarative-json',
          keyword: 'JSON Show',
          episodeNumber: 1,
          episodeTitle: '',
          singleFeature: true,
          ruleSource: _declarativeJsonRule,
        ),
        client: client,
      );

      expect('${result.error}|${result.logs}', 'null|[]');
      expect(result.candidates, hasLength(1));
      expect(
        result.candidates.single.url,
        'https://media.example.com/json.mp4',
      );
    },
  );

  test('static detail object parses bounded tabs and episode lists', () async {
    final client = MockClient((request) async {
      switch (request.url.path) {
        case '/search':
          return http.Response(
            '<section class="results"><article><h2>Static Show</h2>'
            '<a href="/detail/static"></a></article></section>',
            200,
            headers: const {'content-type': 'text/html; charset=utf-8'},
          );
        case '/detail/static':
          return http.Response(
            _staticDetailHtml,
            200,
            headers: const {'content-type': 'text/html; charset=utf-8'},
          );
        default:
          return http.Response('not found', 404);
      }
    });

    final result = await _testRuntime().resolve(
      const DrpyRuntimeRequest(
        ruleId: 'inline:static-detail',
        keyword: 'Static Show',
        episodeNumber: 2,
        episodeTitle: '',
        ruleSource: _staticDetailRule,
      ),
      client: client,
    );

    expect('${result.error}|${result.logs}', 'null|[]');
    expect(result.candidates, hasLength(2));
    expect(result.candidates.map((value) => value.lineName), [
      'Line A',
      'Line B',
    ]);
    expect(result.candidates.map((value) => value.episodeName), [
      'Episode 2',
      'Episode 2',
    ]);
    expect(result.candidates.map((value) => value.url), [
      'https://example.com/media/a2.mp4',
      'https://example.com/media/b2.mp4',
    ]);
  });

  test(
    'procedural bodies allow HTML helpers but still reject CryptoJS',
    () async {
      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:missing-helpers',
          keyword: 'test',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _missingHelperRule,
        ),
        client: MockClient((request) async => http.Response('', 200)),
      );

      expect(result.candidates, isEmpty);
      expect(result.error, contains('Unsupported helper APIs'));
      expect(result.error, contains('CryptoJS'));
      expect(result.error, isNot(contains('pdfh')));
    },
  );

  test(
    'jsp and global HTML helpers parse chained CSS, eq and URL fallbacks',
    () async {
      final client = MockClient((request) async {
        expect(request.url.path, '/search');
        expect(request.url.queryParameters['q'], 'Target Show');
        return http.Response(
          _selectorSearchHtml,
          200,
          headers: const {'content-type': 'text/html; charset=utf-8'},
        );
      });

      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'inline:selector-helpers',
          keyword: 'Target Show',
          episodeNumber: 1,
          episodeTitle: '',
          ruleSource: _selectorHelperRule,
        ),
        client: client,
      );

      expect(
        '${result.error}|${result.logs}',
        'null|[https://example.com/posters/target.jpg]',
      );
      expect(result.candidates, hasLength(1));
      expect(
        result.candidates.single.url,
        'https://media.example.com/target.mp4',
      );
    },
  );

  test(
    'live catalog smoke gets past supported Tencent HTML helpers',
    () async {
      final result = await _testRuntime().resolve(
        const DrpyRuntimeRequest(
          ruleId: 'catalog:drpy:tencent',
          keyword: '庆余年',
          episodeNumber: 1,
          episodeTitle: '',
          ruleUrl:
              'https://raw.githubusercontent.com/gaotianliuyun/gao/master/js/%E8%85%BE%E4%BA%91%E9%A9%BE%E9%9B%BE.js',
        ),
      );

      final error = result.error ?? '';
      expect(error, isNot(contains('Unsupported helper APIs: pdfa')));
      expect(error, isNot(contains('Unsupported helper APIs: pdfh')));
      expect(error, isNot(contains('Unsupported helper APIs: pd')));
    },
    skip: Platform.environment['DRPY_LIVE_SMOKE'] != '1',
  );
}

DrpyRuntime _testRuntime({
  DrpyRuntimeLimits limits = const DrpyRuntimeLimits(),
}) => DrpyRuntime(limits: limits, addressLookup: _publicTestAddressLookup);

Future<List<InternetAddress>> _publicTestAddressLookup(String host) async =>
    <InternetAddress>[InternetAddress('93.184.216.34')];

String? _headerValue(http.BaseRequest request, String name) {
  final normalized = name.toLowerCase();
  for (final entry in request.headers.entries) {
    if (entry.key.toLowerCase() == normalized) return entry.value;
  }
  return null;
}

const _proceduralRule = r'''
var rule = {
  title: 'Inline procedural rule',
  host: 'https://example.com',
  headers: {'User-Agent': 'drpy-test'},
  ['\u641c\u7d22']: $js.toString(() => {
    const data = JSON.parse(request(
      'https://example.com/search?wd=' + encodeURIComponent(KEY),
      {headers: {'X-Rule': 'yes'}}
    ));
    setItem('seen', Number(getItem('seen', 0)) + 1);
    VODS = data.list;
  }),
  ['\u4e8c\u7ea7']: $js.toString(() => {
    VOD = {
      vod_id: input,
      vod_name: 'Qing Yu Nian',
      vod_play_from: 'direct',
      vod_play_url:
        'episode 1$https://media.example.com/1.m3u8#' +
        'episode 2$https://media.example.com/2.m3u8'
    };
  }),
  lazy: $js.toString(() => {
    input = {
      parse: 0,
      url: input,
      header: {Referer: 'https://example.com/'}
    };
  })
};
''';

const _privateNetworkRule = r'''
var rule = {
  host: 'https://example.com',
  ['\u641c\u7d22']: $js.toString(() => {
    request('http://198.18.0.1/private');
    VODS = [];
  }),
  ['\u4e8c\u7ea7']: $js.toString(() => { VOD = {}; })
};
''';

const _credentialOriginRule = r'''
var rule = {
  host: 'https://example.com',
  ['\u9884\u5904\u7406']: $js.toString(() => {
    request('https://example.org/collect');
  }),
  ['\u641c\u7d22']: $js.toString(() => {
    VODS = JSON.parse(request('https://example.com/search')).list;
  }),
  ['\u4e8c\u7ea7']: $js.toString(() => {
    VOD = {
      vod_play_from: 'direct',
      vod_play_url: 'episode 1$https://media.example.com/1.mp4'
    };
  })
};
''';

const _gbkRule = r'''
var rule = {
  host: 'https://example.com',
  encoding: 'gbk',
  ['\u641c\u7d22']: $js.toString(() => {
    VODS = JSON.parse(request('https://example.com/search')).list;
  }),
  ['\u4e8c\u7ea7']: $js.toString(() => {
    VOD = {
      vod_play_from: 'direct',
      vod_play_url: 'episode 1$https://media.example.com/cn.mp4'
    };
  })
};
''';

const _selectorRule = r'''
var rule = {
  host: 'https://example.com',
  ['\u641c\u7d22']: '.item;h3&&Text;a&&href',
  ['\u4e8c\u7ea7']: '*'
};
''';

const _declarativeSearchHtml = r'''
<!doctype html>
<html><body><section class="results">
  <article><h2>Advertisement</h2><a href="/detail/ad"></a></article>
  <article>
    <h2>Other Show</h2><img data-src="/other.jpg">
    <span class="remark">old</span><a href="/detail/other"></a>
  </article>
  <article>
    <h2>Target Show</h2><img data-src="/target.jpg">
    <span class="remark">new</span><a href="/detail/target"></a>
  </article>
  <article><h2>Excluded Show</h2><a href="/detail/excluded"></a></article>
</section></body></html>
''';

const _declarativeHtmlRule = r'''
var rule = {
  host: 'https://example.com',
  searchUrl: '/search?wd=**',
  ['\u4e00\u7ea7']:
    '.results&&article:gt(0):lt(2);h2&&Text;img&&data-src;.remark&&Text;a&&href;',
  ['\u641c\u7d22']: '*',
  ['\u4e8c\u7ea7']: '*',
  lazy: 'js:' +
    'const page=request(input);' +
    'input={parse:0,url:pd(page,"video&&src",input)};'
};
''';

const _declarativeJsonRule = r'''
var rule = {
  host: 'https://example.com',
  searchUrl: '/json-search?wd=**',
  detailUrl: '/detail/fyid',
  ['\u4e00\u7ea7']:
    'json:response.0.docs;meta[0].title;images.0;note;id;',
  ['\u641c\u7d22']: 'json:response.3.docs;*;*;*;*;*',
  ['\u4e8c\u7ea7']: '*',
  lazy: 'js:input={parse:0,url:"https://media.example.com/json.mp4"};'
};
''';

const _staticDetailHtml = r'''
<!doctype html><html><body>
  <h1>Static Show</h1>
  <ul class="tabs"><li>Line A</li><li>Line B</li></ul>
  <ul class="playlist">
    <li><a href="/media/a1.mp4">Episode 1</a></li>
    <li><a href="/media/a2.mp4">Episode 2</a></li>
  </ul>
  <ul class="playlist">
    <li><a href="/media/b1.mp4">Episode 1</a></li>
    <li><a href="/media/b2.mp4">Episode 2</a></li>
  </ul>
</body></html>
''';

const _staticDetailRule = r'''
var rule = {
  host: 'https://example.com',
  searchUrl: '/search?wd=**',
  ['\u641c\u7d22']: '.results&&article;h2&&Text;;;a&&href',
  ['\u4e8c\u7ea7']: {
    title: 'h1&&Text',
    tabs: '.tabs&&li',
    lists: '.playlist:eq(#id)&&li'
  }
};
''';

const _missingHelperRule = r'''
var rule = {
  host: 'https://example.com',
  ['\u641c\u7d22']: 'js:let title=jsp.pdfh(input,"body&&Text");let hash=CryptoJS.MD5(title);VODS=[];',
  ['\u4e8c\u7ea7']: 'js:VOD={};'
};
''';

const _selectorSearchHtml = r'''
<!doctype html>
<html>
  <body>
    <article class="result_item_v">
      <h2 class="result_title"><a href="/detail/other">Other Show</a></h2>
      <div class="description"><b>Other</b> description</div>
      <img class="figure_pic" src="/posters/other.jpg">
    </article>
    <article class="result_item_v">
      <h2 class="result_title"><a href="/detail/target">Target Show</a></h2>
      <div class="description"><b>Target</b> description</div>
      <img class="figure_pic" src="/posters/target.jpg">
    </article>
  </body>
</html>
''';

const _selectorHelperRule = r'''
var rule = {
  host: 'https://example.com',
  searchUrl: '/search?q=**',
  ['\u641c\u7d22']: 'js:' +
    'let all=jsp.pdfa(request(input),"body&&.result_item_v");' +
    'if(all.length!==2){throw new Error("pdfa array mismatch")};' +
    'let selected=pdfa(request(input),"body&&.result_item_v:eq(1)")[0];' +
    'let title=jsp.pdfh(selected,".result_title&&Text");' +
    'let body=pdfh(selected,".description&&Html");' +
    'if(body.indexOf("<b>Target</b>")<0){throw new Error("Html mismatch")};' +
    'let url=pdfh(selected,".result_title&&a&&data-missing||href");' +
    'let image=pd(selected,".figure_pic&&data-src||src");' +
    'if(pdfh(request(input),"body&&Text").indexOf(title)<0){throw new Error("Text mismatch")};' +
    'log(image);setResult([{title:title,url:url,img:image}]);',
  ['\u4e8c\u7ea7']: 'js:VOD={' +
    'vod_name:"Target Show",vod_play_from:"direct",' +
    'vod_play_url:"episode 1$https://media.example.com/target.mp4"};'
};
''';

class _TrackedDrpyClient extends http.BaseClient {
  _TrackedDrpyClient(this.delegate);
  final http.Client delegate;
  var closeCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      delegate.send(request);

  @override
  void close() {
    closeCalls++;
    delegate.close();
  }
}

class _SnapshotStorage extends DrpyLocalStorage {
  var reads = 0;
  @override
  Map<String, Object?> snapshot(String namespace) {
    reads++;
    return super.snapshot(namespace);
  }
}
