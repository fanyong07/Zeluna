import 'dart:convert';

import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:anime/src/sources/source_rule_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _main = 'zeluna://managed/films';
const _other = 'zeluna://managed/first';

Future<bool> _approveCurrent(SourceController controller, String id) {
  final current = controller.snapshot.rulePlugins;
  final rule = controller.repositoryFor(current).byId(id)!;
  return controller.approveRulePluginPermissionsAndEnable(
    id,
    expectedDigest: rule.effectiveManifest.permissionDigest,
    expectedAccountContextVersion: controller.contextVersion,
  );
}

Map<String, dynamic> _rule(
  String id, {
  bool extra = false,
  bool animation = false,
}) {
  final address = 'https://$id.example.org/api.php/provide/vod/';
  final rule = RulePlugin(
    id: id,
    name: 'Station $id',
    source: RuleSourceKind.tvbox,
    contentType: animation ? RuleContentType.anime : RuleContentType.movie,
    version: '1',
    engine: 'tvbox-json-api',
    baseUrl: address,
    searchUrl: address,
    updatedAt: DateTime.utc(2026),
    qualityScore: 60,
    tags: const [],
    searchable: true,
    quickSearch: true,
    filterable: false,
    managedInternal: true,
    rawConfig: {if (extra) 'liveActionOnly': true},
  );
  return rule
      .copyWith(
        permissionManifest: rule.effectiveManifest.copyWith(
          sourceRepository: animation ? _other : _main,
          contentTypes: animation ? const ['anime'] : const ['movie', 'series'],
        ),
      )
      .toJson();
}

