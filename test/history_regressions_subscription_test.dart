import 'dart:async';
import 'dart:convert';

import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:anime/src/sources/source_rule_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final (status, size) in <(Object, int)>[
    (503, 2),
    (401, 2),
    (403, 2),
    (408, 2),
    (429, 2),
    (503, 6),
    (404, 6),
    (410, 6),
    ('timeout', 6),
    ('disconnect', 6),
    ('malformed', 6),
    ('mirror missing', 6),
  ]) {
    test(
      'Kazumi refresh with $status on one of $size entries survives reload',
      () async {
        final gone = status == 404 || status == 410;
        final url = status == 'mirror missing'
            ? 'https://raw.githubusercontent.com/fixture/sub/main/index.json'
            : 'https://rules.example/sub/index.json';
        var broken = false;
        var mirrorCalls = 0;
        final names = List.generate(size, (i) => 'Fixture$i');
        final client = MockClient((request) async {
          final file = request.url.pathSegments.last;
          if (file == 'index.json') {
            return _json([
              for (final name in names)
                {'name': name, 'version': '1.0', 'lastUpdate': 1784000000},
            ]);
          }
          if (broken && file == 'Fixture0.json') {
            if (status == 'timeout') throw TimeoutException('fixture');
            if (status == 'disconnect') throw http.ClientException('fixture');
            if (status == 'malformed') return _json({'error': 'incomplete'});
            if (status == 'mirror missing') {
              if (request.url.host == Uri.parse(url).host) {
                return http.Response('', 503);
              }
              mirrorCalls++;
              return http.Response('', 404);
            }
            return http.Response('', status as int);
          }
          final name = file.split('.').first;
          return _json({
            'name': name,
            'type': 'anime',
            'baseURL': 'https://$name.example',
            'searchURL': 'https://$name.example/search?q=@keyword',
            'searchList': '//li',
            'searchName': './a/text()',
            'searchResult': './a/@href',
            'chapterRoads': '//ul',
            'chapterResult': './li/a/@href',
          });
        });
        addTearDown(client.close);
        final storage = _Storage();
        final importer = RuleImporter(client: client);
        final controller = SourceController(
          importer: importer,
          storage: storage,
          catalogRepository: const _EmptyCatalog(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: null, contextVersion: 1);
        final bundle = await importer.importFromUrl(url);
        await controller.importSelectedRulePlugins(
          repositoryName: bundle.name,
          rules: bundle.rules,
          sourceUrl: url,
          enable: true,
        );
        Set<String> installed() => controller.snapshot.rulePlugins.customRules
            .map((r) => r.name)
            .toSet();
        expect(installed(), names.toSet());
        final disabledId = bundle.rules.last.id;
        await controller.setInstalledRulePluginsEnabled([disabledId], false);
        expect(
          controller.snapshot.rulePlugins.enabledIds,
          isNot(contains(disabledId)),
        );
        final before = jsonEncode(storage.values);
        broken = true;
        if (status == 503 && size == 6) {
          final preview = await importer.importFromUrl(url);
          expect(preview.isComplete, isFalse);
          Future<void> subscribe(SourceController target) async {
            await target.importSelectedRulePlugins(
              repositoryName: preview.name,
              rules: preview.rules,
              sourceUrl: preview.sourceUrl,
              enable: true,
              isComplete: preview.isComplete,
            );
          }

          final first = SourceController(
            importer: importer,
            storage: _Storage(),
            catalogRepository: const _EmptyCatalog(),
            sourceRuleBridge: const SourceRuleBridge(),
            publishSnapshot: (_) {},
          );
          addTearDown(first.dispose);
          await first.loadForAccount(accountId: null, contextVersion: 1);
          await subscribe(first);
          expect(first.snapshot.rulePlugins.customRules, hasLength(size - 1));
          await expectLater(subscribe(controller), throwsFormatException);
          expect(jsonEncode(storage.values), before);
        }
        final result = await controller.refreshRuleRepositories();
        await controller.loadForAccount(accountId: null, contextVersion: 2);
        if (status == 'mirror missing') expect(mirrorCalls, greaterThan(0));
        expect(installed(), gone ? names.skip(1).toSet() : names.toSet());
        expect(result.failedCount, gone ? 0 : 1);
        if (!gone) expect(jsonEncode(storage.values), before);
        broken = false;
        expect((await controller.refreshRuleRepositories()).refreshedCount, 1);
        expect(installed(), names.toSet());
        expect(
          controller.snapshot.rulePlugins.enabledIds,
          isNot(contains(disabledId)),
        );
      },
    );
  }
}

http.Response _json(Object payload) => http.Response(
  jsonEncode(payload),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

final class _Storage implements BatchStore {
  final values = <String, Object?>{};
  @override
  Object? get(String key) => values[key];
  @override
  Future<void> putAll(Map<String, Object?> entries) async =>
      values.addAll(entries);
}

final class _EmptyCatalog extends SourceCatalogRepository {
  const _EmptyCatalog();
  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}
