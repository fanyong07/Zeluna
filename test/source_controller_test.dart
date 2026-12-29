import 'dart:async';
import 'dart:convert';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:anime/src/sources/source_rule_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Future<bool> _approveCurrent(SourceController controller, String id) {
  final current = controller.snapshot.rulePlugins;
  final rule = controller.repositoryFor(current).byId(id)!;
  return controller.approveRulePluginPermissionsAndEnable(
    id,
    expectedDigest: rule.effectiveManifest.permissionDigest,
    expectedAccountContextVersion: controller.contextVersion,
  );
}

void main() {
  for (final transition in ['rule update', 'account switch']) {
    test(
      'stale approval after $transition never enables another revision',
      () async {
        final controller = SourceController(
          storage: _MemorySourceStorage(),
          catalogRepository: const _EmptyCatalogRepository(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        final rule = _subscriptionRule('same-key');
        Future<RuleImportResult> install(RulePlugin entry) =>
            controller.importSelectedRulePlugins(
              repositoryName: 'fixture',
              rules: [entry],
              sourceUrl: 'https://fixture.example/subscription',
            );
        await install(rule);
        final shown = controller.snapshot.rulePlugins.customRules.single;
        final version = controller.contextVersion;
        if (transition == 'account switch') {
          await controller.loadForAccount(accountId: 'b', contextVersion: 2);
          await install(rule);
        }
        // The same-id revision is ahead of the approval in the write queue,
        // but the old revision is still visible when the user clicks.
        final replacement = transition == 'rule update'
            ? install(rule.copyWith(version: '2.0'))
            : null;
        final confirmation = controller.approveRulePluginPermissionsAndEnable(
          shown.id,
          expectedDigest: shown.effectiveManifest.permissionDigest,
          expectedAccountContextVersion: version,
        );
        await replacement;
        expect(await confirmation, isFalse);
        expect(controller.snapshot.rulePlugins.enabledIds, isEmpty);
        expect(
          controller.snapshot.rulePlugins.approvedPermissionDigests,
          isEmpty,
        );
        expect(await _approveCurrent(controller, shown.id), isTrue);
      },
    );
  }

  test(
    'a failed rule write cannot leak an enabled plugin or block retry',
    () async {
      final storage = _MemorySourceStorage();
      var publications = 0;
      final rule = _fixtureManagedRule(
        id: 'custom:retry',
        name: 'retry',
        host: 'retry.example',
        managedInternal: false,
      );
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) => publications++,
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.importSelectedRulePlugins(
        repositoryName: 'fixture',
        rules: [rule],
      );
      await controller.toggleRulePlugin(rule.id, false);
      final saved = controller.snapshot;
      final initial = publications;
      storage.failWrites = true;
      await expectLater(_approveCurrent(controller, rule.id), throwsStateError);
      expect(controller.snapshot, same(saved));
      expect(publications, initial);
      storage.failWrites = false;
      await _approveCurrent(controller, rule.id);
      expect(controller.snapshot.rulePlugins.enabledIds, contains(rule.id));
      expect(
        (storage.values['account.a.rulePlugins'] as Map)['enabledIds'],
        contains(rule.id),
      );
      await controller.toggleRulePlugin(rule.id, true);
      expect(publications, initial + 1);
    },
  );

  test(
    'failed group update leaves source overrides and rules together',
    () async {
      final storage = _MemorySourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _FixtureCatalogRepository(),
        sourceRuleBridge: _SwitchBridge(),
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final saved = controller.snapshot;
      storage.failWrites = true;
      await expectLater(
        controller.setAllInstalledRulePluginsEnabled(false),
        throwsStateError,
      );
      expect(controller.snapshot, same(saved));
      storage.failWrites = false;
      await controller.setAllInstalledRulePluginsEnabled(false);
      expect(storage.values['account.a.sourceEnabled'], {
        'source:fixture': false,
      });
      expect(
        (storage.values['account.a.rulePlugins'] as Map)['enabledIds'],
        isEmpty,
      );
      expect(storage.writes, 1);
    },
  );
  test('a late import cannot enter a fresh load of the same account', () async {
    final importer = _DeferredRuleImporter();
    final storage = _MemorySourceStorage();
    final controller = SourceController(
      storage: storage,
      catalogRepository: const _EmptyCatalogRepository(),
      sourceRuleBridge: const SourceRuleBridge(),
      importer: importer,
      publishSnapshot: (_) {},
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'same', contextVersion: 3);
    final importing = controller.importRuleRepositoryUrl(
      'https://feed.example/test',
    );
    await controller.loadForAccount(accountId: 'same', contextVersion: 3);
    importer.response.complete(
      RuleImportBundle(
        name: 'stale',
        sourceUrl: 'https://feed.example/test',
        rules: [_officialClaimingRule],
      ),
    );
    await expectLater(importing, throwsA(isA<AccountException>()));
    expect(controller.snapshot.rulePlugins.customRules, isEmpty);
    expect(storage.values['account.same.rulePlugins'], isNull);
  });

  test(
    'queued health results are checked when the mutation actually runs',
    () async {
      final rule = _fixtureManagedRule(
        id: 'custom:health:delayed',
        name: 'delayed',
        host: 'delayed.example',
        managedInternal: false,
      );
      var failed = true;
      final storage = _MemorySourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        ruleHealthProbe: (rule, _) async => RuleHealthProbeResult(
          ruleId: rule.id,
          ruleName: rule.name,
          status: failed
              ? RuleHealthStatus.unreachable
              : RuleHealthStatus.healthy,
        ),
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.importSelectedRulePlugins(
        repositoryName: 'fixture',
        rules: [rule],
      );
      await _approveCurrent(controller, rule.id);
      final obsolete = await controller.probeEnabledRulePlugins();
      expect(obsolete.single.shouldDisable, isTrue);
      final pending = controller.disableFailedRulePlugins(obsolete);
      failed = false;
      final newer = controller.probeEnabledRulePlugins();
      expect((await newer).single.shouldDisable, isFalse);
      expect(await pending, 0);
      expect(controller.snapshot.rulePlugins.enabledIds, contains(rule.id));
    },
  );

  test(
    'a selected import persists the effective rule once and keeps unsupported engines off',
    () async {
      final storage = _MemorySourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final older = _fixtureManagedRule(
        id: 'custom:older',
        name: '旧版规则',
        host: 'feed.example',
        managedInternal: false,
      );
      final newer = older.copyWith(
        id: 'custom:newer',
        version: '2.0',
        updatedAt: DateTime.utc(2026, 12, 1),
      );
      final blocked = _fixtureManagedRule(
        id: 'custom:blocked',
        name: '尚无执行器',
        host: 'other.example',
        managedInternal: false,
      ).copyWith(engine: 'unsupported-fixture');
      expect(blocked.executionStatus, RuleExecutionStatus.unsupportedEngine);
      final imported = await controller.importSelectedRulePlugins(
        repositoryName: '本地合集',
        rules: [newer, blocked, older],
        enable: true,
      );
      expect(imported.ruleCount, 3);
      expect(imported.installedCount, 2);
      expect(imported.enabledCount, 1);
      await controller.setAllInstalledRulePluginsEnabled(false);
      await controller.setAllInstalledRulePluginsEnabled(true);
      await controller.loadForAccount(accountId: 'a', contextVersion: 2);
      final rules = controller.snapshot.rulePlugins;
      expect(rules.repositories.single.ruleCount, 2);
      expect(
        rules.customRules.map((rule) => rule.id),
        unorderedEquals([newer.id, blocked.id]),
      );
      expect(rules.installedIds, containsAll([newer.id, blocked.id]));
      expect(rules.installedIds, isNot(contains(older.id)));
      expect(rules.enabledIds, contains(newer.id));
      expect(rules.enabledIds, isNot(contains(blocked.id)));
      expect(rules.approvedPermissionDigests.containsKey(blocked.id), isFalse);
    },
  );

  test('a delayed source refresh cannot undo a newer bulk switch', () async {
    final storage = _MemorySourceStorage();
    final bridge = _SwitchBridge();
    final controller = SourceController(
      storage: storage,
      catalogRepository: const _FixtureCatalogRepository(),
      sourceRuleBridge: bridge,
      publishSnapshot: (_) {},
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    final pending = controller.toggleVideoSource('source:fixture', true);
    await bridge.started.future;
    await controller.setAllInstalledRulePluginsEnabled(false);
    bridge.response.complete(
      SourceRuleBridgeResult(
        rules: [_hydratedRule],
        ruleCountsBySource: {'source:fixture': 1},
        availableRuleCount: 1,
      ),
    );
    await pending;
    final disabled = controller.snapshot.sourceCatalog;
    expect(disabled.sources.single.enabled, isFalse);
    expect(disabled.activePlaybackRuleCount, 0);
    expect(disabled.playbackRuleCountFor('source:fixture'), 0);
    expect(storage.values['account.a.sourceEnabled'], {
      'source:fixture': false,
    });
    await controller.setAllInstalledRulePluginsEnabled(true);
    final enabled = controller.snapshot.sourceCatalog;
    expect(enabled.sources.single.enabled, isTrue);
    expect(enabled.activePlaybackRuleCount, 1);
    expect(enabled.playbackRuleCountFor('source:fixture'), 1);
    expect(storage.values['account.a.sourceEnabled'], {'source:fixture': true});
  });

  testWidgets('periodic managed refresh checks beyond the startup cache', (
    tester,
  ) async {
    final repository = _RefreshTrackingRepository();
    final controller = SourceController(
      storage: _MemorySourceStorage(),
      catalogRepository: const _EmptyCatalogRepository(),
      sourceRuleBridge: const SourceRuleBridge(),
      publishSnapshot: (_) {},
      communitySubscriptions: repository,
      resolveBootstrapEndpoint: () => 'https://api.zeluna.example',
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: null, contextVersion: 1);
    controller.startSubscriptionRefresh();
    await tester.pump();
    expect(repository.refresh, [false, false]);
    await tester.pump(const Duration(hours: 1));
    expect(repository.refresh, [false, false, true]);
    await controller.loadForAccount(accountId: null, contextVersion: 2);
    await tester.pump(const Duration(hours: 1));
    expect(repository.refresh, [false, false, true, false]);
  });

  test(
    'remote managed bootstrap installs once and preserves disable/uninstall choices per account',
    () async {
      final managedA = _fixtureManagedRule(
        id: 'fixture:managed:anime-a',
        name: '托管番剧A',
        host: 'anime-a.example',
      );
      final managedB = _fixtureManagedRule(
        id: 'fixture:managed:anime-b',
        name: '托管番剧B',
        host: 'anime-b.example',
      );
      final bootstrapRepo = BundledCommunitySubscriptionRepository(
        client: MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'schema': 'zeluna-client-rules-v1',
                'version': currentCommunitySubscriptionSeedVersion,
                'subscriptions': [
                  {
                    'name': '托管源',
                    'sourceUrl': 'zeluna://managed/default-rules',
                    'managedInternal': true,
                    'rules': [managedA.toJson(), managedB.toJson()],
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      final storage = _MemorySourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: bootstrapRepo,
        resolveBootstrapEndpoint: () => 'https://api.zeluna.example',
      );
      addTearDown(controller.dispose);

      final first = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      expect(
        first.rulePlugins.enabledIds,
        containsAll([managedA.id, managedB.id]),
      );

      await controller.toggleRulePlugin(managedA.id, false);
      await controller.uninstallRulePlugin(managedB.id);

      final reloaded = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 2,
      );
      expect(reloaded.rulePlugins.installedIds, contains(managedA.id));
      expect(reloaded.rulePlugins.enabledIds, isNot(contains(managedA.id)));
      expect(reloaded.rulePlugins.installedIds, isNot(contains(managedB.id)));

      final other = await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 3,
      );
      expect(
        other.rulePlugins.enabledIds,
        containsAll([managedA.id, managedB.id]),
      );
    },
  );

  test('loads rule and source state from the selected account scope', () async {
    final storage = _MemorySourceStorage({
      'account.account-a.rulePlugins': RulePluginState(
        installedIds: {_importedRule.id},
        customRules: [_importedRule],
      ).toJson(),
      'account.account-a.sourceEnabled': const {'source:fixture': false},
    });
    final published = <SourceSnapshot>[];
    final controller = SourceController(
      storage: storage,
      catalogRepository: const _FixtureCatalogRepository(),
      sourceRuleBridge: const SourceRuleBridge(),
      publishSnapshot: published.add,
    );

    final accountA = await controller.loadForAccount(
      accountId: 'account-a',
      contextVersion: 1,
    );

    expect(
      accountA.rulePlugins.customRules.map((rule) => rule.id),
      contains(_importedRule.id),
    );
    expect(
      accountA.sourceCatalog.sourceById('source:fixture')!.enabled,
      isFalse,
    );
    expect(accountA.sourceCatalog.activePlaybackRuleCount, 0);

    final accountB = await controller.loadForAccount(
      accountId: 'account-b',
      contextVersion: 2,
    );

    expect(accountB.rulePlugins.customRules, isEmpty);
    expect(
      accountB.sourceCatalog.sourceById('source:fixture')!.enabled,
      isTrue,
    );
    expect(accountB.sourceCatalog.activePlaybackRuleCount, 3);
    expect(
      published,
      isEmpty,
      reason: 'scope loading is published atomically by the app owner',
    );
  });

  test(
    'imported trust claims stay disabled until their digest is approved',
    () async {
      final storage = _MemorySourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        now: () => DateTime.utc(2026, 8, 1),
      );
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );

      final result = await controller.importSelectedRulePlugins(
        repositoryName: '测试仓库',
        rules: [_officialClaimingRule],
        sourceUrl: 'https://rules.example/index.json',
      );
      var state = controller.snapshot.rulePlugins;
      final imported = state.customRules.singleWhere(
        (rule) => rule.id == _officialClaimingRule.id,
      );

      expect(result.installedCount, 1);
      expect(imported.effectiveManifest.trustLevel, RuleTrustLevel.untrusted);
      expect(state.installedIds, contains(imported.id));
      expect(state.enabledIds, isNot(contains(imported.id)));

      await controller.toggleRulePlugin(imported.id, true);
      state = controller.snapshot.rulePlugins;
      expect(state.enabledIds, isNot(contains(imported.id)));

      await controller.setAllInstalledRulePluginsEnabled(true);
      state = controller.snapshot.rulePlugins;
      expect(state.enabledIds, isNot(contains(imported.id)));

      await _approveCurrent(controller, imported.id);
      state = controller.snapshot.rulePlugins;
      expect(state.enabledIds, contains(imported.id));
      expect(
        state.approvedPermissionDigests[imported.id],
        imported.effectiveManifest.permissionDigest,
      );
      final persisted = storage.values['account.account-a.rulePlugins'];
      expect(persisted, isA<Map<String, dynamic>>());
    },
  );

  test(
    'a slow repository import cannot write into a newer account scope',
    () async {
      final storage = _MemorySourceStorage();
      final importer = _DeferredRuleImporter();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        importer: importer,
      );
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );

      final import = controller.importRuleRepositoryUrl(
        'https://rules.example/index.json',
      );
      final rejected = expectLater(import, throwsA(isA<AccountException>()));
      await importer.started.future;
      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      importer.response.complete(
        RuleImportBundle(
          name: '旧账号仓库',
          rules: [_officialClaimingRule],
          sourceUrl: 'https://rules.example/index.json',
        ),
      );
      await rejected;

      expect(controller.snapshot.rulePlugins.customRules, isEmpty);
      expect(storage.values['account.account-b.rulePlugins'], isNull);
    },
  );

  testWidgets(
    'one approval subscribes the bundle and only opted-in sources refresh',
    (tester) async {
      final storage = _MemorySourceStorage();
      var now = DateTime.utc(2026, 11, 20);
      const url = 'https://subscriptions.example/tvbox.json';
      const legacyUrl = 'https://subscriptions.example/install-only.json';
      final kept = _subscriptionRule('kept');
      final changed = _subscriptionRule('changed');
      final removed = _subscriptionRule('removed');
      final uninstalled = _subscriptionRule('uninstalled');
      final disabled = _subscriptionRule('disabled');
      final unsupported = _subscriptionRule(
        'unsupported',
      ).copyWith(engine: 'repository-link');
      final added = _subscriptionRule('added');
      final importer = _RefreshRuleImporter(
        RuleImportBundle(
          name: '测试订阅',
          sourceUrl: url,
          rules: [
            kept,
            changed.copyWith(version: '2.0'),
            uninstalled,
            disabled,
            added,
          ],
        ),
      );
      SourceController openController() => SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        now: () => now,
        importer: importer,
      );
      final first = openController();
      await first.loadForAccount(accountId: 'account-a', contextVersion: 1);
      await first.importSelectedRulePlugins(
        repositoryName: '仅安装',
        rules: [_subscriptionRule('legacy')],
        sourceUrl: legacyUrl,
      );
      final imported = await first.importSelectedRulePlugins(
        repositoryName: '测试订阅',
        rules: [kept, changed, removed, uninstalled, disabled, unsupported],
        sourceUrl: url,
        enable: true,
      );
      expect(imported.installedCount, 6);
      expect(imported.enabledCount, 5);
      expect(
        first.snapshot.rulePlugins.enabledIds,
        isNot(contains(unsupported.id)),
      );
      await first.uninstallRulePlugin(uninstalled.id);
      await first.toggleRulePlugin(disabled.id, false);
      first.dispose();

      final controller = openController();
      addTearDown(controller.dispose);
      final restored = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 2,
      );
      expect(restored.rulePlugins.repositories.first.autoRefresh, isTrue);
      expect(
        restored.rulePlugins.enabledIds,
        containsAll([kept.id, changed.id]),
      );
      controller.startSubscriptionRefresh();
      now = now.add(const Duration(hours: 5));
      await tester.pump(const Duration(hours: 5));
      expect(importer.requests, isEmpty);
      now = now.add(const Duration(hours: 1));
      await tester.pump(const Duration(hours: 1));
      await controller.settleWrites();
      expect(importer.requests, [url]);

      final state = controller.snapshot.rulePlugins;
      expect(
        state.installedIds,
        containsAll([kept.id, changed.id, disabled.id, added.id]),
      );
      expect(state.installedIds, isNot(contains(removed.id)));
      expect(state.installedIds, isNot(contains(uninstalled.id)));
      expect(state.uninstalledIds, contains(uninstalled.id));
      expect(state.enabledIds, contains(kept.id));
      for (final id in [changed.id, added.id, disabled.id]) {
        expect(state.enabledIds, isNot(contains(id)));
      }
      expect(state.approvedPermissionDigests[changed.id], isNull);
      expect(
        state.customRules.singleWhere((rule) => rule.id == changed.id).version,
        '2.0',
      );
      expect(state.repositories.first.importedAt, now);

      importer.fail = true;
      now = now.add(const Duration(hours: 6));
      await tester.pump(const Duration(hours: 6));
      await controller.settleWrites();
      expect(importer.requests.last, url);
      expect(controller.snapshot.rulePlugins, same(state));
      controller.dispose();
      final requestCount = importer.requests.length;
      await tester.pump(const Duration(hours: 12));
      expect(importer.requests, hasLength(requestCount));
    },
  );

  test(
    'a scheduled refresh of the old account cannot publish after switching',
    () async {
      final storage = _MemorySourceStorage();
      final importer = _DeferredRuleImporter();
      var now = DateTime.utc(2026, 11, 20);
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        importer: importer,
        now: () => now,
      );
      addTearDown(controller.dispose);
      const url = 'https://subscriptions.example/source.json';
      final rule = _subscriptionRule('first-account');
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.importSelectedRulePlugins(
        repositoryName: '旧账号订阅',
        rules: [rule],
        sourceUrl: url,
        enable: true,
      );
      final saved = storage.values['account.account-a.rulePlugins'];
      now = now.add(const Duration(hours: 7));
      controller.startSubscriptionRefresh();
      await importer.started.future;
      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      importer.response.complete(
        RuleImportBundle(
          name: '旧账号的更新',
          sourceUrl: url,
          rules: [rule.copyWith(version: '2.0')],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.settleWrites();
      expect(storage.values['account.account-a.rulePlugins'], same(saved));
      expect(storage.values['account.account-b.rulePlugins'], isNull);
      expect(controller.snapshot.rulePlugins.customRules, isEmpty);
    },
  );

  test('stale hydration is discarded after an account switch', () async {
    final storage = _MemorySourceStorage();
    final bridge = _DeferredSourceRuleBridge();
    final controller = SourceController(
      storage: storage,
      catalogRepository: const _FixtureCatalogRepository(),
      sourceRuleBridge: bridge,
      publishSnapshot: (_) {},
    );
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);

    final hydration = controller.setVideoSourcesEnabled({
      'source:fixture',
    }, true);
    await bridge.started.future;
    await controller.loadForAccount(accountId: 'account-b', contextVersion: 2);
    bridge.response.complete(
      SourceRuleBridgeResult(
        rules: [_hydratedRule],
        ruleCountsBySource: {'source:fixture': 1},
        availableRuleCount: 1,
      ),
    );
    await hydration;

    expect(controller.accountId, 'account-b');
    expect(controller.snapshot.sourceCatalog.activePlaybackRuleCount, 0);
    expect(
      controller.snapshot.sourceCatalog.playbackRuleCountFor('source:fixture'),
      0,
    );
  });

  test(
    'source writes finish in their captured scope before scope loading',
    () async {
      final storage = _GatedSourceStorage();
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _FixtureCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
      );
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );

      final disabling = controller.setVideoSourcesEnabled({
        'source:fixture',
      }, false);
      await storage.writeStarted.future;
      final switching = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      expect(controller.accountId, 'account-a');
      storage.releaseWrite.complete();
      await disabling;
      await switching;

      expect(storage.values['account.account-a.sourceEnabled'], {
        'source:fixture': false,
      });
      expect(storage.values['account.account-b.sourceEnabled'], isNull);
      expect(
        controller.snapshot.sourceCatalog.sourceById('source:fixture')!.enabled,
        isTrue,
      );
    },
  );

  test('mutations are rejected while a new account scope is loading', () async {
    final storage = _MemorySourceStorage();
    final repository = _DeferredSwitchCatalogRepository();
    final controller = SourceController(
      storage: storage,
      catalogRepository: repository,
      sourceRuleBridge: const SourceRuleBridge(),
      publishSnapshot: (_) {},
    );
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);

    final switching = controller.loadForAccount(
      accountId: 'account-b',
      contextVersion: 2,
    );
    await repository.switchStarted.future;
    expect(
      () => controller.importSelectedRulePlugins(
        repositoryName: '过期页面操作',
        rules: [_officialClaimingRule],
      ),
      throwsA(isA<StateError>()),
    );
    repository.releaseSwitch.complete();
    await switching;

    expect(controller.accountId, 'account-b');
    expect(controller.snapshot.rulePlugins.customRules, isEmpty);
    expect(storage.values['account.account-b.rulePlugins'], isNull);
  });

  test(
    'rule health probe is bounded and failed rules can be disabled',
    () async {
      final healthy = _fixtureManagedRule(
        id: 'custom:health:healthy',
        name: 'healthy',
        host: 'healthy.example',
        managedInternal: false,
      );
      final failed = _fixtureManagedRule(
        id: 'custom:health:failed',
        name: 'failed',
        host: 'failed.example',
        managedInternal: false,
      );
      final storage = _MemorySourceStorage({
        'account.account-a.rulePlugins': RulePluginState(
          installedIds: {healthy.id, failed.id},
          enabledIds: {healthy.id, failed.id},
          customRules: [healthy, failed],
        ).toJson(),
      });
      var active = 0;
      var peak = 0;
      final controller = SourceController(
        storage: storage,
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        ruleHealthProbe: (rule, _) async {
          active++;
          peak = active > peak ? active : peak;
          await Future<void>.delayed(const Duration(milliseconds: 1));
          active--;
          return RuleHealthProbeResult(
            ruleId: rule.id,
            ruleName: rule.name,
            status: rule.id == failed.id
                ? RuleHealthStatus.unreachable
                : RuleHealthStatus.healthy,
            latencyMs: 320,
          );
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await _approveCurrent(controller, healthy.id);
      await _approveCurrent(controller, failed.id);
      final results = await controller.probeEnabledRulePlugins(concurrency: 1);
      expect(
        results.map((result) => result.ruleId),
        containsAll([healthy.id, failed.id]),
      );
      expect(peak, 1);
      expect(
        results
            .singleWhere((result) => result.ruleId == failed.id)
            .shouldDisable,
        isTrue,
      );
      expect(await controller.disableFailedRulePlugins(results), 1);
      expect(controller.snapshot.rulePlugins.enabledIds, contains(healthy.id));
      expect(
        controller.snapshot.rulePlugins.enabledIds,
        isNot(contains(failed.id)),
      );
    },
  );

  test('external subscription import removes adult specialty rules', () async {
    final clean = _subscriptionRule('clean');
    final adult = _fixtureManagedRule(
      id: 'hanime1_1080p',
      name: 'hanime1_1080p',
      host: 'adult.example',
    );
    final controller = SourceController(
      storage: _MemorySourceStorage(),
      catalogRepository: const _EmptyCatalogRepository(),
      sourceRuleBridge: const SourceRuleBridge(),
      publishSnapshot: (_) {},
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    final result = await controller.importSelectedRulePlugins(
      repositoryName: 'subscription',
      sourceUrl: 'https://subscription.example/rules.json',
      rules: [clean, adult],
    );
    expect(result.ruleCount, 1);
    expect(
      controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
      contains(clean.id),
    );
    expect(
      controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
      isNot(contains(adult.id)),
    );
  });

  test(
    'manual managed refresh replaces stale entries and filters adult rules',
    () async {
      final oldRule = _fixtureManagedRule(
        id: 'managed:old',
        name: 'Old managed rule',
        host: 'old.example',
      );
      final adultRule = _fixtureManagedRule(
        id: 'hanime1_720p',
        name: 'hanime1_720p',
        host: 'adult.example',
      );
      final freshRule = _fixtureManagedRule(
        id: 'managed:fresh',
        name: 'Fresh managed rule',
        host: 'fresh.example',
      );
      final initial = BundledCommunitySubscriptionSeed(
        version: currentCommunitySubscriptionSeedVersion,
        generatedAt: DateTime.utc(2026, 12, 1),
        bundles: [
          RuleImportBundle(
            name: 'managed',
            sourceUrl: 'zeluna://managed/fixture',
            managedInternal: true,
            rules: [oldRule, adultRule],
          ),
        ],
      );
      final refreshed = BundledCommunitySubscriptionSeed(
        version: currentCommunitySubscriptionSeedVersion,
        generatedAt: DateTime.utc(2026, 12, 2),
        bundles: [
          RuleImportBundle(
            name: 'managed',
            sourceUrl: 'zeluna://managed/fixture',
            managedInternal: true,
            rules: [freshRule],
          ),
        ],
      );
      final controller = SourceController(
        storage: _MemorySourceStorage(),
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        communitySubscriptions: _SequencedCommunityRepository(
          initial,
          refreshed,
        ),
        resolveBootstrapEndpoint: () => 'https://api.zeluna.example',
      );
      addTearDown(controller.dispose);

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      expect(
        controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
        contains(oldRule.id),
      );
      expect(
        controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
        isNot(contains(adultRule.id)),
      );

      expect(await controller.refreshManagedCommunityRules(), isTrue);
      expect(
        controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
        contains(freshRule.id),
      );
      expect(
        controller.snapshot.rulePlugins.customRules.map((rule) => rule.id),
        isNot(contains(oldRule.id)),
      );
    },
  );

  test(
    'cancelling a health probe discards in-flight and queued results',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final rule = _fixtureManagedRule(
        id: 'custom:health:cancelled',
        name: 'cancelled',
        host: 'cancelled.example',
        managedInternal: false,
      );
      final controller = SourceController(
        storage: _MemorySourceStorage({
          'account.account-a.rulePlugins': RulePluginState(
            installedIds: {rule.id},
            enabledIds: {rule.id},
            customRules: [rule],
          ).toJson(),
        }),
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        ruleHealthProbe: (rule, _) async {
          if (!started.isCompleted) started.complete();
          await release.future;
          return RuleHealthProbeResult(
            ruleId: rule.id,
            ruleName: rule.name,
            status: RuleHealthStatus.healthy,
            latencyMs: 1,
          );
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await _approveCurrent(controller, rule.id);
      final probing = controller.probeEnabledRulePlugins(concurrency: 1);
      await started.future;
      controller.cancelRuleHealthProbe();
      release.complete();
      expect(await probing, isEmpty);
      expect(controller.lastRuleHealth, isEmpty);
    },
  );

  test(
    'health results from a previous account are ignored after switching',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final rule = _fixtureManagedRule(
        id: 'custom:health:account-switch',
        name: 'account-switch',
        host: 'switch.example',
        managedInternal: false,
      );
      final controller = SourceController(
        storage: _MemorySourceStorage({
          'account.account-a.rulePlugins': RulePluginState(
            installedIds: {rule.id},
            enabledIds: {rule.id},
            customRules: [rule],
          ).toJson(),
        }),
        catalogRepository: const _EmptyCatalogRepository(),
        sourceRuleBridge: const SourceRuleBridge(),
        publishSnapshot: (_) {},
        ruleHealthProbe: (rule, _) async {
          if (!started.isCompleted) started.complete();
          await release.future;
          return RuleHealthProbeResult(
            ruleId: rule.id,
            ruleName: rule.name,
            status: RuleHealthStatus.healthy,
            latencyMs: 1,
          );
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await _approveCurrent(controller, rule.id);
      final probing = controller.probeEnabledRulePlugins(concurrency: 1);
      await started.future;
      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      release.complete();
      expect(await probing, isEmpty);
      expect(controller.lastRuleHealth, isEmpty);
      expect(controller.accountId, 'account-b');
    },
  );
}

final class _RefreshTrackingRepository
    extends BundledCommunitySubscriptionRepository {
  final refresh = <bool>[];

  @override
  Future<BundledCommunitySubscriptionSeed> loadSeed({
    String? backendBaseUrl,
    http.Client? client,
    bool forceRefresh = false,
  }) async {
    refresh.add(forceRefresh);
    return const BundledCommunitySubscriptionSeed.empty();
  }
}

final class _SequencedCommunityRepository
    extends BundledCommunitySubscriptionRepository {
  _SequencedCommunityRepository(this.initial, this.refreshed);

  final BundledCommunitySubscriptionSeed initial;
  final BundledCommunitySubscriptionSeed refreshed;

  @override
  Future<BundledCommunitySubscriptionSeed> loadSeed({
    String? backendBaseUrl,
    http.Client? client,
    bool forceRefresh = false,
  }) async => forceRefresh ? refreshed : initial;
}

class _MemorySourceStorage implements BatchStore {
  _MemorySourceStorage([Map<String, Object?> initial = const {}])
    : values = {...initial};

  final Map<String, Object?> values;
  bool failWrites = false;
  int writes = 0;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> putAll(Map<String, Object?> entries) async {
    if (failWrites) throw StateError('storage unavailable');
    writes++;
    values.addAll(entries);
  }
}

final class _RefreshRuleImporter extends RuleImporter {
  _RefreshRuleImporter(this.bundle);

  final RuleImportBundle bundle;
  final requests = <String>[];
  bool fail = false;

  @override
  Future<RuleImportBundle> importFromUrl(String url) async {
    requests.add(url);
    if (fail) throw const FormatException('模拟订阅离线');
    return bundle;
  }
}

final class _GatedSourceStorage extends _MemorySourceStorage {
  final writeStarted = Completer<void>();
  final releaseWrite = Completer<void>();

  @override
  Future<void> putAll(Map<String, Object?> entries) async {
    if (!writeStarted.isCompleted) writeStarted.complete();
    await releaseWrite.future;
    await super.putAll(entries);
  }
}

class _EmptyCatalogRepository extends SourceCatalogRepository {
  const _EmptyCatalogRepository();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}

class _FixtureCatalogRepository extends SourceCatalogRepository {
  const _FixtureCatalogRepository();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState(
    version: 3,
    totalSources: 1,
    sources: [_fixtureSource],
  ).applyEnabledOverrides(enabledOverrides);
}

final class _DeferredSwitchCatalogRepository extends SourceCatalogRepository {
  var _calls = 0;
  final switchStarted = Completer<void>();
  final releaseSwitch = Completer<void>();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async {
    _calls++;
    if (_calls == 1) return const SourceCatalogState();
    if (!switchStarted.isCompleted) switchStarted.complete();
    await releaseSwitch.future;
    return const SourceCatalogState();
  }
}

final class _DeferredRuleImporter extends RuleImporter {
  final started = Completer<void>();
  final response = Completer<RuleImportBundle>();

  @override
  Future<RuleImportBundle> importFromUrl(String url) {
    if (!started.isCompleted) started.complete();
    return response.future;
  }
}

final class _SwitchBridge extends _DeferredSourceRuleBridge {
  @override
  bool mayContributePlaybackRules(VideoSource source) =>
      source.id == 'source:fixture';

  @override
  Future<SourceRuleBridgeResult> buildHydrated(SourceCatalogState catalog) =>
      catalog.sources.single.enabled &&
          (!started.isCompleted || response.isCompleted)
      ? super.buildHydrated(catalog)
      : Future.value(build(catalog));
}

final class _DeferredSourceRuleBridge extends SourceRuleBridge {
  final started = Completer<void>();
  final response = Completer<SourceRuleBridgeResult>();

  @override
  SourceRuleBridgeResult build(SourceCatalogState catalog) =>
      const SourceRuleBridgeResult(
        rules: [],
        ruleCountsBySource: {'source:fixture': 0},
        availableRuleCount: 0,
      );

  @override
  Future<SourceRuleBridgeResult> buildHydrated(SourceCatalogState catalog) {
    if (!started.isCompleted) started.complete();
    return response.future;
  }
}

const _fixtureSource = VideoSource(
  id: 'source:fixture',
  name: '测试源',
  kind: VideoSourceKind.tvBox,
  importUrl: 'https://catalog.example/index.json',
  baseUrl: 'https://catalog.example/index.json',
  rawConfig: {
    'sites': [
      {
        'key': 'fixture',
        'name': '测试源',
        'type': 1,
        'api': 'https://media.example/api.php/provide/vod',
      },
    ],
  },
);

final _importedRule = _rule(
  id: 'custom:persisted-source-controller',
  manifest: const RulePermissionManifest.untrusted(
    id: 'custom:persisted-source-controller',
    name: '持久化规则',
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: ['anime'],
    pageDomains: ['persisted.example'],
    mediaDomains: ['persisted.example'],
  ),
);

final _officialClaimingRule = _rule(
  id: 'custom:official-claim',
  manifest: const RulePermissionManifest.official(
    id: 'custom:official-claim',
    name: '自称官方规则',
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: ['anime'],
    pageDomains: ['rules.example'],
    mediaDomains: ['rules.example'],
  ),
);

final _hydratedRule = _rule(
  id: 'catalog:source:fixture:hydrated',
  manifest: const RulePermissionManifest.untrusted(
    id: 'catalog:source:fixture:hydrated',
    name: 'Hydrated',
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: ['anime'],
    pageDomains: ['media.example'],
    mediaDomains: ['media.example'],
  ),
);

RulePlugin _rule({
  required String id,
  required RulePermissionManifest manifest,
}) => RulePlugin(
  id: id,
  name: manifest.name,
  version: manifest.version,
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'tvbox-json-api',
  updatedAt: DateTime.utc(2026, 8, 1),
  qualityScore: 80,
  tags: const ['test'],
  baseUrl: 'https://media.example/api.php/provide/vod',
  searchUrl: 'https://media.example/api.php/provide/vod?wd={wd}',
  searchable: true,
  quickSearch: true,
  filterable: false,
  permissionManifest: manifest,
);

RulePlugin _subscriptionRule(String name) => _rule(
  id: 'custom:subscription:$name',
  manifest: RulePermissionManifest.untrusted(
    id: 'custom:subscription:$name',
    name: name,
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: const ['movie'],
    pageDomains: const ['media.example'],
    mediaDomains: const ['media.example'],
  ),
).copyWith(contentType: RuleContentType.movie);

RulePlugin _fixtureManagedRule({
  required String id,
  required String name,
  required String host,
  bool managedInternal = true,
}) => RulePlugin(
  id: id,
  name: name,
  version: '1.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'tvbox-json-api',
  updatedAt: DateTime.utc(2026, 11, 26),
  qualityScore: 80,
  tags: const ['test'],
  baseUrl: 'https://$host/api.php/provide/vod',
  searchUrl: 'https://$host/api.php/provide/vod',
  searchable: true,
  quickSearch: true,
  filterable: false,
  managedInternal: managedInternal,
);
