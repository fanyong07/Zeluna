import 'dart:async';
import 'dart:convert';

import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'header timeout aborts the individual request on a shared transport',
    () async {
      var aborted = false;
      final importer = RuleImporter(
        timeout: const Duration(milliseconds: 30),
        client: _StreamClient((request) async {
          if (request case http.Abortable(:final abortTrigger?)) {
            abortTrigger.then((_) => aborted = true);
          }
          return Completer<http.StreamedResponse>().future;
        }),
      );
      await expectLater(
        importer.importFromUrl('https://example.com/rules.json'),
        throwsA(isA<TimeoutException>()),
      );
      expect(aborted, isTrue);
    },
  );

  test(
    'timed-out import cancels the outstanding response subscription',
    () async {
      final body = StreamController<List<int>>();
      addTearDown(() => body.close());
      final importer = RuleImporter(
        timeout: const Duration(milliseconds: 30),
        client: _StreamClient((_) async {
          body.add(utf8.encode('{"rules":['));
          return http.StreamedResponse(body.stream, 200);
        }),
      );
      await expectLater(
        importer.importFromUrl('https://example.com/rules.json'),
        throwsA(isA<TimeoutException>()),
      );
      expect(body.hasListener, isFalse);
    },
  );

  test(
    'raw URL importer does not prefilter file names or cloud-drive hosts',
    () async {
      var requestCount = 0;
      final importer = RuleImporter(
        client: MockClient((_) async {
          requestCount++;
          return http.Response.bytes(
            utf8.encode(_safeRuleJson),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      for (final extension in const ['jar', 'js', 'py', 'apk', 'zip']) {
        final bundle = await importer.importFromUrl(
          'https://raw.githubusercontent.com/example/rules/main/file.$extension?raw=1',
        );
        expect(bundle.rules, hasLength(1));
      }
      final cloudBundle = await importer.importFromUrl(
        'https://pan.quark.cn/s/example',
      );
      expect(cloudBundle.rules, hasLength(1));

      expect(requestCount, 6);
    },
  );

  test('raw URL importer accepts a small UTF-8 JSON rule', () async {
    final importer = RuleImporter(
      client: MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.headers['Accept'], contains('application/json'));
        return http.Response(
          _safeRuleJson,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final bundle = await importer.importFromUrl(
      'https://raw.githubusercontent.com/example/rules/main/safe.json',
    );

    expect(bundle.rules, hasLength(1));
    expect(bundle.rules.single.name, '安全测试源');
  });

  test('rule import redirects cannot escape to a private address', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      return http.Response(
        '',
        302,
        headers: {'location': 'http://169.254.169.254/latest/meta-data'},
      );
    });
    final importer = RuleImporter(client: client);
    addTearDown(client.close);

    await expectLater(
      importer.importFromUrl('https://rules.example/start.json'),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('Private or special-purpose'),
        ),
      ),
    );
    expect(requests, 1);
  });

  test(
    'declared content length is rejected before reading response body',
    () async {
      var bodyListened = false;
      final importer = RuleImporter(
        maxFileBytes: 64,
        client: _StreamClient((_) async {
          final stream = Stream<List<int>>.multi((controller) {
            bodyListened = true;
            controller.add(utf8.encode(_safeRuleJson));
            controller.close();
          });
          return http.StreamedResponse(
            stream,
            200,
            headers: {
              'content-type': 'application/json',
              'content-length': '65',
            },
          );
        }),
      );

      await expectLater(
        importer.importFromUrl('https://example.com/rules.json'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('64 B'),
          ),
        ),
      );
      expect(bodyListened, isFalse);
    },
  );

  test(
    'streamed response is stopped when actual body exceeds the limit',
    () async {
      var deliveredChunks = 0;
      final importer = RuleImporter(
        maxFileBytes: 64,
        client: _StreamClient((_) async {
          final stream = Stream<List<int>>.multi((controller) {
            for (final chunk in [
              List<int>.filled(40, 0x20),
              List<int>.filled(30, 0x20),
              List<int>.filled(30, 0x20),
            ]) {
              deliveredChunks++;
              controller.add(chunk);
            }
            controller.close();
          });
          return http.StreamedResponse(
            stream,
            200,
            headers: {'content-type': 'text/plain'},
          );
        }),
      );

      await expectLater(
        importer.importFromUrl('https://example.com/rules.txt'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('64 B'),
          ),
        ),
      );
      expect(deliveredChunks, greaterThanOrEqualTo(2));
    },
  );

  test(
    'raw URL importer rejects binary MIME types and binary text bodies',
    () async {
      final binaryMimeImporter = RuleImporter(
        client: MockClient(
          (_) async => http.Response(
            'binary',
            200,
            headers: {
              'content-type': 'application/vnd.android.package-archive',
            },
          ),
        ),
      );
      await expectLater(
        binaryMimeImporter.importFromUrl('https://example.com/rules.json'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('内容类型'),
          ),
        ),
      );

      final binaryBodyImporter = RuleImporter(
        client: MockClient(
          (_) async => http.Response.bytes(
            [0x7b, 0x00, 0x7d],
            200,
            headers: {'content-type': 'text/plain'},
          ),
        ),
      );
      await expectLater(
        binaryBodyImporter.importFromUrl('https://example.com/rules.txt'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('二进制'),
          ),
        ),
      );
    },
  );

  test('rule importer preserves download protocols in raw config', () {
    const importer = RuleImporter();
    for (final link in const [
      'magnet:?xt=urn:btih:example',
      'ed2k://|file|example.mp4|123|hash|/',
      'thunder://example',
    ]) {
      final bundle = importer.importFromText(_ruleWithExtraLink(link));
      expect(
        (bundle.rules.single.rawConfig['resourceLinks'] as List).single,
        link,
      );
    }
  });

  test('rule importer preserves common cloud-drive share indexes', () {
    const importer = RuleImporter();
    for (final link in const [
      'https://www.alipan.com/s/example',
      'https://www.aliyundrive.com/s/example',
      'https://pan.quark.cn/s/example',
      'https://pan.baidu.com/s/example',
      'https://mypikpak.com/s/example',
    ]) {
      final bundle = importer.importFromText(_ruleWithExtraLink(link));
      expect(
        (bundle.rules.single.rawConfig['resourceLinks'] as List).single,
        link,
      );
    }
  });

  test('rule importer keeps multi-repository root aliases', () {
    const importer = RuleImporter();
    for (final key in const ['repositories', 'storeHouse', 'docks']) {
      final bundle = importer.importFromText(
        jsonEncode({
          key: [
            {'name': '递归仓库', 'url': 'https://example.com/store.json'},
          ],
        }),
      );
      expect(bundle.rules.single.engine, 'repository-link');
    }
  });

  test('rule importer accepts common lax TVBox JSON syntax', () {
    const importer = RuleImporter();
    final bundle = importer.importFromText('''
      \uFEFF// repository note
      {
        /* TVBox clients commonly allow comments and trailing commas. */
        "sites": [
          {
            "key": "json-api",
            "name": "TVBox
API",
            "type": 1,
            "api": "https://example.com/api.php/provide/vod/",
          },
        ],
      }
    ''');

    expect(bundle.rules, hasLength(3));
    expect(bundle.rules.first.engine, 'tvbox-json-api');
    expect(bundle.rules.first.baseUrl, contains('https://example.com/'));
  });

  test('githubRawMirrorUris maps raw.githubusercontent.com paths to jsDelivr', () {
    expect(
      RuleImporter.githubRawMirrorUris(
        Uri.parse(
          'https://raw.githubusercontent.com/hafrey1/LunaTV-config/main/jin18.json',
        ),
      ).map((u) => u.toString()).toList(),
      const [
        'https://fastly.jsdelivr.net/gh/hafrey1/LunaTV-config@main/jin18.json',
        'https://gcore.jsdelivr.net/gh/hafrey1/LunaTV-config@main/jin18.json',
        'https://cdn.jsdelivr.net/gh/hafrey1/LunaTV-config@main/jin18.json',
      ],
    );
    expect(
      RuleImporter.githubRawMirrorUris(
        Uri.parse(
          'https://raw.githubusercontent.com/MajoSissi/animeko-source/refs/heads/main/dist/online.json',
        ),
      ).first.toString(),
      'https://fastly.jsdelivr.net/gh/MajoSissi/animeko-source@main/dist/online.json',
    );
    expect(
      RuleImporter.githubRawMirrorUris(
        Uri.parse('https://sub.creamycake.org/v1/css1.json'),
      ),
      isEmpty,
    );
  });

  test(
    'raw.githubusercontent.com falls back to jsDelivr mirror on DNS/network error and keeps canonical sourceUrl',
    () async {
      final requestedUrls = <String>[];
      final importer = RuleImporter(
        client: MockClient((request) async {
          requestedUrls.add(request.url.toString());
          if (request.url.host == 'raw.githubusercontent.com') {
            throw const NetworkSecurityException(
              'DNS resolved to a private or special-purpose address.',
            );
          }
          if (request.url.host == 'fastly.jsdelivr.net') {
            throw TimeoutException('edge timeout');
          }
          return http.Response.bytes(
            utf8.encode(_safeRuleJson),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      const canonicalUrl =
          'https://raw.githubusercontent.com/example/rules/main/safe.json';
      final bundle = await importer.importFromUrl(canonicalUrl);

      expect(bundle.sourceUrl, canonicalUrl);
      expect(bundle.rules, hasLength(1));
      expect(bundle.rules.single.name, '安全测试源');
      expect(requestedUrls, const [
        canonicalUrl,
        'https://fastly.jsdelivr.net/gh/example/rules@main/safe.json',
        'https://gcore.jsdelivr.net/gh/example/rules@main/safe.json',
      ]);
    },
  );

  test(
    'Kazumi index fallback loads sibling rules from jsDelivr while preserving canonical sourceUrl',
    () async {
      final requestedHosts = <String>[];
      final importer = RuleImporter(
        client: MockClient((request) async {
          requestedHosts.add(request.url.host);
          if (request.url.host == 'raw.githubusercontent.com') {
            throw const NetworkSecurityException(
              'DNS resolved to a private or special-purpose address.',
            );
          }
          if (request.url.path.endsWith('/index.json')) {
            return http.Response(
              jsonEncode([
                {'name': 'sample', 'version': '1.0', 'lastUpdate': 1700000000},
              ]),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (request.url.host == 'fastly.jsdelivr.net' &&
              request.url.path.endsWith('/sample.json')) {
            throw http.ClientException('transient TLS EOF');
          }
          return http.Response(
            jsonEncode({
              'name': 'sample',
              'version': '1.0',
              'baseURL': 'https://anime.example/',
              'searchURL': 'https://anime.example/search?wd=@keyword',
              'searchList': '//li',
              'searchName': '//a',
              'searchResult': '//a/@href',
              'chapterRoads': '//ul',
              'chapterResult': '//li/a',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      const canonicalIndex =
          'https://raw.githubusercontent.com/Predidit/KazumiRules/main/index.json';
      final bundle = await importer.importFromUrl(canonicalIndex);

      expect(bundle.sourceUrl, canonicalIndex);
      expect(bundle.rules, hasLength(1));
      expect(bundle.rules.single.id, 'kazumi:sample');
      expect(requestedHosts, const [
        'raw.githubusercontent.com',
        'fastly.jsdelivr.net',
        'fastly.jsdelivr.net',
        'gcore.jsdelivr.net',
      ]);
    },
  );

  test(
    'exhausted DNS security errors report friendly Chinese guidance',
    () async {
      final importer = RuleImporter(
        client: MockClient((_) async {
          throw const NetworkSecurityException(
            'DNS resolved to a private or special-purpose address.',
          );
        }),
      );

      await expectLater(
        importer.importFromUrl('https://sub.creamycake.org/v1/css1.json'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('DNS'),
          ),
        ),
      );
    },
  );
}

String _ruleWithExtraLink(String link) => jsonEncode({
  'name': '不安全规则',
  'baseUrl': 'https://example.com',
  'searchUrl': 'https://example.com/search?q=@keyword',
  'chapterRoads': '//ul',
  'chapterResult': '//a',
  'resourceLinks': [link],
});

const _safeRuleJson = '''
{
  "name": "安全测试仓库",
  "rules": [
    {
      "id": "safe-test",
      "name": "安全测试源",
      "engine": "native",
      "baseUrl": "https://example.com",
      "searchUrl": "https://example.com/search?q=@keyword",
      "chapterRoads": "//ul",
      "chapterResult": "//a"
    }
  ]
}
''';

class _StreamClient extends http.BaseClient {
  _StreamClient(this.handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return handler(request);
  }
}