Map<String, dynamic> _payload({List<Object?>? extra, bool managed = true}) => {
  'version': 6,
  if (extra != null) 'liveActionVersion': 7,
  'subscriptions': [
    {
      'sourceUrl': _other,
      'name': 'First',
      'managedInternal': true,
      'rules': [_rule('a', animation: true), _rule('b', animation: true)],
      if (extra != null) 'liveActionRules': [_rule('wronggroup', extra: true)],
    },
    {
      'sourceUrl': _main,
      'name': 'Film',
      'managedInternal': managed,
      'rules': [_rule('one'), _rule('two')],
      'liveActionRules': ?extra,
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'new clients append a video-only extension without editing either base list',
    () {
      final add = _rule('three', extra: true);
      final raw = _payload(extra: [add]);
      final seed = BundledCommunitySubscriptionSeed.fromJson(raw);
      expect(seed.version, 6);
      expect(seed.bundles, hasLength(2));
      expect(seed.bundles.first.rules.map((r) => r.id), ['a', 'b']);
      expect(seed.bundles.last.rules.map((r) => r.id), ['one', 'two', 'three']);
      final rule = seed.bundles.last.rules.last;
      expect(rule.liveActionOnly, isTrue);
      expect(rule.supportedContentTypes, [
        RuleContentType.series,
        RuleContentType.movie,
      ]);
      expect(RulePlugin.fromJson(rule.toJson()).liveActionOnly, isTrue);
      expect(raw, _payload(extra: [add]));
    },
  );

  test(
    'an invalid extension cannot replace an existing id, alias or URL, or enable animation',
    () {
      final canonical = _rule('one')['baseUrl'];
      final bogus = <Object?>[
        null,
        27,
        {'id': 'bad'},
        _rule('a', extra: true),
        _rule('one', extra: true),
        _rule('no-scope'),
        _rule('animation', extra: true, animation: true),
        {
          ..._rule('mixed', extra: true),
          'manifest': {
            ..._rule('mixed', extra: true)['manifest'] as Map,
            'sourceRepository': _other,
          },
        },
        {
          ..._rule('legacy', extra: true),
          'legacyIds': ['two'],
        },
        {
          ..._rule('mirror', extra: true),
          'baseUrl': canonical,
          'searchUrl': canonical,
        },
        {..._rule('import', extra: true), 'requiresWebView': true},
        {
          ..._rule('insecure', extra: true),
          'baseUrl': 'http://insecure.example.org/',
        },
      ];
      for (final payload in [
        _payload(extra: bogus),
        _payload(extra: [_rule('external', extra: true)], managed: false),
        _payload(extra: null),
      ]) {
        final seed = BundledCommunitySubscriptionSeed.fromJson(payload);
        expect(seed.version, 6);
        expect(seed.bundles.expand((b) => b.rules).map((r) => r.id), [
          'a',
          'b',
          'one',
          'two',
        ]);
      }
    },
  );

  test(
    'an explicit refresh still applies base updates with a video supplement',
    () async {
      Future<RulePluginState> refresh({required bool supplement}) async {
        var data = _payload();
        final controller = SourceController(
          storage: _Memory(),
          catalogRepository: const _EmptyCatalog(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
          communitySubscriptions: BundledCommunitySubscriptionRepository(
            client: MockClient(
              (_) async =>
                  http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
            ),
          ),
          resolveBootstrapEndpoint: () => 'https://backend.example.org',
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'local', contextVersion: 1);
        await controller.toggleRulePlugin('b', false);
        await controller.toggleRulePlugin('two', false);
        data = _payload(
          extra: supplement ? [_rule('three', extra: true)] : null,
        );
        for (final group in data['subscriptions'] as List) {
          group['name'] = 'Updated ${group['name']}';
        }
        expect(await controller.refreshManagedCommunityRules(), isTrue);
        return controller.snapshot.rulePlugins;
      }

      final baseline = await refresh(supplement: false);
      final updated = await refresh(supplement: true);
      expect(baseline.repositories.first.name, 'Updated First');
      expect(
        updated.repositories.map((r) => r.name),
        baseline.repositories.map((r) => r.name),
      );
      expect(
        updated.enabledIds,
        unorderedEquals([...baseline.enabledIds, 'three']),
      );
      expect(
        updated.installedIds,
        unorderedEquals([...baseline.installedIds, 'three']),
      );
      expect(updated.enabledIds, isNot(contains('b')));
      expect(updated.enabledIds, isNot(contains('two')));
    },
  );

  test(
    'automatic video additions cannot refresh or prune base subscriptions',
    () async {
      final storage = _Memory();
      var data = _payload();
      final repo = _AtStartup(
        MockClient(
          (_) async => http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
        ),
      );
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalog(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: repo,
        resolveBootstrapEndpoint: () => 'https://backend.example.org',
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'local', contextVersion: 1);
      final old = controller.snapshot.rulePlugins;
      // The base is still v6. Older installations may have kept more
      // entries than a later snapshot of that same revision.
      data = _payload(extra: [_rule('three', extra: true)]);
      final bundles = data['subscriptions'] as List;
      for (final b in bundles) {
        (b['rules'] as List).removeLast();
      }
      bundles.last['name'] = 'new name ignored for a supplement';
      await controller.loadForAccount(accountId: 'local', contextVersion: 2);
      final next = controller.snapshot.rulePlugins;
      expect(next.communitySeedVersion, old.communitySeedVersion);
      expect(next.enabledIds, unorderedEquals([...old.enabledIds, 'three']));
      expect(
        next.installedIds,
        unorderedEquals([...old.installedIds, 'three']),
      );
      expect(next.repositories.first.toJson(), old.repositories.first.toJson());
      expect(next.repositories.last.toJson(), {
        ...old.repositories.last.toJson(),
        'ruleCount': 3,
      });
      expect(next.customRules.map((r) => r.id), [
        ...old.customRules.map((r) => r.id),
        'three',
      ]);
      await controller.loadForAccount(accountId: 'local', contextVersion: 3);
      final again = controller.snapshot.rulePlugins;
      expect(
        again.customRules.map((r) => r.id),
        next.customRules.map((r) => r.id),
      );
      expect(again.enabledIds, next.enabledIds);
      expect(again.repositories.map((r) => r.ruleCount), [2, 3]);
    },
  );

  test(
    'automatic discovery adds a missing feed once and leaves the base revision usable',
    () async {
      final storage = _Memory();
      var data = _payload();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalog(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: _AtStartup(
          MockClient(
            (_) async =>
                http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
          ),
        ),
        resolveBootstrapEndpoint: () => 'https://backend.example.org',
      );
      addTearDown(controller.dispose);
      Future<RulePluginState> load(int context) async =>
          (await controller.loadForAccount(
            accountId: 'local',
            contextVersion: context,
          )).rulePlugins;
      final old = await load(1);
      data = _payload(extra: [_rule('three', extra: true)]);
      final addition = await load(2);
      expect(
        addition.installedIds,
        unorderedEquals([...old.installedIds, 'three']),
      );
      expect(addition.communitySeedVersion, old.communitySeedVersion);
      await controller.toggleRulePlugin('three', false);
      final next = await load(3);
      expect(next.enabledIds, old.enabledIds);
      expect(next.repositories.last.ruleCount, 3);
      expect(next.repositories.first.toJson(), old.repositories.first.toJson());
    },
  );

  test(
    'a withdrawn, disabled supplement does not turn on when it returns',
    () async {
      final extended = _payload(
        extra: [_rule('three', extra: true), _rule('four', extra: true)],
      );
      var data = extended;
      final controller = SourceController(
        storage: _Memory(),
        catalogRepository: const _EmptyCatalog(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: BundledCommunitySubscriptionRepository(
          client: MockClient(
            (_) async =>
                http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
          ),
        ),
        resolveBootstrapEndpoint: () => 'https://backend.example.org',
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'local', contextVersion: 1);
      expect(
        controller.snapshot.rulePlugins.enabledIds,
        containsAll(['three', 'four']),
      );
      await controller.toggleRulePlugin('three', false);
      final prior = controller.snapshot.rulePlugins;
      data = _payload();
      expect(await controller.refreshManagedCommunityRules(), isTrue);
      final old = controller.snapshot.rulePlugins;
      expect(old.customRules.map((r) => r.id), isNot(contains('three')));
      expect(old.installedIds, isNot(contains('three')));
      data = extended;
      expect(await controller.refreshManagedCommunityRules(), isTrue);
      final back = controller.snapshot.rulePlugins;
      expect(back.enabledIds, prior.enabledIds);
      expect(back.enabledIds, contains('four'));
      expect(back.enabledIds, isNot(contains('three')));
      await controller.installRulePlugin('three');
      expect(controller.snapshot.rulePlugins.installedIds, contains('three'));
      expect(controller.snapshot.rulePlugins.isEnabled('three'), isFalse);
      expect(await _approveCurrent(controller, 'three'), isTrue);
      expect(controller.snapshot.rulePlugins.isEnabled('three'), isTrue);
    },
  );

  for (final allOff in [false, true]) {
    test(
      'supplement respects a disabled video group, uninstalls and global off (allOff=$allOff)',
      () async {
        final storage = _Memory();
        var data = _payload();
        final repo = BundledCommunitySubscriptionRepository(
          client: MockClient(
            (_) async =>
                http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
          ),
        );
        final controller = SourceController(
          storage: storage,
          catalogRepository: const _EmptyCatalog(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
          communitySubscriptions: repo,
          resolveBootstrapEndpoint: () => 'https://backend.example.org',
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'local', contextVersion: 1);
        if (allOff) {
          await controller.setAllInstalledRulePluginsEnabled(false);
        } else {
          await controller.toggleRulePlugin('one', false);
          await controller.uninstallRulePlugin('two');
        }
        final original = controller.snapshot.rulePlugins;
        data = _payload(extra: [_rule('three', extra: true)]);
        expect(await controller.refreshManagedCommunityRules(), isTrue);
        final updated = controller.snapshot.rulePlugins;
        expect(updated.installedIds, contains('three'));
        expect(updated.enabledIds, original.enabledIds);
        expect(updated.uninstalledIds, original.uninstalledIds);
        await controller.uninstallRulePlugin('three');
        await controller.refreshManagedCommunityRules();
        expect(
          controller.snapshot.rulePlugins.uninstalledIds,
          contains('three'),
        );
        expect(
          controller.snapshot.rulePlugins.installedIds,
          isNot(contains('three')),
        );
      },
    );
  }

  test(
    'a movie-only subscription cannot reactivate the series category',
    () async {
      Map<String, dynamic> scoped(
        String name,
        String type, {
        bool extra = false,
      }) {
        final data = _rule(name, extra: extra);
        data['contentType'] = type;
        (data['manifest'] as Map)['contentTypes'] = [type];
        return data;
      }

      Map<String, dynamic> payload({bool upgrade = false}) {
        final result = _payload(
          extra: upgrade
              ? [
                  scoped('movies', 'movie', extra: true),
                  scoped('series', 'series', extra: true),
                  _rule('both', extra: true),
                ]
              : null,
        );
        (result['subscriptions'] as List).last['rules'] = [
          scoped('one', 'movie'),
          scoped('two', 'series'),
        ];
        return result;
      }

      var data = payload();
      final repo = BundledCommunitySubscriptionRepository(
        client: MockClient(
          (_) async => http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
        ),
      );
      final controller = SourceController(
        storage: _Memory(),
        catalogRepository: const _EmptyCatalog(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: repo,
        resolveBootstrapEndpoint: () => 'https://backend.example.org',
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'local', contextVersion: 1);
      await controller.toggleRulePlugin('two', false);
      final prior = controller.snapshot.rulePlugins;
      expect(prior.enabledIds, contains('one'));
      data = payload(upgrade: true);
      expect(await controller.refreshManagedCommunityRules(), isTrue);
      final state = controller.snapshot.rulePlugins;
      expect(state.installedIds, containsAll(['movies', 'series', 'both']));
      expect(state.enabledIds, {...prior.enabledIds, 'movies'});
      expect(state.approvedPermissionDigests.containsKey('series'), isFalse);
      expect(await _approveCurrent(controller, 'series'), isTrue);
      expect(controller.snapshot.rulePlugins.isEnabled('series'), isTrue);
    },
  );

  for (final (query, distinct) in [
    ('', false),
    ('/?ac=detail', false),
    ('?ac=list&wd=Demo&ids=1', false),
    ('?ac=list&channel=archive', true),
  ]) {
    test(
      'a renamed disabled import stays disabled on extension refresh ($query)',
      () async {
        var data = _payload();
        final repo = BundledCommunitySubscriptionRepository(
          client: MockClient(
            (_) async =>
                http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
          ),
        );
        final controller = SourceController(
          storage: _Memory(),
          catalogRepository: const _EmptyCatalog(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
          communitySubscriptions: repo,
          resolveBootstrapEndpoint: () => 'https://backend.example.org',
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'local', contextVersion: 1);
        final address =
            'https://THREE.example.org:443/api.php/provide/vod$query';
        final personal = RulePlugin.fromJson(_rule('personal')).copyWith(
          managedInternal: false,
          baseUrl: address,
          searchUrl: address,
        );
        await controller.importSelectedRulePlugins(
          repositoryName: 'My videos',
          sourceUrl: 'https://private.example.org/subscription',
          rules: [personal],
        );
        final old = controller.snapshot.rulePlugins;
        expect(old.installedIds, contains('personal'));
        expect(old.enabledIds, isNot(contains('personal')));
        data = _payload(
          extra: [_rule('three', extra: true), _rule('four', extra: true)],
        );
        expect(await controller.refreshManagedCommunityRules(), isTrue);
        final updated = controller.snapshot.rulePlugins;
        final additions = {'four', if (distinct) 'three'};
        expect(updated.enabledIds, {...old.enabledIds, ...additions});
        expect(updated.installedIds, {...old.installedIds, ...additions});
        expect(updated.customRules.any((r) => r.id == 'three'), distinct);
        expect(
          updated.approvedPermissionDigests.containsKey('three'),
          distinct,
        );
      },
    );
  }

  test(
    'saved permissions and disabled choices survive a managed addition and reload',
    () async {
      final storage = _Memory();
      var data = _payload();
      final repo = BundledCommunitySubscriptionRepository(
        client: MockClient(
          (_) async => http.Response.bytes(utf8.encode(jsonEncode(data)), 200),
        ),
      );
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalog(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: repo,
        resolveBootstrapEndpoint: () => 'https://backend.example.org',
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'local', contextVersion: 1);
      await controller.toggleRulePlugin('one', false);
      await controller.toggleRulePlugin('b', false);
      final old = controller.snapshot.rulePlugins;
      expect(old.enabledIds, unorderedEquals(['a', 'two']));
      data = _payload(extra: [_rule('three', extra: true)]);
      expect(await controller.refreshManagedCommunityRules(), isTrue);
      final fresh = (await controller.loadForAccount(
        accountId: 'local',
        contextVersion: 2,
      )).rulePlugins;
      expect(fresh.enabledIds, unorderedEquals(['a', 'two', 'three']));
      expect(fresh.installedIds, containsAll(old.installedIds));
      for (final r in old.customRules) {
        expect(
          fresh.customRules.singleWhere((i) => i.id == r.id).toJson(),
          r.toJson(),
        );
        expect(
          fresh.approvedPermissionDigests[r.id],
          old.approvedPermissionDigests[r.id],
        );
      }
      final repository = RulePluginRepository(extraRules: fresh.customRules);
      for (final type in RuleContentType.values) {
        final ids = repository.playbackRulesFor(fresh, type).map((r) => r.id);
        expect(
          ids,
          type == RuleContentType.anime
              ? ['a']
              : unorderedEquals(['two', 'three']),
        );
      }
    },
  );
}

class _AtStartup extends BundledCommunitySubscriptionRepository {
  _AtStartup(http.Client client) : super(client: client);
  @override
  bool get alwaysFetchOnStartup => true;
  @override
  Future<BundledCommunitySubscriptionSeed> loadSeed({
    String? backendBaseUrl,
    http.Client? client,
    bool forceRefresh = false,
  }) => super.loadSeed(
    backendBaseUrl: backendBaseUrl,
    client: client,
    forceRefresh: true,
  );
}

class _Memory implements BatchStore {
  final _data = <String, Object?>{};
  @override
  Object? get(String key) => _data[key];
  @override
  Future<void> putAll(Map<String, Object?> entries) async =>
      _data.addAll(entries);
}

class _EmptyCatalog extends SourceCatalogRepository {
  const _EmptyCatalog();
  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}
