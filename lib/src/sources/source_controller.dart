import 'dart:async';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../rules/bundled_community_subscriptions.dart';
import '../rules/rule_importer.dart';
import '../rules/rule_models.dart';
import '../rules/rule_plugin_repository.dart';
import '../rules/rule_security.dart';
import 'source_catalog_models.dart';
import 'source_catalog_repository.dart';
import 'source_rule_bridge.dart';

abstract interface class SourceStorage {
  Object? get(String key);

  Future<void> put(String key, Object? value);
}

final class HiveSourceStorage implements SourceStorage {
  const HiveSourceStorage(this._box);

  final Box<dynamic> _box;

  @override
  Object? get(String key) => _box.get(key);

  @override
  Future<void> put(String key, Object? value) => _box.put(key, value);
}

typedef SourceSnapshotPublisher = void Function(SourceSnapshot snapshot);

final class SourceSnapshot {
  const SourceSnapshot({
    this.rulePlugins = const RulePluginState(),
    this.sourceCatalog = const SourceCatalogState(),
  });

  final RulePluginState rulePlugins;
  final SourceCatalogState sourceCatalog;

  SourceSnapshot copyWith({
    RulePluginState? rulePlugins,
    SourceCatalogState? sourceCatalog,
  }) => SourceSnapshot(
    rulePlugins: rulePlugins ?? this.rulePlugins,
    sourceCatalog: sourceCatalog ?? this.sourceCatalog,
  );
}

final class RuleRepositoryRefreshResult {
  const RuleRepositoryRefreshResult({
    required this.repositoryCount,
    required this.refreshedCount,
    required this.failedCount,
    required this.ruleCount,
  });

  final int repositoryCount;
  final int refreshedCount;
  final int failedCount;
  final int ruleCount;

  bool get hasRemoteRepositories => repositoryCount > 0;
}

enum RuleHealthStatus { healthy, slow, unreachable }

final class RuleHealthProbeResult {
  const RuleHealthProbeResult({
    required this.ruleId,
    required this.ruleName,
    required this.status,
    this.latencyMs,
    this.statusCode,
    this.error,
    this.probeGeneration,
    this.accountId,
    this.contextVersion,
  });

  final String ruleId;
  final String ruleName;
  final RuleHealthStatus status;
  final int? latencyMs;
  final int? statusCode;
  final String? error;
  final int? probeGeneration;
  final String? accountId;
  final int? contextVersion;

  bool get isHealthy => status == RuleHealthStatus.healthy;
  bool get shouldDisable => status == RuleHealthStatus.unreachable;

  String get label {
    if (latencyMs != null && status == RuleHealthStatus.healthy) {
      return '${latencyMs}ms 正常';
    }
    if (latencyMs != null && status == RuleHealthStatus.slow) {
      return '${latencyMs}ms 慢速';
    }
    return '不可达';
  }
}

typedef RuleHealthProbe =
    Future<RuleHealthProbeResult> Function(RulePlugin rule, Duration timeout);

/// Owns account-scoped rule inventory, permissions, source-catalog state,
/// ordered persistence, repository imports, and guarded source hydration.
///
/// Network imports finish outside the mutation queue. Their captured account
/// scope is checked again before applying, so a slow old-account request can
/// never write into the newly selected account.
final class SourceController {
  SourceController({
    required SourceStorage storage,
    required SourceCatalogRepository catalogRepository,
    required SourceRuleBridge sourceRuleBridge,
    required SourceSnapshotPublisher publishSnapshot,
    RuleImporter importer = const RuleImporter(),
    BundledCommunitySubscriptionRepository? communitySubscriptions,
    String? Function()? resolveBootstrapEndpoint,
    http.Client Function()? bootstrapHttpClient,
    RuleHealthProbe? ruleHealthProbe,
    DateTime Function()? now,
  }) : _storage = storage,
       _catalogRepository = catalogRepository,
       _sourceRuleBridge = sourceRuleBridge,
       _publishSnapshot = publishSnapshot,
       _importer = importer,
       _communitySubscriptions = communitySubscriptions,
       _resolveBootstrapEndpoint = resolveBootstrapEndpoint,
       _bootstrapHttpClient = bootstrapHttpClient,
       _ruleHealthProbe = ruleHealthProbe ?? _defaultRuleHealthProbe,
       _now = now ?? DateTime.now;

  final SourceStorage _storage;
  final SourceCatalogRepository _catalogRepository;
  final SourceRuleBridge _sourceRuleBridge;
  final SourceSnapshotPublisher _publishSnapshot;
  final RuleImporter _importer;
  final BundledCommunitySubscriptionRepository? _communitySubscriptions;
  final String? Function()? _resolveBootstrapEndpoint;
  final http.Client Function()? _bootstrapHttpClient;
  final RuleHealthProbe _ruleHealthProbe;
  final DateTime Function() _now;
  static const _subscriptionRefreshInterval = Duration(hours: 6);

  SourceSnapshot _snapshot = const SourceSnapshot();
  String? _accountId;
  var _contextVersion = 0;
  var _loaded = false;
  var _loadVersion = 0;
  var _hydrationVersion = 0;
  Future<void> _mutationQueue = Future<void>.value();
  Timer? _subscriptionRefreshTimer;
  final Map<String, RuleHealthProbeResult> _lastRuleHealth =
      <String, RuleHealthProbeResult>{};
  int _ruleHealthProbeGeneration = 0;

