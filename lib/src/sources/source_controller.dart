import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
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
    bool Function(int)? isContextCurrent,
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
       _isContextCurrent = isContextCurrent,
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
  final bool Function(int)? _isContextCurrent;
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
  ({String? endpoint, bool manual, Future<bool> result})? _activeBootstrap;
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

  Future<bool> refreshManagedCommunityRules() => _loaded
      ? _refreshBootstrap(_scope(), forceRefresh: true, manual: true)
      : Future.value(false);

  RulePluginRepository repositoryFor(RulePluginState state) =>
      RulePluginRepository(extraRules: state.customRules);

  Future<SourceSnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) async {
    _subscriptionRefreshTimer?.cancel();
    _activeBootstrap = null;
    final loadVersion = ++_loadVersion;
    _ruleHealthProbeGeneration++;
    _lastRuleHealth.clear();
    void checkAccount() {
      if (loadVersion != _loadVersion ||
          _isContextCurrent?.call(contextVersion) == false) {
        throw const AccountException('账号已切换，请重新打开线路管理');
      }
    }

    // Finish local writes before switching, but never hold the write queue
    // while fetching a new account's initial rules or loading the catalog.
    await _enqueue(() async {
      checkAccount();
      _loaded = false;
      _accountId = accountId;
      _contextVersion = contextVersion;
      _hydrationVersion++;
    });
    checkAccount();

    final stored = _storage.get(
      AccountController.settingsKeyFor(accountId, 'rulePlugins'),
    );
    var rulePlugins = _restoreRulePlugins(stored);
    // An intentionally empty selection is a valid local configuration.
    // A legacy selection rejected by normalization still needs migration.
    final savedSelection = stored is Map ? stored['enabledIds'] : null;
    final restored =
        rulePlugins.enabledIds.isNotEmpty ||
        (savedSelection is List &&
            savedSelection.isEmpty &&
            (rulePlugins.installedIds.isNotEmpty ||
                rulePlugins.uninstalledIds.isNotEmpty));
    var seededCommunity = false;
    final communitySubscriptions = _communitySubscriptions;
    if (communitySubscriptions != null &&
        (communitySubscriptions.alwaysFetchOnStartup ||
            (!restored &&
                rulePlugins.communitySeedVersion <
                    currentCommunitySubscriptionSeedVersion))) {
      final endpoint = _resolveBootstrapEndpoint?.call();
      BundledCommunitySubscriptionSeed seed;
      try {
        seed = await _loadBootstrapSeed(communitySubscriptions, endpoint);
      } catch (_) {
        seed = const BundledCommunitySubscriptionSeed.empty();
      }
      checkAccount();
      if (!seed.isEmpty &&
          endpoint == _resolveBootstrapEndpoint?.call() &&
          rulePlugins.communitySeedVersion < seed.version) {
        rulePlugins = _normalizeRulePlugins(
          _applyCommunitySubscriptionSeed(
            rulePlugins,
            seed,
            migrateLegacy: !restored && rulePlugins.communitySeedVersion > 0,
          ),
        );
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
    return _enqueue(() async {
      checkAccount();
      if (seededCommunity) {
        await _storage.put(
          AccountController.settingsKeyFor(accountId, 'rulePlugins'),
          rulePlugins.toJson(),
        );
        checkAccount();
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
        _refreshBootstrap(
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
    _activeBootstrap = null;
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
            _resolveBootstrapEndpoint?.call(),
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
    bool isComplete = true,
  }) {
    final scope = _scope();
    return _importRuleBundle(
      RuleImportBundle(
        name: repositoryName,
        rules: List<RulePlugin>.unmodifiable(rules),
        sourceUrl: sourceUrl,
        isComplete: isComplete,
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
            isComplete: bundle.isComplete,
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
      if (!importedBundle.isComplete &&
          previous != null &&
          (enable || refreshing != null)) {
        throw const FormatException('部分规则暂时无法读取，已保留原订阅。');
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
    RulePluginState value, {
    bool Function()? commitIfCurrent,
  }) async {
    final old = _snapshot.rulePlugins;
    var normalized = _normalizeRulePlugins(value);
    bool sameIds(Set<String> a, Set<String> b) =>
        listEquals(a.toList(), b.toList());
    if (old.communitySeedVersion != normalized.communitySeedVersion &&
        identical(old.customRules, value.customRules) &&
        sameIds(old.installedIds, normalized.installedIds) &&
        sameIds(old.enabledIds, normalized.enabledIds) &&
        sameIds(old.uninstalledIds, normalized.uninstalledIds) &&
        mapEquals(
          old.approvedPermissionDigests,
          normalized.approvedPermissionDigests,
        )) {
      normalized = old.copyWith(
        repositories: normalized.repositories,
        communitySeedVersion: normalized.communitySeedVersion,
      );
    }
    // Keep the old revision eligible for retry if the bootstrap save fails.
    void publish() => _publish(_snapshot.copyWith(rulePlugins: normalized));
    if (commitIfCurrent == null) publish();
    await _storage.put(
      AccountController.settingsKeyFor(scope.accountId, 'rulePlugins'),
      normalized.toJson(),
    );
    if (commitIfCurrent?.call() == true) publish();
  }

  // The manifest covers the executable content and permissions. Also check
  // metadata, ranking, and fields deliberately omitted from persistence.
  static bool _sameRuleRevision(RulePlugin a, RulePlugin b) =>
      a.effectiveManifest.permissionDigest ==
          b.effectiveManifest.permissionDigest &&
      a.source == b.source &&
      a.contentType == b.contentType &&
      a.updatedAt == b.updatedAt &&
      a.qualityScore == b.qualityScore &&
      a.searchable == b.searchable &&
      a.quickSearch == b.quickSearch &&
      a.filterable == b.filterable &&
      a.requiresWebView == b.requiresWebView &&
      a.requiresCaptcha == b.requiresCaptcha &&
      a.requiresPrivateAuth == b.requiresPrivateAuth &&
      a.installedByDefault == b.installedByDefault &&
      a.managedInternal == b.managedInternal &&
      a.groupId == b.groupId &&
      a.priority == b.priority &&
      a.note == b.note &&
      a.unsupportedReason == b.unsupportedReason &&
      a.animeko?.cookies == b.animeko?.cookies &&
      listEquals(a.tags, b.tags) &&
      listEquals(a.legacyIds, b.legacyIds) &&
      mapEquals(a.requestHeaders, b.requestHeaders) &&
      mapEquals(a.rawConfig, b.rawConfig);

  RulePluginState _normalizeRulePlugins(RulePluginState value) =>
      repositoryFor(value).normalizeState(value);

  RulePluginState _restoreRulePlugins(Object? value) {
    if (value is! Map) return const RulePluginRepository().defaultState();
    try {
      final parsed = RulePluginState.fromJson(value.cast<String, dynamic>());
      final repository = repositoryFor(parsed);
      return _installNewRecommendedRules(
        repository.normalizeState(parsed),
        repository,
      );
    } catch (_) {
      return const RulePluginRepository().defaultState();
    }
  }

  RulePluginState _installNewRecommendedRules(
    RulePluginState state, [
    RulePluginRepository? loaded,
  ]) {
    // Canonical rules already combine alias defaults. Reuse the indexed
    // collection from restore instead of deriving a second default state.
    final repository = loaded ?? repositoryFor(state);
    final missing = <RulePlugin>[
      for (final rule in repository.allRules)
        if (rule.installedByDefault &&
            !state.installedIds.contains(rule.id) &&
            !state.uninstalledIds.contains(rule.id))
          rule,
    ];
    if (missing.isEmpty) return state;
    return repository.normalizeState(
      state.copyWith(
        installedIds: {
          ...state.installedIds,
          for (final rule in missing) rule.id,
        },
        enabledIds: {
          ...state.enabledIds,
          for (final rule in missing)
            if (!rule.effectiveManifest.requiresApproval) rule.id,
        },
      ),
    );
  }

  // The saved digest binds the exact payload. Managed subscriptions may
  // rotate revisions, but never carry approval across a change of access.
  static bool _sameManagedAccess(RulePlugin prior, RulePlugin next) {
    final old = prior.effectiveManifest;
    final fresh = next.effectiveManifest;
    if (old.permissionDigest == fresh.permissionDigest) return true;
    final updated = old.copyWith(
      id: fresh.id,
      name: fresh.name,
      version: fresh.version,
      contentHash: fresh.contentHash,
      minimumCoreVersion: fresh.minimumCoreVersion,
    );
    return updated.permissionDigest == fresh.permissionDigest;
  }

  RulePluginState _applyCommunitySubscriptionSeed(
    RulePluginState current,
    BundledCommunitySubscriptionSeed seed, {
    bool respectUninstalled = true,
    bool forceEnableSeeded = false,
    bool refreshExisting = false,
    bool migrateLegacy = false,
  }) {
    final upgrade =
        refreshExisting ||
        forceEnableSeeded ||
        (current.communitySeedVersion > 0 &&
            current.communitySeedVersion < seed.version);
    final original = {for (final rule in current.customRules) rule.id: rule};
    final custom = {...original};
    final repositories = [...current.repositories];
    final installedIds = {...current.installedIds};
    final enabledIds = {...current.enabledIds};
    final uninstalledIds = respectUninstalled
        ? {...current.uninstalledIds}
        : <String>{};
    final approvals = {...current.approvedPermissionDigests};
    final allDisabled =
        !migrateLegacy &&
        enabledIds.isEmpty &&
        (installedIds.isNotEmpty || uninstalledIds.isNotEmpty);
    final pending =
        <RuleImportBundle, ({int index, String recordId, Set<String> ids})>{};
    for (final bundle in seed.bundles) {
      final url = bundle.sourceUrl.trim();
      if (url.isEmpty) continue;
      final recordId = 'url:${_stableRuleRepositoryId(url)}';
      final index = repositories.indexWhere(
        (r) => r.id == recordId || r.url.trim() == url,
      );
      if (index >= 0 && !upgrade) continue;
      bool owns(RulePlugin rule) {
        final owner = rule.effectiveManifest.sourceRepository.trim();
        return owner == url ||
            (owner.isEmpty && rule.managedInternal && rule.note.contains(url));
      }

      // Explicit user subscriptions keep their own refresh/approval workflow.
      if (index >= 0 &&
          !migrateLegacy &&
          repositories[index].autoRefresh &&
          !isManagedInternalRepository(repositories[index])) {
        continue;
      }
      final filtered = {
        for (final r in bundle.rules)
          if (!isSpecialtyAdultProvider(r.id, r.name, r.name, r.baseUrl))
            r.id: r,
      };
      // A manual refresh can clear a subscription containing only rejected entries.
      if (filtered.isEmpty && !refreshExisting) continue;
      final ids = <String>{};
      for (final rule in filtered.values) {
        final previous = [
          rule.id,
          ...rule.legacyIds,
        ].map((id) => custom[id]).nonNulls.toList(growable: false);
        if (previous.any((r) => !owns(r))) continue;
        final managed =
            bundle.managedInternal ||
            rule.managedInternal ||
            isBundledCommunitySubscriptionUrl(url);
        final next = rule.copyWith(
          managedInternal: managed,
          permissionManifest:
              (rule.permissionManifest ?? rule.effectiveManifest).copyWith(
                sourceRepository: url,
                contentHash: '',
                trustLevel: RuleTrustLevel.untrusted,
              ),
        );
        // Internal rules are hidden from the permissions UI. Keep the last
        // working revision if the replacement would require new approval.
        if (previous.any((prior) => !_sameManagedAccess(prior, next))) {
          if (managed ||
              previous.any(
                (r) => isBundledCommunityRule(r, repositories: repositories),
              )) {
            ids.addAll(previous.map((r) => r.id));
            continue;
          }
          for (final prior in previous) {
            enabledIds.remove(prior.id);
            approvals.remove(prior.id);
          }
        }
        ids.add(rule.id);
        final prior = custom[rule.id];
        if (prior == null || !_sameRuleRevision(prior, next)) {
          custom[rule.id] = next;
        }
      }
      if (index >= 0 && bundle.isComplete) {
        // Keep legacy selections until normalization maps any declared renames.
        custom.removeWhere((id, rule) => !ids.contains(id) && owns(rule));
      }
      pending[bundle] = (index: index, recordId: recordId, ids: ids);
    }

    RulePluginRepository merged() {
      final rules = custom.values.toList(growable: false);
      return listEquals(rules, current.customRules)
          ? repositoryFor(current)
          : RulePluginRepository(extraRules: rules);
    }

    var repository = merged();
    // Two different IDs may still resolve to the same rule. Do not let a
    // managed alias absorb a local import or its request headers.
    final seeded = {for (final item in pending.values) ...item.ids};
    final protectedIds = {
      for (final id in custom.keys)
        if (!seeded.contains(id)) repository.byId(id)?.id,
    };
    if (protectedIds.isNotEmpty) {
      final conflicts = seeded
          .where((id) => protectedIds.contains(repository.byId(id)?.id))
          .toSet();
      if (conflicts.isNotEmpty) {
        for (final id in conflicts) {
          final old = original[id];
          if (old == null) {
            custom.remove(id);
          } else {
            custom[id] = old;
          }
        }
        for (final item in pending.values) {
          item.ids.removeAll(conflicts);
        }
        repository = merged();
      }
    }
    bool install(RulePlugin rule) {
      final id = rule.id;
      if (uninstalledIds.contains(id) ||
          rule.legacyIds.any(uninstalledIds.contains)) {
        return false;
      }
      final added =
          installedIds.add(id) &&
          !rule.legacyIds.any(current.installedIds.contains);
      final shouldEnable =
          forceEnableSeeded ||
          enabledIds.contains(id) ||
          rule.legacyIds.any(enabledIds.contains) ||
          (added && !allDisabled);
      if (rule.canResolveNatively && shouldEnable) {
        final manifest = rule.effectiveManifest;
        if (manifest.requiresApproval) {
          approvals[id] = manifest.permissionDigest;
        }
        enabledIds.add(id);
      }
      return true;
    }

    if (seed.includeOptionalBuiltInRules) {
      for (final rule in const RulePluginRepository().allRules) {
        install(repository.byId(rule.id) ?? rule);
      }
    }

    final seededAt = _now();
    for (final entry in pending.entries) {
      final bundle = entry.key;
      final item = entry.value;
      final prior = item.index < 0 ? null : repositories[item.index];
      final ids = {
        for (final rule in repository.byIds(item.ids).values)
          if (install(rule)) rule.id,
      };
      final record = RuleRepositoryRecord(
        id: prior?.id ?? item.recordId,
        name: bundle.name,
        url: bundle.sourceUrl.trim(),
        importedAt: seededAt,
        ruleCount: ids.length,
        managedInternal:
            bundle.managedInternal || prior?.managedInternal == true,
        legacyIds: prior?.legacyIds ?? const [],
      );
      if (prior == null) {
        repositories.add(record);
      } else {
        repositories[item.index] = record;
      }
    }
    return current.copyWith(
      installedIds: installedIds,
      enabledIds: enabledIds,
      uninstalledIds: uninstalledIds,
      approvedPermissionDigests: approvals,
      customRules: repository.extraRules,
      repositories: repositories,
      communitySeedVersion: seed.version,
    );
  }

  Future<BundledCommunitySubscriptionSeed> _loadBootstrapSeed(
    BundledCommunitySubscriptionRepository repository,
    String? endpoint, {
    bool forceRefresh = false,
  }) => repository.loadSeed(
    backendBaseUrl: endpoint,
    client: _bootstrapHttpClient?.call(),
    forceRefresh: forceRefresh,
  );

  // A scheduled poll joins any current fetch. A manual refresh may replace
  // a cached check and is allowed to reapply the same remote revision.
  Future<bool> _refreshBootstrap(
    ({String? accountId, int contextVersion}) scope, {
    required bool forceRefresh,
    bool manual = false,
  }) async {
    final repository = _communitySubscriptions;
    if (repository == null ||
        !_isCurrent(scope.accountId, scope.contextVersion)) {
      return false;
    }
    final endpoint = _resolveBootstrapEndpoint?.call();
    final active = _activeBootstrap;
    if (active != null &&
        active.endpoint == endpoint &&
        (!manual || active.manual)) {
      return active.result;
    }
    late final Future<bool> result;
    bool current() =>
        identical(_activeBootstrap?.result, result) &&
        _isCurrent(scope.accountId, scope.contextVersion) &&
        endpoint == _resolveBootstrapEndpoint?.call();
    Future<bool> refresh() async {
      final seed = await _loadBootstrapSeed(
        repository,
        endpoint,
        forceRefresh: forceRefresh,
      );
      if (seed.isEmpty || !current()) return false;
      return _enqueue(() async {
        if (!current()) return false;
        final state = _snapshot.rulePlugins;
        if (seed.version < state.communitySeedVersion ||
            (!manual && seed.version == state.communitySeedVersion)) {
          return false;
        }
        final updated = _applyCommunitySubscriptionSeed(
          state,
          seed,
          refreshExisting: manual,
        );
        await _replaceRulePlugins(scope, updated, commitIfCurrent: current);
        return current();
      });
    }

    result = refresh();
    _activeBootstrap = (endpoint: endpoint, manual: manual, result: result);
    try {
      return await result;
    } finally {
      if (identical(_activeBootstrap?.result, result)) _activeBootstrap = null;
    }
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
      _loaded &&
      _accountId == accountId &&
      _contextVersion == contextVersion &&
      _isContextCurrent?.call(contextVersion) != false;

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
