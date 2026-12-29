import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/credential_backend.dart';
import 'package:anime/src/data/tmdb_credential_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:anime/src/sources/source_rule_bridge.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_cloud_account_service.dart';

const _managed = 'zeluna://managed/sample';
const _version = currentCommunitySubscriptionSeedVersion;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a withdrawn reset never starts on its old endpoint', () async {
    final db = _Store()..save('a', [_rule('original')]);
    final repo = _Deferred();
    final c = _open(db, repo);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    final reset = c.resetRulePlugins();
    c.retireBootstrap();
    await Future<void>.delayed(Duration.zero);
    if (repo.requests.isNotEmpty) repo.respond([_rule('stale')]);
    await reset;
    expect(repo.requests, isEmpty);
    expect(c.snapshot.rulePlugins.enabledIds, ['original']);
  });

  for (final switchAccount in [false, true]) {
    test(
      'retiring a remote reset releases queued work (switchAccount=$switchAccount)',
      () async {
        final db = _Store()
          ..save('a', [_rule('original')])
          ..save('b', [_rule('other')]);
        final repo = _Deferred();
        final c = _open(db, repo);
        await c.loadForAccount(accountId: 'a', contextVersion: 1);
        final reset = c.resetRulePlugins();
        await Future<void>.delayed(Duration.zero);
        expect(repo.requests, hasLength(1));
        var completed = false;
        Future<void> change() async {
          if (switchAccount) {
            await c.loadForAccount(accountId: 'b', contextVersion: 2);
          } else {
            await c.setAllInstalledRulePluginsEnabled(false);
          }
          completed = true;
        }

        final next = change();
        if (!switchAccount) c.retireBootstrap();
        await Future<void>.delayed(Duration.zero);
        final beforeReply = completed;
        repo.respond([_rule('stale')]);
        await Future.wait([reset, next]);
        expect(beforeReply, isTrue);
        expect(
          c.snapshot.rulePlugins.enabledIds,
          switchAccount ? ['other'] : isEmpty,
        );
      },
    );
  }

  test(
    'manual refresh failures preserve choices until a successful retry',
    () async {
      final db = _Store()..save('a', [_rule('original')]);
      final repo = _Deferred();
      final c = _open(db, repo);
      final initial = await c.loadForAccount(accountId: 'a', contextVersion: 1);
      final empty = c.refreshManagedCommunityRules();
      repo.requests.last.complete(
        const BundledCommunitySubscriptionSeed.empty(),
      );
      expect(await empty, isFalse);
      final broken = c.refreshManagedCommunityRules();
      repo.requests.last.completeError(StateError('service unavailable'));
      await expectLater(broken, throwsStateError);
      expect(c.snapshot, same(initial));
      expect((db.values['account.a.rulePlugins'] as Map)['enabledIds'], [
        'original',
      ]);

      final retry = c.refreshManagedCommunityRules();
      repo.respond([_rule('new')]);
      expect(await retry, isTrue);
      expect(c.snapshot.rulePlugins.enabledIds, ['new']);

      // An explicit reset still restores local defaults if its server is down.
      final reset = c.resetRulePlugins();
      await Future<void>.delayed(Duration.zero);
      repo.requests.last.completeError(StateError('service unavailable'));
      await reset;
      final rules = c.snapshot.rulePlugins;
      expect(rules.enabledIds, isEmpty);
      expect(rules.customRules.map((r) => r.id), ['new']);
    },
  );

  test('reset does not apply a seed after its endpoint changes', () async {
    final db = _Store()..save('a', [_rule('original')]);
    final repo = _Deferred();
    var endpoint = 'https://one.invalid';
    final c = _open(db, repo, endpoint: () => endpoint);
    final initial = await c.loadForAccount(accountId: 'a', contextVersion: 1);
    final reset = c.resetRulePlugins();
    await Future<void>.delayed(Duration.zero);
    endpoint = 'https://two.invalid';
    repo.respond([_rule('stale')]);
    await reset;
    expect(c.snapshot, same(initial));
    expect((db.values['account.a.rulePlugins'] as Map)['enabledIds'], [
      'original',
    ]);
  });

  for (final mode in [
    'refresh',
    'reset',
    'startup',
    'empty',
    'dispose',
    'reenter',
    'newer',
  ]) {
    test(
      'a retired seed during $mode storage cannot survive reopening',
      () async {
        final db = _Store();
        if (mode != 'empty') db.save('a', [_rule('original')]);
        final previous = db.values['account.a.rulePlugins'];
        final startup = mode == 'startup' || mode == 'empty';
        final repo = _Deferred(always: startup);
        var endpoint = 'https://one.invalid';
        final publications = <SourceSnapshot>[];
        final c = _open(
          db,
          repo,
          endpoint: () => endpoint,
          publish: publications.add,
        );
        Future<SourceSnapshot> load() =>
            c.loadForAccount(accountId: 'a', contextVersion: 1);
        if (!startup) await load();
        final started = Completer<void>();
        final resume = Completer<void>();
        db.onWrite = () {
          db.onWrite = null;
          started.complete();
          return resume.future;
        };
        final pending = switch (mode) {
          'startup' || 'empty' => load().then((s) {
            expect(s.rulePlugins.enabledIds, isNot(contains('stale')));
          }),
          'reset' => c.resetRulePlugins(),
          _ => c.refreshManagedCommunityRules().then(
            (applied) => expect(applied, isFalse),
          ),
        };
        await Future<void>.delayed(Duration.zero);
        repo.respond([_rule('stale')]);
        await started.future.timeout(const Duration(seconds: 2));
        Future<SourceSnapshot>? reload;
        if (mode == 'reenter') {
          reload = load();
        } else if (mode == 'dispose') {
          c.dispose();
        } else {
          endpoint = 'https://two.invalid';
        }
        if (mode == 'newer') db.save('a', [_rule('outside')]);
        resume.complete();
        await pending;
        expect(publications, isEmpty);
        if (mode == 'empty') {
          expect(db.values['account.a.rulePlugins'], isNull);
        } else {
          final again =
              reload ??
              _open(
                db,
                _Deferred(),
              ).loadForAccount(accountId: 'a', contextVersion: 1);
          final next = (await again).rulePlugins;
          expect(next.enabledIds, [mode == 'newer' ? 'outside' : 'original']);
          if (mode != 'newer') {
            expect(db.values['account.a.rulePlugins'], previous);
          }
        }
      },
    );
  }

  test(
    'repeated bootstrap write errors preserve the prior state until retry',
    () async {
      final db = _Store()..save('a', [_rule('original')]);
      final repo = _Deferred();
      final c = _open(db, repo);
      final original = await c.loadForAccount(
        accountId: 'a',
        contextVersion: 1,
      );
      for (final fail in [true, true, false]) {
        db.failWrites = fail;
        final update = c.refreshManagedCommunityRules();
        repo.respond([_rule('fresh')]);
        if (fail) {
          await expectLater(update, throwsStateError);
          expect(c.snapshot, same(original));
          expect((db.values['account.a.rulePlugins'] as Map)['enabledIds'], [
            'original',
          ]);
        } else {
          expect(await update, isTrue);
          expect(c.snapshot.rulePlugins.enabledIds, ['fresh']);
        }
      }
    },
  );

  test('unchanged hydration does not notify listeners twice', () async {
    final db = _Store()..save('a', [_rule('original')]);
    final updates = <SourceSnapshot>[];
    final c = _open(db, _Deferred(), publish: updates.add);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    await c.setAllInstalledRulePluginsEnabled(false);
    expect(updates.single.rulePlugins.enabledIds, isEmpty);
  });

  test(
    'switching away and back cannot revive a retired endpoint request',
    () async {
      final db = _Store()..save('a', [_rule('original')]);
      final repo = _Deferred();
      var endpoint = 'https://one.invalid';
      final c = _open(db, repo, endpoint: () => endpoint);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      final old = c.refreshManagedCommunityRules();
      endpoint = 'https://two.invalid';
      c.retireBootstrap();
      endpoint = 'https://one.invalid';
      c.retireBootstrap();
      final fresh = c.refreshManagedCommunityRules();
      expect(repo.requests, hasLength(2));
      repo.respond([_rule('stale')], at: 0);
      expect(await old, isFalse);
      repo.respond([_rule('fresh')], at: 1);
      expect(await fresh, isTrue);
      expect(c.snapshot.rulePlugins.enabledIds, ['fresh']);
    },
  );

  test(
    'retirement during a real Hive write preserves the previous rules on disk',
    () async {
      final root = await Directory.systemTemp.createTemp('source-retire-');
      Hive.init(root.path);
      addTearDown(() async {
        await Hive.close();
        await root.delete(recursive: true);
      });
      const key = 'account.a.rulePlugins';
      final db = _Store()..save('a', [_rule('original')]);
      final box = await Hive.openBox<dynamic>('rules');
      await box.put(key, db.values[key]);
      var endpoint = 'https://one.invalid';
      final disk = _AfterWrite(
        HiveStore(box),
        () => endpoint = 'https://two.invalid',
      );
      final repo = _Deferred();
      final c = _open(disk, repo, endpoint: () => endpoint);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      final refresh = c.refreshManagedCommunityRules();
      repo.respond([_rule('stale')]);
      expect(await refresh, isFalse);
      await c.settleWrites();
      await box.close();
      final reopened = await Hive.openBox<dynamic>('rules');
      expect((reopened.get(key) as Map)['enabledIds'], ['original']);
    },
  );

  for (final oldVersion in [_version, _version + 1]) {
    test(
      'late bootstrap v$oldVersion cannot replace a newer request in the shared cache',
      () async {
        const base = 'https://api.example';
        final delayed = Completer<http.Response>();
        final started = Completer<void>();
        http.Response reply(String id, int version) => http.Response(
          jsonEncode({
            'version': version,
            'subscriptions': [
              {
                'name': 'managed',
                'sourceUrl': _managed,
                'rules': [_rule(id).toJson()],
              },
            ],
          }),
          200,
        );
        var calls = 0;
        final client = MockClient((request) async {
          if (++calls == 1) {
            started.complete();
            return delayed.future;
          }
          return reply('fresh', _version + 1);
        });
        addTearDown(client.close);
        final repository = BundledCommunitySubscriptionRepository(
          client: client,
        );
        final first = repository.loadSeed(backendBaseUrl: '$base/');
        await started.future;
        final current = await repository.loadSeed(
          backendBaseUrl: base,
          forceRefresh: true,
        );
        delayed.complete(reply('old', oldVersion));
        await first;
        final cached = await repository.loadSeed(backendBaseUrl: base);
        expect(calls, 2);
        expect(cached.bundles.single.rules.single.id, 'fresh');
        expect(cached, same(current));
      },
    );
  }

  test(
    'application bootstrap and account reentry publish only the active rule set',
    () async {
      const offline = ExternalServiceSettings(
        playbackBackendEnabled: false,
        mediaMetadataEnabled: false,
        tmdbEnabled: false,
        cinemetaEnabled: false,
        peerTubeEnabled: false,
        wikimediaCommonsEnabled: false,
        anilistEnabled: false,
        jikanEnabled: false,
        kitsuEnabled: false,
        bangumiEnabled: false,
        publicCollectionSyncEnabled: false,
        bilibiliSubtitleEnabled: false,
        dandanplayDanmakuEnabled: false,
        bilibiliDanmakuEnabled: false,
      );
      final root = await Directory.systemTemp.createTemp(
        'zeluna-managed-rules-',
      );
      Hive.init(root.path);
      final box = await Hive.openBox<dynamic>('anime.settings.v2');
      final cloud = FakeCloudAccountService();
      final account = await cloud.register(
        email: 'test@fixture.example',
        nickname: 'fixture',
        password: '',
        verificationCode: '',
      );
      await cloud.logout();
      final db = _Store()
        ..save('guest', [_rule('guest')], revision: _version - 1)
        ..save(account.id, [_rule('account')], revision: _version - 1);
      await box.putAll({
        'rulePlugins': db.values.remove('account.guest.rulePlugins'),
        'services': offline.toJson(),
        'account.${account.id}.services': offline.toJson(),
        ...db.values,
      });
      await box.close();

      final repo = _Deferred();
      final credentials = _EmptyCredentials();
      final container = ProviderContainer(
        overrides: [
          cloudAccountServiceProvider.overrideWithValue(cloud),
          bangumiCredentialStoreProvider.overrideWithValue(
            BangumiCredentialStore(backend: credentials),
          ),
          tmdbCredentialStoreProvider.overrideWithValue(
            TmdbCredentialStore(backend: credentials),
          ),
          sourceCatalogRepositoryProvider.overrideWithValue(const _Catalog()),
          bundledCommunitySubscriptionRepositoryProvider.overrideWithValue(
            repo,
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await Hive.close();
        await root.delete(recursive: true);
      });

      final initial = await container.read(animeControllerProvider.future);
      final controller = container.read(animeControllerProvider.notifier);
      RulePluginState current() =>
          container.read(animeControllerProvider).requireValue.rulePlugins;
      final guestScope = controller.playbackCacheScope;
      expect(initial.rulePlugins.enabledIds, ['guest']);
      await Future<void>.delayed(Duration.zero);
      expect(repo.requests, hasLength(1));
      await controller.loginAccount(email: account.email, password: '');
      expect(current().enabledIds, ['account']);
      expect(controller.playbackCacheScope, isNot(guestScope));
      expect(repo.requests, hasLength(2));
      await controller.signOutAccount();
      expect(current().enabledIds, ['guest']);
      expect(repo.requests, hasLength(3));

      final resumedScope = controller.playbackCacheScope;
      repo.respond([_rule('stale-guest')], at: 0);
      repo.respond([_rule('stale-account')], at: 1);
      await Future<void>.delayed(Duration.zero);
      expect(controller.playbackCacheScope, resumedScope);
      expect(current().enabledIds, ['guest']);
      final refreshed = Completer<void>();
      container.listen(animeControllerProvider, (_, value) {
        if (!refreshed.isCompleted &&
            value.value?.rulePlugins.communitySeedVersion == _version + 1) {
          refreshed.complete();
        }
      });
      repo.respond([_rule('guest')]);
      await refreshed.future;
      expect(current().communitySeedVersion, _version + 1);
      expect(
        controller.playbackCacheScope,
        resumedScope,
        reason: 'a metadata-only revision must not cancel playback lookups',
      );
      var revision = _version + 1;
      Future<void> update(List<RulePlugin> rules) async {
        final scope = controller.playbackCacheScope;
        final pending = controller.refreshManagedCommunityRules();
        repo.respond(rules, revision: ++revision);
        expect(await pending, isTrue);
        expect(controller.playbackCacheScope, isNot(scope));
      }

      final guest = _rule('guest');
      await update([guest.copyWith(priority: 12)]);
      await update([
        guest.copyWith(
          priority: 12,
          requestHeaders: const {'X-CDN': 'alternate'},
        ),
      ]);
      await update([guest, _rule('fresh')]);
      expect(current().enabledIds, unorderedEquals(['guest', 'fresh']));
      final saved = Hive.box<dynamic>('anime.settings.v2');
      expect(saved.get('account.${account.id}.rulePlugins')['enabledIds'], [
        'account',
      ]);
      expect(
        saved.get('rulePlugins')['enabledIds'],
        unorderedEquals(['guest', 'fresh']),
      );
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );

  testWidgets('a user-visible permission change waits for explicit approval', (
    tester,
  ) async {
    const url = 'https://community.example/list';
    final before = _rule('visible', owner: url);
    final db = _Store()..save('a', [before]);
    final repo = _Deferred();
    final c = _open(db, repo);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    c.startSubscriptionRefresh();
    repo.respond([
      _rule('visible', owner: url, host: 'other.example'),
    ], url: url);
    await tester.pump();
    final pending = c.snapshot.rulePlugins;
    expect(pending.enabledIds, isEmpty);
    expect(pending.approvedPermissionDigests, isEmpty);
    expect(
      visibleUserRules(
        pending.customRules,
        repositories: pending.repositories,
      ).single.baseUrl,
      contains('other.example'),
    );
    await c.toggleRulePlugin('visible', true);
    expect(c.snapshot.rulePlugins.enabledIds, isEmpty);
    await c.approveRulePluginPermissionsAndEnable(
      'visible',
      expectedDigest:
          pending.customRules.single.effectiveManifest.permissionDigest,
      expectedAccountContextVersion: c.contextVersion,
    );
    expect(c.snapshot.rulePlugins.enabledIds, ['visible']);
    c.dispose();
  });

  for (final mode in ['enabled', 'custom', 'disabled', 'removed']) {
    testWidgets('startup uses saved $mode state before a bootstrap timeout', (
      tester,
    ) async {
      final never = Completer<http.Response>();
      var requests = 0;
      final client = MockClient((_) {
        requests++;
        return never.future;
      });
      addTearDown(client.close);
      final local = mode == 'custom'
          ? _rule('local', owner: '')
          : _rule('kept');
      final db = _Store();
      db.save(
        'a',
        [local],
        revision: mode == 'custom' ? 0 : _version - 1,
        disabled: mode == 'disabled',
        removed: mode == 'removed',
      );
      final before = db.values['account.a.rulePlugins'];
      final c = _open(
        db,
        BundledCommunitySubscriptionRepository(client: client),
      );
      SourceSnapshot? initial;
      final done = c
          .loadForAccount(accountId: 'a', contextVersion: 1)
          .then((s) => initial = s);
      await tester.pump();
      final available = initial != null;
      final beforeRefresh = requests;
      if (available) c.startSubscriptionRefresh();
      await tester.pump(const Duration(seconds: 6));
      final state = (await done).rulePlugins;
      expect(available, isTrue);
      expect(beforeRefresh, 0);
      expect(requests, 1);
      expect(c.snapshot.rulePlugins, same(state));
      expect(db.values['account.a.rulePlugins'], same(before));
      if (mode == 'disabled' || mode == 'removed') {
        expect(state.enabledIds, isEmpty);
      } else {
        expect(state.enabledIds, [local.id]);
      }
      if (mode == 'removed') expect(state.uninstalledIds, [local.id]);
      c.dispose();
    });
  }

  for (final force in [false, true]) {
    testWidgets(
      'bootstrap stays on initial load for ${force ? "forced startup" : "a new account"}',
      (tester) async {
        final db = _Store();
        if (force) db.save('a', [_rule('existing')]);
        final repo = _Deferred(always: force);
        final c = _open(db, repo);
        var resolved = false;
        final load = c
            .loadForAccount(accountId: 'a', contextVersion: 1)
            .whenComplete(() => resolved = true);
        await tester.pump();
        expect(resolved, isFalse);
        expect(repo.requests, hasLength(1));
        repo.respond([_rule('fresh')]);
        await tester.pump();
        expect((await load).rulePlugins.enabledIds, contains('fresh'));
      },
    );
  }

  testWidgets('a cold load cannot block switching back to cached rules', (
    tester,
  ) async {
    final db = _Store()..save('b', [_rule('kept')]);
    final repo = _Deferred();
    final c = _open(db, repo);
    final cold = c.loadForAccount(accountId: 'a', contextVersion: 1);
    final canceled = expectLater(cold, throwsA(isA<AccountException>()));
    await tester.pump();
    expect(repo.requests, hasLength(1));
    SourceSnapshot? active;
    final warm = c
        .loadForAccount(accountId: 'b', contextVersion: 2)
        .then((value) => active = value);
    await tester.pump();
    final ready = active != null;
    repo.respond([_rule('stale')]);
    await tester.pump();
    await canceled;
    expect((await warm).rulePlugins.enabledIds, ['kept']);
    expect(ready, isTrue);
    expect(db.values, hasLength(1));
  });

  for (final removed in [false, true]) {
    testWidgets(
      'a refresh respects ${removed ? "all removals" : "all disabled rules"}',
      (tester) async {
        final db = _Store()
          ..save('a', [_rule('kept')], disabled: true, removed: removed);
        final repo = _Deferred();
        final c = _open(db, repo);
        await c.loadForAccount(accountId: 'a', contextVersion: 1);
        c.startSubscriptionRefresh();
        repo.respond([_rule('kept'), _rule('fresh')]);
        await tester.pump();
        final state = c.snapshot.rulePlugins;
        c.dispose();
        expect(state.enabledIds, isEmpty);
        expect(state.approvedPermissionDigests, isNot(contains('fresh')));
        if (removed) expect(state.uninstalledIds, contains('kept'));
      },
    );
  }

  testWidgets('a failed save keeps the previous revision eligible for retry', (
    tester,
  ) async {
    final db = _Store()
      ..save('a', [_rule('kept')])
      ..failWrites = true;
    final repo = _Deferred();
    final changes = <SourceSnapshot>[];
    final c = _open(db, repo, publish: changes.add);
    final initial = await c.loadForAccount(accountId: 'a', contextVersion: 1);
    c.startSubscriptionRefresh();
    repo.respond([_rule('fresh')]);
    await tester.pump();
    expect(c.snapshot, same(initial));
    expect(changes, isEmpty);
    db.failWrites = false;
    await tester.pump(const Duration(hours: 1));
    repo.respond([_rule('fresh')]);
    await tester.pump();
    expect(changes.single.rulePlugins.enabledIds, ['fresh']);
    expect((db.values['account.a.rulePlugins'] as Map)['enabledIds'], [
      'fresh',
    ]);
    c.dispose();
  });

  testWidgets('manual refresh wins over a stale check without rolling back', (
    tester,
  ) async {
    final db = _Store()..save('a', [_rule('kept')]);
    final repo = _Deferred();
    final c = _open(db, repo);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    c.startSubscriptionRefresh();
    final manual = c.refreshManagedCommunityRules();
    final again = c.refreshManagedCommunityRules();
    expect(repo.requests, hasLength(2));
    repo.respond([_rule('kept'), _rule('fresh')], revision: _version);
    await tester.pump();
    expect(await manual, isTrue);
    expect(await again, isTrue);
    repo.requests.first.complete(repo.requests.last.future);
    await tester.pump();
    final older = c.refreshManagedCommunityRules();
    repo.respond([_rule('older')], revision: _version - 1);
    await tester.pump();
    expect(await older, isFalse);
    expect(c.snapshot.rulePlugins.enabledIds, contains('fresh'));
    c.dispose();
  });

  testWidgets(
    'a renamed managed rule keeps its choices and permission boundary',
    (tester) async {
      final db = _Store()
        ..save('a', [
          _rule('enabled'),
          _rule('off'),
          _rule('removed'),
          _rule('pinned'),
        ]);
      final repo = _Deferred();
      final c = _open(db, repo);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      await c.toggleRulePlugin('off', false);
      await c.uninstallRulePlugin('removed');
      c.startSubscriptionRefresh();
      repo.respond([
        for (final id in ['enabled', 'off', 'removed', 'pinned'])
          _rule(
            '${id}2',
            host: id == 'pinned' ? 'unexpected.example' : '$id.example',
          ).copyWith(legacyIds: [id]),
      ]);
      await tester.pump();
      final state = c.snapshot.rulePlugins;
      c.dispose();
      expect(state.enabledIds, unorderedEquals(['enabled2', 'pinned']));
      expect(state.uninstalledIds, contains('removed2'));
      expect(
        state.installedIds,
        unorderedEquals(['enabled2', 'off2', 'pinned']),
      );
    },
  );

  testWidgets(
    'the managed feed does not take over an explicit disabled subscription',
    (tester) async {
      const owner = 'https://manual.example/subscription.json';
      final rule = _rule('manual', owner: owner);
      final db = _Store();
      db.values['account.a.rulePlugins'] = RulePluginState(
        communitySeedVersion: _version,
        installedIds: {rule.id},
        customRules: [rule],
        repositories: [
          RuleRepositoryRecord(
            id: 'own',
            name: 'user subscription',
            url: owner,
            autoRefresh: true,
            importedAt: DateTime.now(),
            ruleCount: 1,
          ),
        ],
      ).toJson();
      final repo = _Deferred();
      final c = _open(db, repo);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      c.startSubscriptionRefresh();
      repo.respond([_rule('other', owner: owner)], url: owner);
      await tester.pump();
      final state = c.snapshot.rulePlugins;
      c.dispose();
      expect(state.repositories.single.autoRefresh, isTrue);
      expect(state.installedIds, ['manual']);
      expect(state.enabledIds, isEmpty);
      expect(state.approvedPermissionDigests, isEmpty);
    },
  );

  testWidgets('a managed alias cannot absorb a user-owned source', (
    tester,
  ) async {
    final local = _rule('own', owner: '');
    final db = _Store()..save('a', [local]);
    final repo = _Deferred();
    final c = _open(db, repo);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    c.startSubscriptionRefresh();
    repo.respond([
      _rule(
        'alias',
        host: 'own.example',
      ).copyWith(name: 'own', updatedAt: DateTime.utc(2027)),
      _rule('via-legacy').copyWith(legacyIds: ['own']),
      _rule('valid'),
    ]);
    await tester.pump();
    final state = c.snapshot.rulePlugins;
    c.dispose();
    expect(state.enabledIds, unorderedEquals(['own', 'valid']));
    expect(
      visibleUserRules(
        state.customRules,
        repositories: state.repositories,
      ).single.id,
      'own',
    );
  });

  testWidgets(
    'concurrent automatic refreshes share one operation, then poll again',
    (tester) async {
      final db = _Store()..save('a', [_rule('kept')]);
      final repo = _Deferred();
      final changes = <SourceSnapshot>[];
      final c = _open(db, repo, publish: changes.add);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      c.startSubscriptionRefresh();
      c.startSubscriptionRefresh();
      await tester.pump(const Duration(hours: 1));
      expect(repo.requests, hasLength(1));
      repo.respond([_rule('kept'), _rule('fresh')]);
      await tester.pump();
      expect(changes, hasLength(1));
      expect(changes.single.rulePlugins.enabledIds, contains('fresh'));
      await tester.pump(const Duration(hours: 1));
      expect(repo.requests, hasLength(2));
      repo.respond([_rule('old')], revision: _version);
      await tester.pump();
      expect(changes, hasLength(1));
      expect(c.snapshot.rulePlugins.enabledIds, contains('fresh'));
      c.dispose();
    },
  );

  for (final reason in [
    'logout',
    'reenter',
    'endpoint',
    'retired',
    'dispose',
  ]) {
    testWidgets('late bootstrap response cannot publish after $reason', (
      tester,
    ) async {
      final db = _Store()
        ..save('a', [_rule('local-a')])
        ..save('b', [_rule('local-b')]);
      final before = Map.of(db.values);
      final repo = _Deferred();
      final changes = <SourceSnapshot>[];
      String? base = 'https://api.example';
      var retired = false;
      final c = _open(
        db,
        repo,
        publish: changes.add,
        endpoint: () => base,
        isCurrent: (_) => !retired,
      );
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      c.startSubscriptionRefresh();
      expect(repo.requests, hasLength(1));
      switch (reason) {
        case 'logout':
          await c.loadForAccount(accountId: 'b', contextVersion: 2);
        case 'reenter':
          await c.loadForAccount(accountId: 'b', contextVersion: 2);
          await c.loadForAccount(accountId: 'a', contextVersion: 3);
        case 'endpoint':
          base = 'https://other.example';
        case 'retired':
          retired = true;
        case 'dispose':
          c.dispose();
      }
      repo.respond([_rule('stale')]);
      await tester.pump();
      expect(changes, isEmpty);
      expect(db.values, before);
      c.dispose();
    });
  }

  testWidgets(
    'automatic seed updates preserve in-flight choices and user-owned rules',
    (tester) async {
      final rules = [_rule('disabled'), _rule('removed'), _rule('regular')];
      final db = _Store()..save('a', rules);
      final repo = _Deferred();
      final c = _open(db, repo);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      c.startSubscriptionRefresh();
      await c.toggleRulePlugin('disabled', false);
      await c.uninstallRulePlugin('removed');
      final own = _rule('local', owner: '');
      await c.importSelectedRulePlugins(
        repositoryName: 'clipboard',
        rules: [own],
        enable: true,
      );
      final update = _rule('regular').copyWith(version: '2.0', name: 'updated');
      repo.respond([
        rules.first,
        rules[1],
        update,
        _rule('local', host: 'different.example'),
      ]);
      await tester.pump();
      final state = c.snapshot.rulePlugins;
      expect(state.enabledIds, isNot(contains('disabled')));
      expect(state.uninstalledIds, contains('removed'));
      expect(state.installedIds, isNot(contains('removed')));
      expect(state.enabledIds, containsAll(['regular', 'local']));
      expect(
        state.customRules.singleWhere((r) => r.id == 'regular').version,
        '2.0',
      );
      final kept = state.customRules.singleWhere((r) => r.id == 'local');
      expect(kept.managedInternal, isFalse);
      expect(kept.baseUrl, own.baseUrl);
      expect(kept.effectiveManifest.sourceRepository, isEmpty);
      c.dispose();
    },
  );

  testWidgets(
    'a managed revision cannot silently extend existing permissions',
    (tester) async {
      final domain = _rule('domain');
      final script = _rule('script');
      final db = _Store()..save('a', [domain, script]);
      final repo = _Deferred();
      final c = _open(db, repo);
      final initial = await c.loadForAccount(accountId: 'a', contextVersion: 1);
      c.startSubscriptionRefresh();
      repo.respond([
        _rule('domain', host: 'different.example'),
        script.copyWith(
          permissionManifest: script.effectiveManifest.copyWith(
            javascript: true,
          ),
        ),
      ]);
      await tester.pump();
      final state = c.snapshot.rulePlugins;
      expect(
        state.approvedPermissionDigests,
        initial.rulePlugins.approvedPermissionDigests,
      );
      expect(state.enabledIds, containsAll(['domain', 'script']));
      expect(
        state.customRules.singleWhere((r) => r.id == 'domain').baseUrl,
        domain.baseUrl,
      );
      expect(
        state.customRules
            .singleWhere((r) => r.id == 'script')
            .effectiveManifest
            .javascript,
        isFalse,
      );
      c.dispose();
    },
  );
}

SourceController _open(
  BatchStore db,
  BundledCommunitySubscriptionRepository repo, {
  String? Function()? endpoint,
  bool Function(int)? isCurrent,
  void Function(SourceSnapshot)? publish,
}) {
  final client = MockClient((_) async => http.Response('', 503));
  addTearDown(client.close);
  final c = SourceController(
    storage: db,
    importer: RuleImporter(client: client),
    isContextCurrent: isCurrent,
    catalogRepository: const _Catalog(),
    sourceRuleBridge: const SourceRuleBridge(),
    publishSnapshot: publish ?? (_) {},
    communitySubscriptions: repo,
    resolveBootstrapEndpoint: endpoint ?? () => 'https://api.example',
  );
  addTearDown(c.dispose);
  return c;
}

RulePlugin _rule(String id, {String? host, String owner = _managed}) {
  final url = 'https://${host ?? '$id.example'}/api.php/provide/vod';
  final rule = RulePlugin(
    id: id,
    name: id,
    version: '1.0',
    source: RuleSourceKind.custom,
    contentType: RuleContentType.anime,
    engine: 'tvbox-json-api',
    updatedAt: DateTime.utc(2026, 12, 1),
    qualityScore: 80,
    tags: const [],
    baseUrl: url,
    searchUrl: url,
    searchable: true,
    quickSearch: true,
    filterable: false,
    managedInternal: owner == _managed,
  );
  return rule.copyWith(
    permissionManifest: rule.effectiveManifest.copyWith(
      sourceRepository: owner,
    ),
  );
}

final class _EmptyCredentials implements CredentialBackend {
  @override
  Future<void> delete(String key) async {}
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String value) async {}
}