  SourceSnapshot get snapshot => _snapshot;
  String? get accountId => _accountId;
  int get contextVersion => _contextVersion;
  bool get isLoaded => _loaded;
  Map<String, RuleHealthProbeResult> get lastRuleHealth =>
      Map.unmodifiable(_lastRuleHealth);

  Future<void> settleWrites() => _mutationQueue;

  /// Probes enabled, natively executable rules with a small bounded pool.
  /// Results are kept in memory for the management page and never include
  /// credentials or playback URLs.
  Future<List<RuleHealthProbeResult>> probeEnabledRulePlugins({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) async {
    final generation = ++_ruleHealthProbeGeneration;
    final probeAccountId = _accountId;
    final probeContextVersion = _contextVersion;
    final probeScopeVersion = _loadVersion;
    final current = _snapshot.rulePlugins;
    final repository = repositoryFor(current);
    final visibleRules = visibleUserRules(
      repository.installedRules(current),
      repositories: current.repositories,
    );
    final rules = visibleRules
        .where(
          (rule) =>
              current.isEnabled(rule.id) &&
              rule.searchable &&
              rule.canResolveNatively &&
              !isSpecialtyAdultProvider(
                rule.id,
                rule.name,
                rule.name,
                rule.baseUrl,
              ),
        )
        .toList(growable: false);
    if (rules.isEmpty) {
      _lastRuleHealth.clear();
      return const <RuleHealthProbeResult>[];
    }
    final results = List<RuleHealthProbeResult?>.filled(rules.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        if (generation != _ruleHealthProbeGeneration) return;
        final index = next++;
        if (index >= rules.length) return;
        RuleHealthProbeResult result;
        try {
          result = await _ruleHealthProbe(rules[index], timeout);
        } catch (error) {
          result = RuleHealthProbeResult(
            ruleId: rules[index].id,
            ruleName: rules[index].name,
            status: RuleHealthStatus.unreachable,
            error: error.toString(),
          );
        }
        results[index] = result;
      }
    }

    final workerCount = concurrency < 1
        ? 1
        : (concurrency > rules.length ? rules.length : concurrency);
    await Future.wait(
      List<Future<void>>.generate(workerCount, (_) => worker()),
    );
    if (generation != _ruleHealthProbeGeneration ||
        probeScopeVersion != _loadVersion ||
        !_isCurrent(probeAccountId, probeContextVersion)) {
      return const <RuleHealthProbeResult>[];
    }
    final completed = results
        .whereType<RuleHealthProbeResult>()
        .map(
          (result) => RuleHealthProbeResult(
            ruleId: result.ruleId,
            ruleName: result.ruleName,
            status: result.status,
            latencyMs: result.latencyMs,
            statusCode: result.statusCode,
            error: result.error,
            probeGeneration: generation,
            accountId: probeAccountId,
            contextVersion: probeContextVersion,
          ),
        )
        .toList();
    _lastRuleHealth
      ..clear()
      ..addEntries(completed.map((result) => MapEntry(result.ruleId, result)));
    return List<RuleHealthProbeResult>.unmodifiable(completed);
  }

  /// Requests cancellation of the current health batch. An in-flight HTTP
  /// request is still bounded by its per-rule timeout, while queued probes do
  /// not start after this call.
  void cancelRuleHealthProbe() => _ruleHealthProbeGeneration++;

  Future<int> disableFailedRulePlugins(
    Iterable<RuleHealthProbeResult> results,
  ) async {
    final materialized = results.toList(growable: false);
    if (materialized.any(
      (result) =>
          result.probeGeneration != null &&
          (result.probeGeneration != _ruleHealthProbeGeneration ||
              result.accountId != _accountId ||
              result.contextVersion != _contextVersion),
    )) {
      return 0;
    }
    final ids = materialized
        .where((result) => result.shouldDisable)
        .map((result) => result.ruleId)
        .toSet();
    if (ids.isEmpty) return 0;
    await setInstalledRulePluginsEnabled(ids, false);
    return ids.length;
  }

  // Friendly names for callers outside the source domain.
  Future<List<RuleHealthProbeResult>> checkRuleHealth({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) => probeEnabledRulePlugins(timeout: timeout, concurrency: concurrency);

  Future<int> disableFailedRules(Iterable<RuleHealthProbeResult> results) =>
      disableFailedRulePlugins(results);

  Future<bool> refreshManagedCommunityRules() async {
    final communitySubscriptions = _communitySubscriptions;
    if (communitySubscriptions == null || !_loaded) return false;
    final scope = _scope();
    final seed = await _loadBootstrapSeed(
      communitySubscriptions,
      forceRefresh: true,
    );
    if (seed.isEmpty || !_isCurrent(scope.accountId, scope.contextVersion)) {
      return false;
    }
    await _mutate(scope, () async {
      if (!_isCurrent(scope.accountId, scope.contextVersion)) return;
      final current = _snapshot.rulePlugins;
      final updated = _applyCommunitySubscriptionSeed(
        current,
        seed,
        refreshExisting: true,
      );
      await _replaceRulePlugins(scope, updated);
    });
    return _isCurrent(scope.accountId, scope.contextVersion);
  }

  RulePluginRepository repositoryFor(RulePluginState state) =>
      RulePluginRepository(extraRules: state.customRules);

  Future<SourceSnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) {
    _subscriptionRefreshTimer?.cancel();
    final loadVersion = ++_loadVersion;
    _ruleHealthProbeGeneration++;
    _lastRuleHealth.clear();
    return _enqueue(() async {
      _loaded = false;
      _accountId = accountId;
      _contextVersion = contextVersion;
      _hydrationVersion++;

      var rulePlugins = _restoreRulePlugins(
        _storage.get(
          AccountController.settingsKeyFor(accountId, 'rulePlugins'),
        ),
      );
      var seededCommunity = false;
      final communitySubscriptions = _communitySubscriptions;
      if (communitySubscriptions != null &&
          (rulePlugins.communitySeedVersion <
                  currentCommunitySubscriptionSeedVersion ||
              communitySubscriptions.alwaysFetchOnStartup)) {
        BundledCommunitySubscriptionSeed seed;
        try {
          seed = await _loadBootstrapSeed(communitySubscriptions);
        } catch (_) {
          seed = const BundledCommunitySubscriptionSeed.empty();
        }
        if (!seed.isEmpty && rulePlugins.communitySeedVersion < seed.version) {
          rulePlugins = _applyCommunitySubscriptionSeed(rulePlugins, seed);
          seededCommunity = true;
        }
      }
      final enabledOverrides = _enabledOverridesFromJson(
        _storage.get(
          AccountController.settingsKeyFor(accountId, 'sourceEnabled'),
        ),
      );
      SourceCatalogState loadedCatalog;
      try {
        loadedCatalog = await _catalogRepository.loadCatalog(
          enabledOverrides: enabledOverrides,
        );
      } catch (error) {
        loadedCatalog = SourceCatalogState.failed(error);
      }
      if (loadVersion != _loadVersion ||
          _accountId != accountId ||
          _contextVersion != contextVersion) {
        throw const AccountException('账号已切换，请重新打开线路管理');
      }
      if (seededCommunity) {
        await _storage.put(
          AccountController.settingsKeyFor(accountId, 'rulePlugins'),
          rulePlugins.toJson(),
        );
      }
      final bridge = _sourceRuleBridge.build(loadedCatalog);
      _snapshot = SourceSnapshot(
        rulePlugins: rulePlugins,
        sourceCatalog: bridge.attachTo(loadedCatalog),
      );
      _loaded = true;
      return _snapshot;
    });
  }

  /// Start only after the owner has published the loaded account snapshot.
  void startSubscriptionRefresh() {
    _subscriptionRefreshTimer?.cancel();
    final scope = _scope();
    void refreshDue({required bool periodic}) {
      if (!_isCurrent(scope.accountId, scope.contextVersion)) return;
      unawaited(
        _syncRemoteBootstrapIfNewer(
          scope,
          forceRefresh: periodic,
        ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
      unawaited(
        _refreshRuleRepositories(
          scope,
          dueOnly: true,
        ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }

    _subscriptionRefreshTimer = Timer.periodic(
      const Duration(hours: 1),
      (_) => refreshDue(periodic: true),
    );
    // The account load may just have fetched this seed. Reuse that response
    // now, but don't let it hide a newer server revision for the entire run.
    refreshDue(periodic: false);
  }

  void dispose() {
    _subscriptionRefreshTimer?.cancel();
    _ruleHealthProbeGeneration++;
    _lastRuleHealth.clear();
    _loaded = false;
    _loadVersion++;
  }

  Future<void> installRulePlugin(String id) {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      final repository = repositoryFor(current);
      final rule = repository.byId(id);
      final installed = {...current.installedIds, id};
      final enabled = {...current.enabledIds};
      if (rule != null &&
          rule.canResolveNatively &&
          repository.canEnableRule(rule, current)) {
        enabled.add(id);
      }
      await _replaceRulePlugins(
        scope,
        current.copyWith(
          installedIds: installed,
          enabledIds: enabled,
          uninstalledIds: {...current.uninstalledIds}..remove(id),
        ),
      );
    });
  }

  Future<void> uninstallRulePlugin(String id) {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      final installed = {...current.installedIds}..remove(id);
      final enabled = {...current.enabledIds}..remove(id);
      final approvals = {...current.approvedPermissionDigests}..remove(id);
      await _replaceRulePlugins(
        scope,
        current.copyWith(
          installedIds: installed,
          enabledIds: enabled,
          approvedPermissionDigests: approvals,
          uninstalledIds: {...current.uninstalledIds, id},
        ),
      );
    });
  }