final class _AfterWrite implements BatchStore {
  _AfterWrite(this.store, this.onWrite);

  final BatchStore store;
  final void Function() onWrite;

  @override
  Object? get(String key) => store.get(key);

  @override
  Future<void> putAll(Map<String, Object?> values) async {
    await store.putAll(values);
    onWrite();
  }
}

final class _Store implements BatchStore {
  final values = <String, Object?>{};
  bool failWrites = false;
  Future<void> Function()? onWrite;
  void save(
    String account,
    List<RulePlugin> rules, {
    int revision = _version,
    bool disabled = false,
    bool removed = false,
  }) {
    final ids = rules.map((r) => r.id).toSet();
    values['account.$account.rulePlugins'] = RulePluginState(
      installedIds: removed ? {} : ids,
      enabledIds: disabled || removed ? {} : ids,
      uninstalledIds: removed ? ids : {},
      customRules: rules,
      repositories: [
        if (rules.first.managedInternal)
          RuleRepositoryRecord(
            id: 'fixture',
            name: 'managed',
            url: _managed,
            importedAt: DateTime.utc(2026, 12, 1),
            ruleCount: rules.length,
            autoRefresh: false,
            managedInternal: true,
          ),
      ],
      communitySeedVersion: revision,
      approvedPermissionDigests: {
        for (final r in rules) r.id: r.effectiveManifest.permissionDigest,
      },
    ).toJson();
  }