  Future<void> toggleRulePlugin(String id, bool enabled) {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      if (!current.installedIds.contains(id)) return;
      final enabledIds = {...current.enabledIds};
      if (enabled) {
        final repository = repositoryFor(current);
        final rule = repository.byId(id);
        if (rule == null || !repository.canEnableRule(rule, current)) return;
        enabledIds.add(id);
      } else {
        enabledIds.remove(id);
      }
      await _replaceRulePlugins(
        scope,
        current.copyWith(enabledIds: enabledIds),
      );
    });
  }

  Future<void> approveRulePluginPermissionsAndEnable(String id) {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      if (!current.installedIds.contains(id)) return;
      final rule = repositoryFor(current).byId(id);
      if (rule == null || !rule.canResolveNatively) return;
      final approvals = {...current.approvedPermissionDigests};
      if (rule.effectiveManifest.requiresApproval) {
        approvals[id] = rule.effectiveManifest.permissionDigest;
      }
      await _replaceRulePlugins(
        scope,
        current.copyWith(
          enabledIds: {...current.enabledIds, id},
          approvedPermissionDigests: approvals,
        ),
      );
    });
  }

  Future<void> setInstalledRulePluginsEnabled(
    Iterable<String> ids,
    bool enabled,
  ) {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      final targets = ids.toSet().intersection(current.installedIds);
      if (targets.isEmpty) return;
      final enabledIds = {...current.enabledIds};
      if (enabled) {
        enabledIds.addAll(targets);
      } else {
        enabledIds.removeAll(targets);
      }
      await _replaceRulePlugins(
        scope,
        current.copyWith(enabledIds: enabledIds),
      );
    });
  }

  Future<RuleRepositoryRefreshResult> refreshRuleRepositories() =>
      _refreshRuleRepositories(_scope(), dueOnly: false);

  Future<RuleRepositoryRefreshResult> _refreshRuleRepositories(
    ({String? accountId, int contextVersion}) scope, {
    required bool dueOnly,
  }) async {
    if (!dueOnly) {
      await _mutate(scope, () async {
        final current = _snapshot.rulePlugins;
        final updated = _installNewRecommendedRules(current);
        if (!identical(current, updated)) {
          await _replaceRulePlugins(scope, updated);
        }
      });
    }
    _ensureScope(scope);
    final cutoff = _now().subtract(_subscriptionRefreshInterval);
    final repositories = [
      for (final record in _snapshot.rulePlugins.repositories)
        if (record.url.trim().isNotEmpty &&
            (!dueOnly ||
                (record.autoRefresh && !record.importedAt.isAfter(cutoff))))
          record,
    ];
    var refreshedCount = 0;
    var failedCount = 0;
    var ruleCount = 0;
    for (final repository in repositories) {
      _ensureScope(scope);
      try {
        final bundle = await _importer.importFromUrl(repository.url);
        final result = await _importRuleBundle(
          bundle,
          scope: scope,
          refreshing: repository,
        );
        refreshedCount++;
        ruleCount += result.installedCount;
      } on AccountException {
        rethrow;
      } catch (_) {
        failedCount++;
      }
    }
    return RuleRepositoryRefreshResult(
      repositoryCount: repositories.length,
      refreshedCount: refreshedCount,
      failedCount: failedCount,
      ruleCount: ruleCount,
    );
  }

  Future<void> setAllInstalledRulePluginsEnabled(bool enabled) async {
    final scope = _scope();
    final hydration = await _mutate(scope, () async {
      final currentRules = _snapshot.rulePlugins;
      final currentCatalog = _snapshot.sourceCatalog;
      final rulePlugins = _normalizeRulePlugins(
        currentRules.copyWith(
          enabledIds: enabled ? {...currentRules.installedIds} : <String>{},
        ),
      );
      final toggledCatalog = currentCatalog.copyWith(
        sources: [
          for (final source in currentCatalog.sources)
            currentCatalog.playbackRuleCountFor(source.id) > 0 ||
                    _sourceRuleBridge.mayContributePlaybackRules(source)
                ? source.copyWith(enabled: enabled)
                : source,
        ],
        loadError: currentCatalog.loadError,
      );
      final bridge = _sourceRuleBridge.build(toggledCatalog);
      final sourceCatalog = bridge.attachTo(toggledCatalog);
      final hydrationVersion = ++_hydrationVersion;
      _publish(
        _snapshot.copyWith(
          rulePlugins: rulePlugins,
          sourceCatalog: sourceCatalog,
        ),
      );
      await _storage.put(
        AccountController.settingsKeyFor(scope.accountId, 'rulePlugins'),
        rulePlugins.toJson(),
      );
      await _storage.put(
        AccountController.settingsKeyFor(scope.accountId, 'sourceEnabled'),
        sourceCatalog.enabledById,
      );
      return (catalog: toggledCatalog, version: hydrationVersion);
    });
    await _hydrateAndApply(hydration.catalog, hydration.version, scope);
  }

  Future<void> resetRulePlugins() {
    final scope = _scope();
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      final defaults = RulePluginRepository(
        extraRules: current.customRules,
      ).defaultState();
      var restored = defaults.copyWith(
        customRules: current.customRules,
        repositories: current.repositories,
        communitySeedVersion: current.communitySeedVersion,
      );
      final communitySubscriptions = _communitySubscriptions;
      if (communitySubscriptions != null) {
        BundledCommunitySubscriptionSeed seed;
        try {
          seed = await _loadBootstrapSeed(
            communitySubscriptions,
            forceRefresh: true,
          );
        } catch (_) {
          seed = const BundledCommunitySubscriptionSeed.empty();
        }
        if (!seed.isEmpty) {
          restored = _applyCommunitySubscriptionSeed(
            restored,
            seed,
            respectUninstalled: false,
            forceEnableSeeded: true,
          );
        }
      }
      await _replaceRulePlugins(scope, restored);
    });
  }

  Future<RuleImportResult> importRuleRepositoryUrl(String url) async {
    final scope = _scope();
    final bundle = await _importer.importFromUrl(url);
    _ensureScope(scope);
    return _importRuleBundle(bundle, scope: scope);
  }

  Future<RuleImportResult> importRuleRepositoryText(String text) {
    final scope = _scope();
    final bundle = _importer.importFromText(text);
    return _importRuleBundle(bundle, scope: scope);
  }

  Future<RuleImportResult> importSelectedRulePlugins({
    required String repositoryName,
    required List<RulePlugin> rules,
    String sourceUrl = '',
    bool enable = false,
  }) {
    final scope = _scope();
    return _importRuleBundle(
      RuleImportBundle(
        name: repositoryName,
        rules: List<RulePlugin>.unmodifiable(rules),
        sourceUrl: sourceUrl,
      ),
      scope: scope,
      enable: enable,
    );
  }

  Future<void> toggleVideoSource(String id, bool enabled) =>
      setVideoSourcesEnabled({id}, enabled);

  Future<void> setVideoSourcesEnabled(
    Iterable<String> ids,
    bool enabled,
  ) async {
    final scope = _scope();
    final hydration = await _mutate(scope, () async {
      final current = _snapshot.sourceCatalog;
      final sourceIds = ids.toSet();
      if (sourceIds.isEmpty ||
          !current.sources.any((source) => sourceIds.contains(source.id))) {
        return null;
      }
      final toggledCatalog = current.copyWith(
        sources: [
          for (final source in current.sources)
            sourceIds.contains(source.id)
                ? source.copyWith(enabled: enabled)
                : source,
        ],
        loadError: current.loadError,
      );
      final bridge = _sourceRuleBridge.build(toggledCatalog);
      final sourceCatalog = bridge.attachTo(toggledCatalog);
      final hydrationVersion = ++_hydrationVersion;
      _publish(_snapshot.copyWith(sourceCatalog: sourceCatalog));
      await _storage.put(
        AccountController.settingsKeyFor(scope.accountId, 'sourceEnabled'),
        sourceCatalog.enabledById,
      );
      return (catalog: toggledCatalog, version: hydrationVersion);
    });
    if (hydration == null) return;
    await _hydrateAndApply(hydration.catalog, hydration.version, scope);
  }

  Future<RuleImportResult> _importRuleBundle(
    RuleImportBundle bundle, {
    required ({String? accountId, int contextVersion}) scope,
    bool enable = false,
    RuleRepositoryRecord? refreshing,
  }) async {
    _ensureScope(scope);
    final sourceUrl = bundle.sourceUrl.trim();
    final importedBundle = sourceUrl.isNotEmpty
        ? RuleImportBundle(
            name: bundle.name,
            sourceUrl: bundle.sourceUrl,
            managedInternal: bundle.managedInternal,
            rules: bundle.rules
                .where(
                  (rule) => !isSpecialtyAdultProvider(
                    rule.id,
                    rule.name,
                    rule.name,
                    rule.baseUrl,
                  ),
                )
                .toList(growable: false),
          )
        : bundle;
    // A refresh with only rejected entries still has to replace the prior
    // subscription so stale adult rules cannot survive indefinitely. A new
    // all-rejected import remains a no-op and does not create an empty record.
    if (importedBundle.rules.isEmpty && refreshing == null) {
      return RuleImportResult(
        repositoryName: bundle.name,
        ruleCount: 0,
        installedCount: 0,
      );
    }
    return _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      final recordId = sourceUrl.isEmpty
          ? 'clipboard:${_stableRuleBundleId(bundle)}'
          : 'url:${_stableRuleRepositoryId(sourceUrl)}';
      final previous = current.repositories
          .where(
            (record) =>
                record.id == recordId ||
                (sourceUrl.isNotEmpty && record.url.trim() == sourceUrl),
          )
          .firstOrNull;
      if (refreshing != null && !identical(previous, refreshing)) {
        throw StateError('订阅已被更新，请重新刷新');
      }
      bool belongsToRepository(RulePlugin rule) =>
          sourceUrl.isNotEmpty &&
          (rule.permissionManifest?.sourceRepository ??
                  rule.effectiveManifest.sourceRepository) ==
              (previous?.url.trim() ?? sourceUrl);
      final subscribed =
          sourceUrl.isNotEmpty && (enable || previous?.autoRefresh == true);
      final replaceSubscription = subscribed && (enable || refreshing != null);
      final prior = {for (final rule in current.customRules) rule.id: rule};
      final importedRules = [
        for (final rule in importedBundle.rules)
          // Refresh cannot take over a rule owned by another subscription or
          // add unselected entries to a legacy, install-only repository.
          if (refreshing == null ||
              (prior[rule.id] == null
                  ? subscribed
                  : belongsToRepository(prior[rule.id]!)))
            rule.copyWith(
              permissionManifest: rule.effectiveManifest.copyWith(
                sourceRepository: sourceUrl,
                contentHash: '',
                trustLevel: RuleTrustLevel.untrusted,
              ),
            ),
      ];
      final removedIds = <String>{
        if (replaceSubscription)
          for (final rule in current.customRules)
            if (belongsToRepository(rule)) rule.id,
      };
      final existing = {...prior}
        ..removeWhere((id, _) => removedIds.contains(id));
      for (final rule in importedRules) {
        existing[rule.id] = rule;
        removedIds.remove(rule.id);
      }
      final mergedCustomRules = existing.values.toList(growable: false);
      final mergedRepository = RulePluginRepository(
        extraRules: mergedCustomRules,
      );
      final matches = mergedRepository.byIds(
        importedRules.map((rule) => rule.id),
      );
      final effectiveRuleIds = <String>{};
      final approvals = {...current.approvedPermissionDigests};
      final approvedIds = <String>{};
      for (final rule in importedRules) {
        final effectiveRule = matches[rule.id];
        if (effectiveRule == null) continue;
        effectiveRuleIds.add(effectiveRule.id);
        final manifest = effectiveRule.effectiveManifest;
        if (enable &&
            effectiveRule.canResolveNatively &&
            manifest.permissionDigest ==
                rule.effectiveManifest.permissionDigest) {
          approvals[effectiveRule.id] = manifest.permissionDigest;
          approvedIds.add(effectiveRule.id);
        }
      }
      if (refreshing != null) {
        effectiveRuleIds.removeAll(current.uninstalledIds);
      }
      final repositoryRecord = RuleRepositoryRecord(
        id: recordId,
        name: bundle.name,
        url: sourceUrl,
        importedAt: _now(),
        ruleCount: effectiveRuleIds.length,
        autoRefresh: subscribed,
      );
      final repositories = [
        repositoryRecord,
        ...current.repositories.where((record) => !identical(record, previous)),
      ];
      await _replaceRulePlugins(
        scope,
        current.copyWith(
          installedIds: {
            ...current.installedIds.difference(removedIds),
            ...effectiveRuleIds,
          },
          enabledIds: {
            ...current.enabledIds.difference(removedIds),
            ...approvedIds,
          },
          approvedPermissionDigests: approvals,
          customRules: mergedCustomRules,
          repositories: repositories,
        ),
      );
      return RuleImportResult(
        repositoryName: bundle.name,
        ruleCount: importedBundle.rules.length,
        installedCount: effectiveRuleIds.length,
        enabledCount: _snapshot.rulePlugins.enabledIds
            .intersection(approvedIds)
            .length,
      );
    });
  }

  Future<void> _hydrateAndApply(
    SourceCatalogState catalog,
    int hydrationVersion,
    ({String? accountId, int contextVersion}) scope,
  ) async {
    if (!_isCurrent(scope.accountId, scope.contextVersion) ||
        hydrationVersion != _hydrationVersion) {
      return;
    }
    final hydrated = await _sourceRuleBridge.buildHydrated(catalog);
    if (!_isCurrent(scope.accountId, scope.contextVersion) ||
        hydrationVersion != _hydrationVersion) {
      return;
    }
    await _mutate(scope, () async {
      if (hydrationVersion != _hydrationVersion) return;
      _publish(
        _snapshot.copyWith(
          sourceCatalog: hydrated.attachTo(_snapshot.sourceCatalog),
        ),
      );
    });
  }

  Future<void> _replaceRulePlugins(
    ({String? accountId, int contextVersion}) scope,
    RulePluginState value,
  ) async {
    final normalized = _normalizeRulePlugins(value);
    _publish(_snapshot.copyWith(rulePlugins: normalized));
    await _storage.put(
      AccountController.settingsKeyFor(scope.accountId, 'rulePlugins'),
      normalized.toJson(),
    );
  }

  RulePluginState _normalizeRulePlugins(RulePluginState value) =>
      repositoryFor(value).normalizeState(value);

  RulePluginState _restoreRulePlugins(Object? value) {
    if (value is! Map) return const RulePluginRepository().defaultState();
    try {
      return _installNewRecommendedRules(
        _normalizeRulePlugins(
          RulePluginState.fromJson(value.cast<String, dynamic>()),
        ),
      );
    } catch (_) {
      return const RulePluginRepository().defaultState();
    }
  }

  RulePluginState _installNewRecommendedRules(RulePluginState state) {
    final repository = repositoryFor(state);
    final defaults = repository.defaultState();
    final missing = defaults.installedIds
        .difference(state.installedIds)
        .difference(state.uninstalledIds);
    if (missing.isEmpty) return state;
    return repository.normalizeState(
      state.copyWith(
        installedIds: {...state.installedIds, ...missing},
        enabledIds: {
          ...state.enabledIds,
          ...defaults.enabledIds.intersection(missing),
        },
      ),
    );
  }

  RulePluginState _applyCommunitySubscriptionSeed(
    RulePluginState current,
    BundledCommunitySubscriptionSeed seed, {
    bool respectUninstalled = true,
    bool forceEnableSeeded = false,
    bool refreshExisting = false,
  }) {
    final upgradingExistingSeed =
        refreshExisting ||
        (current.communitySeedVersion > 0 &&
            current.communitySeedVersion < seed.version);
    final existingCustom = {
      for (final rule in current.customRules) rule.id: rule,
    };
    final repositories = [...current.repositories];
    final installedIds = {...current.installedIds};
    final enabledIds = {...current.enabledIds};
    final uninstalledIds = respectUninstalled
        ? {...current.uninstalledIds}
        : <String>{};
    final approvals = {...current.approvedPermissionDigests};

    final pendingSeedBundles =
        <
          ({
            String recordId,
            String name,
            String sourceUrl,
            bool managedInternal,
            List<String> rawIds,
            bool addRecord,
            bool updateRecord,
          })
        >[];

    for (final bundle in seed.bundles) {
      final sourceUrl = bundle.sourceUrl.trim();
      final filteredRules = bundle.rules
          .where(
            (rule) => !isSpecialtyAdultProvider(
              rule.id,
              rule.name,
              rule.name,
              rule.baseUrl,
            ),
          )
          .toList(growable: false);
      // A manual refresh must also be able to clear a subscription whose
      // current revision contains only rejected adult entries.
      if (sourceUrl.isEmpty || (filteredRules.isEmpty && !refreshExisting)) {
        continue;
      }
      final recordId = 'url:${_stableRuleRepositoryId(sourceUrl)}';
      final alreadySubscribed = repositories.any(
        (record) => record.id == recordId || record.url.trim() == sourceUrl,
      );
      if (alreadySubscribed && !forceEnableSeeded && !upgradingExistingSeed) {
        continue;
      }
      final newBundleRuleIds = {for (final rule in filteredRules) rule.id};
      if (alreadySubscribed && (upgradingExistingSeed || forceEnableSeeded)) {
        // Prune dead or duplicate rules previously seeded for this subscription
        // that were curated out in the newer seed revision.
        final staleIds = <String>[
          for (final entry in existingCustom.entries)
            if (!newBundleRuleIds.contains(entry.key) &&
                ((entry.value.permissionManifest?.sourceRepository.trim() ??
                            entry.value.effectiveManifest.sourceRepository
                                .trim()) ==
                        sourceUrl ||
                    entry.value.note.contains(sourceUrl)))
              entry.key,
        ];
        for (final staleId in staleIds) {
          existingCustom.remove(staleId);
          installedIds.remove(staleId);
          enabledIds.remove(staleId);
          approvals.remove(staleId);
        }
      }
      final rawIds = <String>[];
      for (final rule in filteredRules) {
        rawIds.add(rule.id);
        final isManaged = bundle.managedInternal || rule.managedInternal;
        if (!alreadySubscribed ||
            upgradingExistingSeed ||
            !existingCustom.containsKey(rule.id)) {
          existingCustom[rule.id] = rule.copyWith(
            managedInternal: isManaged,
            permissionManifest: rule.effectiveManifest.copyWith(
              sourceRepository: sourceUrl,
              contentHash: '',
              trustLevel: RuleTrustLevel.untrusted,
            ),
          );
        } else if (isManaged && !existingCustom[rule.id]!.managedInternal) {
          existingCustom[rule.id] = existingCustom[rule.id]!.copyWith(
            managedInternal: true,
          );
        }
      }
      pendingSeedBundles.add((
        recordId: recordId,
        name: bundle.name,
        sourceUrl: sourceUrl,
        managedInternal: bundle.managedInternal,
        rawIds: rawIds,
        addRecord: !alreadySubscribed,
        updateRecord:
            alreadySubscribed && (upgradingExistingSeed || forceEnableSeeded),
      ));
    }

    final mergedCustomRules = existingCustom.values.toList(growable: false);
    final mergedRepository = RulePluginRepository(
      extraRules: mergedCustomRules,
    );

    if (seed.includeOptionalBuiltInRules) {
      for (final rule in const RulePluginRepository().allRules) {
        final effectiveRule = mergedRepository.byId(rule.id) ?? rule;
        if (respectUninstalled && uninstalledIds.contains(effectiveRule.id)) {
          continue;
        }
        final wasInstalled = current.installedIds.contains(effectiveRule.id);
        installedIds.add(effectiveRule.id);
        uninstalledIds.remove(effectiveRule.id);
        if (effectiveRule.canResolveNatively &&
            (forceEnableSeeded || !wasInstalled)) {
          final manifest = effectiveRule.effectiveManifest;
          if (manifest.requiresApproval) {
            approvals[effectiveRule.id] = manifest.permissionDigest;
          }
          enabledIds.add(effectiveRule.id);
        }
      }
    }

    final seededAt = _now();
    for (final pending in pendingSeedBundles) {
      final matches = mergedRepository.byIds(pending.rawIds);
      final effectiveBundleIds = <String>{};
      for (final rawId in pending.rawIds) {
        final effectiveRule = matches[rawId];
        if (effectiveRule == null) continue;
        if (respectUninstalled && uninstalledIds.contains(effectiveRule.id)) {
          continue;
        }
        effectiveBundleIds.add(effectiveRule.id);
        final wasInstalled = current.installedIds.contains(effectiveRule.id);
        final wasEnabled = current.enabledIds.contains(effectiveRule.id);
        installedIds.add(effectiveRule.id);
        uninstalledIds.remove(effectiveRule.id);
        final shouldEnable =
            forceEnableSeeded ||
            !upgradingExistingSeed ||
            !wasInstalled ||
            wasEnabled;
        if (effectiveRule.canResolveNatively && shouldEnable) {
          final manifest = effectiveRule.effectiveManifest;
          if (manifest.requiresApproval) {
            approvals[effectiveRule.id] = manifest.permissionDigest;
          }
          enabledIds.add(effectiveRule.id);
        }
      }
      if (pending.addRecord) {
        repositories.add(
          RuleRepositoryRecord(
            id: pending.recordId,
            name: pending.name,
            url: pending.sourceUrl,
            importedAt: seededAt,
            ruleCount: effectiveBundleIds.length,
            autoRefresh: false,
            managedInternal: pending.managedInternal,
          ),
        );
      } else if (pending.updateRecord) {
        for (var i = 0; i < repositories.length; i++) {
          final record = repositories[i];
          if (record.id == pending.recordId ||
              record.url.trim() == pending.sourceUrl) {
            repositories[i] = RuleRepositoryRecord(
              id: record.id,
              name: pending.name,
              url: pending.sourceUrl,
              importedAt: seededAt,
              ruleCount: effectiveBundleIds.length,
              autoRefresh: false,
              managedInternal:
                  pending.managedInternal || record.managedInternal,
            );
          }
        }
      }
    }

    return mergedRepository.normalizeState(
      current.copyWith(
        installedIds: installedIds,
        enabledIds: enabledIds,
        uninstalledIds: uninstalledIds,
        approvedPermissionDigests: approvals,
        customRules: mergedCustomRules,
        repositories: repositories,
        communitySeedVersion: seed.version,
      ),
    );
  }

  Future<BundledCommunitySubscriptionSeed> _loadBootstrapSeed(
    BundledCommunitySubscriptionRepository repository, {
    bool forceRefresh = false,
  }) {
    final endpoint = _resolveBootstrapEndpoint?.call();
    final client = _bootstrapHttpClient?.call();
    return repository.loadSeed(
      backendBaseUrl: endpoint,
      client: client,
      forceRefresh: forceRefresh,
    );
  }

  Future<void> _syncRemoteBootstrapIfNewer(
    ({String? accountId, int contextVersion}) scope, {
    required bool forceRefresh,
  }) async {
    final communitySubscriptions = _communitySubscriptions;
    if (communitySubscriptions == null) return;
    final seed = await _loadBootstrapSeed(
      communitySubscriptions,
      forceRefresh: forceRefresh,
    );
    if (seed.isEmpty) return;
    if (!_isCurrent(scope.accountId, scope.contextVersion)) return;
    await _mutate(scope, () async {
      final current = _snapshot.rulePlugins;
      if (current.communitySeedVersion >= seed.version) return;
      final updated = _applyCommunitySubscriptionSeed(current, seed);
      await _replaceRulePlugins(scope, updated);
    });
  }

  void _publish(SourceSnapshot value) {
    _snapshot = value;
    _publishSnapshot(value);
  }

  Future<T> _mutate<T>(
    ({String? accountId, int contextVersion}) scope,
    Future<T> Function() action,
  ) => _enqueue(() async {
    _ensureScope(scope);
    return action();
  });

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final operation = _mutationQueue.then((_) => action());
    _mutationQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  ({String? accountId, int contextVersion}) _scope() {
    if (!_loaded) throw StateError('SourceController has not been loaded');
    return (accountId: _accountId, contextVersion: _contextVersion);
  }

  bool _isCurrent(String? accountId, int contextVersion) =>
      _loaded && _accountId == accountId && _contextVersion == contextVersion;

  void _ensureScope(({String? accountId, int contextVersion}) scope) {
    if (!_isCurrent(scope.accountId, scope.contextVersion)) {
      throw const AccountException('账号已切换，请在当前账号下重新操作');
    }
  }
}