  @override
  Object? get(String key) => values[key];
  @override
  Future<void> putAll(Map<String, Object?> entries) async {
    if (failWrites) throw StateError('storage unavailable');
    values.addAll(entries);
    if (onWrite case final callback?) await callback();
  }
}

final class _Catalog extends SourceCatalogRepository {
  const _Catalog();
  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}

final class _Deferred extends BundledCommunitySubscriptionRepository {
  _Deferred({this.always = false});
  final bool always;
  @override
  bool get alwaysFetchOnStartup => always;
  final requests = <Completer<BundledCommunitySubscriptionSeed>>[];
  @override
  Future<BundledCommunitySubscriptionSeed> loadSeed({
    String? backendBaseUrl,
    http.Client? client,
    bool forceRefresh = false,
  }) {
    final c = Completer<BundledCommunitySubscriptionSeed>();
    requests.add(c);
    return c.future;
  }

  void respond(
    List<RulePlugin> rules, {
    int revision = _version + 1,
    int? at,
    String url = _managed,
  }) {
    requests[at ?? requests.length - 1].complete(
      BundledCommunitySubscriptionSeed(
        version: revision,
        generatedAt: DateTime.utc(2026, 12, 1),
        bundles: [
          RuleImportBundle(
            name: 'managed',
            sourceUrl: url,
            managedInternal: url == _managed,
            rules: rules,
          ),
        ],
      ),
    );
  }
}