Map<String, bool> _enabledOverridesFromJson(Object? value) {
  if (value is! Map) return const {};
  return {
    for (final entry in value.entries)
      if (entry.key.toString().trim().isNotEmpty && entry.value is bool)
        entry.key.toString(): entry.value as bool,
  };
}

String _stableRuleRepositoryId(String value) {
  final normalized = value.trim();
  String canonical;
  try {
    canonical = canonicalIdentityUri(normalized);
  } on FormatException {
    canonical = normalized;
  }
  return stableDigest(
    'rule-repository|$stableIdentityVersion|$canonical',
  ).substring(0, 32);
}

String _stableRuleBundleId(RuleImportBundle bundle) {
  final identities =
      bundle.rules
          .map(
            (rule) => stableRuleKey(
              ruleId: rule.id,
              engine: rule.engine,
              sourceRepository: rule.baseUrl,
              contentHash: stableDigest(
                '${rule.searchUrl}|${rule.contentType.name}|${rule.version}',
              ),
            ),
          )
          .toList(growable: false)
        ..sort();
  return stableDigest(
    'rule-bundle|$stableIdentityVersion|${bundle.name.trim()}|${identities.join('|')}',
  ).substring(0, 32);
}

Future<RuleHealthProbeResult> _defaultRuleHealthProbe(
  RulePlugin rule,
  Duration timeout,
) async {
  final rawUrl = rule.baseUrl.trim().isNotEmpty
      ? rule.baseUrl.trim()
      : rule.searchUrl.trim();
  final uri = Uri.tryParse(rawUrl);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    return RuleHealthProbeResult(
      ruleId: rule.id,
      ruleName: rule.name,
      status: RuleHealthStatus.unreachable,
      error: 'invalid-url',
    );
  }
  final stopwatch = Stopwatch()..start();
  final client = createUntrustedSourceHttpClient(
    timeout: timeout,
    maxResponseBytes: 64 * 1024,
  );
  try {
    const headers = {
      'Accept': 'application/json, text/plain, */*',
      'User-Agent': 'Zeluna-RuleHealth/1',
    };
    // A health check only needs connection and response headers. HEAD avoids
    // pulling a potentially large rule page into memory. A few providers
    // reject HEAD, so fall back to a one-byte range request.
    var response = await client.head(uri, headers: headers).timeout(timeout);
    if (response.statusCode == 405 ||
        response.statusCode == 501 ||
        response.statusCode == 403) {
      response = await client
          .get(uri, headers: {...headers, 'Range': 'bytes=0-0'})
          .timeout(timeout);
    }
    final latencyMs = stopwatch.elapsedMilliseconds;
    final status = response.statusCode >= 200 && response.statusCode < 400
        ? latencyMs >= 1500
              ? RuleHealthStatus.slow
              : RuleHealthStatus.healthy
        : RuleHealthStatus.unreachable;
    return RuleHealthProbeResult(
      ruleId: rule.id,
      ruleName: rule.name,
      status: status,
      latencyMs: latencyMs,
      statusCode: response.statusCode,
      error: status == RuleHealthStatus.unreachable
          ? 'http-${response.statusCode}'
          : null,
    );
  } catch (error) {
    return RuleHealthProbeResult(
      ruleId: rule.id,
      ruleName: rule.name,
      status: RuleHealthStatus.unreachable,
      latencyMs: stopwatch.elapsedMilliseconds,
      error: error.toString(),
    );
  } finally {
    client.close();
  }
}
