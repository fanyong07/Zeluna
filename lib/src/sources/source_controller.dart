import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:http/http.dart' as http;

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../core/identity/account_scope.dart';
import '../core/identity/stable_identity.dart';
import '../core/local_store.dart';
import '../core/serial_queue.dart';
import '../core/network/network_http_client.dart';
import '../rules/bundled_community_subscriptions.dart';
import '../rules/rule_importer.dart';
import '../rules/rule_models.dart';
import '../rules/rule_plugin_repository.dart';
import '../rules/rule_security.dart';
import 'source_catalog_models.dart';
import 'source_catalog_repository.dart';
import 'source_rule_bridge.dart';

typedef _SourceScope = AccountScope<SourceController>;
typedef _Origin = ({
  String? endpoint,
  Future<BundledCommunitySubscriptionSeed> retired,
});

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
    required BatchStore storage,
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
       _gate = AccountScopeGate(
         isContextCurrent: isContextCurrent,
         notLoaded: 'SourceController has not been loaded',
         closed: 'SourceController has been disposed',
         stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
       ),
       _ruleHealthProbe = ruleHealthProbe ?? _defaultRuleHealthProbe,
       _now = now ?? DateTime.now;

  final BatchStore _storage;
  final SourceCatalogRepository _catalogRepository;
  final SourceRuleBridge _sourceRuleBridge;
  final SourceSnapshotPublisher _publishSnapshot;
  final RuleImporter _importer;
  final BundledCommunitySubscriptionRepository? _communitySubscriptions;
  final String? Function()? _resolveBootstrapEndpoint;
  final http.Client Function()? _bootstrapHttpClient;
  final AccountScopeGate<SourceController> _gate;
  final RuleHealthProbe _ruleHealthProbe;
  final DateTime Function() _now;
  static const _subscriptionRefreshInterval = Duration(hours: 6);

  SourceSnapshot _snapshot = const SourceSnapshot();
  final _mutations = SerialQueue();
  Timer? _subscriptionRefreshTimer;
  var _retirement = Completer<BundledCommunitySubscriptionSeed>();
  ({_Origin origin, bool manual, Future<bool> result})? _activeBootstrap;
  final Map<String, RuleHealthProbeResult> _lastRuleHealth =
      <String, RuleHealthProbeResult>{};
  int _ruleHealthProbeGeneration = 0;

  SourceSnapshot get snapshot => _snapshot;
  String? get accountId => _gate.accountId;
  int get contextVersion => _gate.contextVersion;
  bool get isLoaded => _gate.loaded;
  Map<String, RuleHealthProbeResult> get lastRuleHealth =>
      Map.unmodifiable(_lastRuleHealth);

  Future<void> settleWrites() => _mutations.settled;

  /// Probes enabled, natively executable rules with a small bounded pool.
  /// Results are kept in memory for the management page and never include
  /// credentials or playback URLs.
  Future<List<RuleHealthProbeResult>> probeEnabledRulePlugins({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) async {
    if (!_gate.loaded) return const [];
    final generation = ++_ruleHealthProbeGeneration;
    final scope = _gate.capture();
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

    await Future.wait(
      List.generate(concurrency.clamp(1, rules.length), (_) => worker()),
    );
    if (generation != _ruleHealthProbeGeneration || !_gate.isCurrent(scope)) {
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
            accountId: scope.accountId,
            contextVersion: scope.contextVersion,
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
    if (!_gate.loaded) return 0;
    final scope = _gate.capture();
    final batch = results.toList(growable: false);
    return _mutations.run(() async {
      if (!_gate.isCurrent(scope) ||
          batch.any(
            (result) =>
                result.probeGeneration != null &&
                (result.probeGeneration != _ruleHealthProbeGeneration ||
                    result.accountId != scope.accountId ||
                    result.contextVersion != scope.contextVersion),
          )) {
        return 0;
      }
      final current = _snapshot.rulePlugins;
      final ids = {
        for (final row in batch)
          if (row.shouldDisable && current.isEnabled(row.ruleId)) row.ruleId,
      };
      if (ids.isNotEmpty) {
        await _replaceRulePlugins(
          scope,
          current.copyWith(enabledIds: current.enabledIds.difference(ids)),
        );
      }
      return ids.length;
    });
  }

  _Origin get _origin => (
    endpoint: _resolveBootstrapEndpoint?.call(),
    retired: _retirement.future,
  );

  // Returning to the same URL does not revive a pending request.
  void retireBootstrap() {
    _retirement.complete(const BundledCommunitySubscriptionSeed.empty());
    _retirement = Completer();
    _activeBootstrap = null;
  }

  Future<bool> refreshManagedCommunityRules() => _gate.loaded
      ? _refreshBootstrap(_gate.capture(), forceRefresh: true, manual: true)
      : Future.value(false);

  RulePluginRepository repositoryFor(RulePluginState state) =>
      RulePluginRepository(extraRules: state.customRules);

  Future<SourceSnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) async {
    _subscriptionRefreshTimer?.cancel();
    retireBootstrap();
    _ruleHealthProbeGeneration++;
    _lastRuleHealth.clear();

    // Previously queued writes still belong to the old account. Install
    // a new owner only after that barrier, even for the same id and version.
    final scope = await _mutations.run(
      () => _gate.begin(accountId, contextVersion),
    );
    bool loading() =>
        _gate.isConfigured(scope) &&
        _gate.isContextCurrent?.call(contextVersion) != false;
    void checkAccount() {
      if (!loading()) {
        throw const AccountException('账号已切换，请重新打开线路管理');
      }
    }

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
    final previous = rulePlugins;
    late final origin = _origin;
    final communitySubscriptions = _communitySubscriptions;
    if (communitySubscriptions != null &&
        (communitySubscriptions.alwaysFetchOnStartup ||
            (!restored &&
                rulePlugins.communitySeedVersion <
                    currentCommunitySubscriptionSeedVersion))) {
      final seed = await _fetchSeed(origin, optional: true);
      checkAccount();
      if (!seed.isEmpty &&
          (rulePlugins.communitySeedVersion < seed.version ||
              rulePlugins.communitySeedVersion == seed.version &&
                  seed.hasLiveActionAdditions)) {
        rulePlugins = _normalizeRulePlugins(
          _applyCommunitySubscriptionSeed(
            rulePlugins,
            seed,
            migrateLegacy: !restored && rulePlugins.communitySeedVersion > 0,
          ),
        );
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
    return _mutations.run(() async {
      checkAccount();
      if (!identical(previous, rulePlugins)) {
        final saved = await _saveRules(
          scope,
          rulePlugins,
          () => loading() && origin == _origin,
        );
        checkAccount();
        if (!saved) rulePlugins = previous;
      }
      final bridge = _sourceRuleBridge.build(loadedCatalog);
      _snapshot = SourceSnapshot(
        rulePlugins: rulePlugins,
        sourceCatalog: bridge.attachTo(loadedCatalog),
      );
      _gate.ready(scope);
      return _snapshot;
    });
  }

  /// Start only after the owner has published the loaded account snapshot.
  void startSubscriptionRefresh() {
    _subscriptionRefreshTimer?.cancel();
    final scope = _gate.capture();
    void refreshDue({required bool periodic}) {
      if (!_gate.isCurrent(scope)) return;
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
    retireBootstrap();
    _ruleHealthProbeGeneration++;
    _lastRuleHealth.clear();
    _gate.dispose();
  }

  Future<void> _changeRules(
    RulePluginState? Function(RulePluginState state) change,
  ) {
    final scope = _gate.capture();
    return _mutate(scope, () async {
      final next = change(_snapshot.rulePlugins);
      if (next != null) await _replaceRulePlugins(scope, next);
    });
  }

  // normalizeState applies the same platform, installation and permission
  // checks to individual and bulk changes before publishing or persisting.
  Future<void> installRulePlugin(String id) => _changeRules(
    (state) => state.copyWith(
      installedIds: {...state.installedIds, id},
      enabledIds: {...state.enabledIds, id},
      uninstalledIds: {...state.uninstalledIds}..remove(id),
    ),
  );

  Future<void> uninstallRulePlugin(String id) => _changeRules(
    (state) => state.copyWith(
      installedIds: {...state.installedIds}..remove(id),
      enabledIds: {...state.enabledIds}..remove(id),
      approvedPermissionDigests: {...state.approvedPermissionDigests}
        ..remove(id),
      uninstalledIds: {...state.uninstalledIds, id},
    ),
  );

  Future<void> toggleRulePlugin(String id, bool enabled) =>
      setInstalledRulePluginsEnabled([id], enabled);

  Future<bool> approveRulePluginPermissionsAndEnable(
    String id, {
    required String expectedDigest,
    required int expectedAccountContextVersion,
  }) async {
    if (!_gate.loaded || contextVersion != expectedAccountContextVersion) {
      return false;
    }
    final scope = _gate.capture();
    return _mutations.run(() async {
      // A refresh queued ahead of confirmation can replace a rule under
      // the same id. Only grant the revision actually shown in the dialog.
      if (!_gate.isCurrent(scope)) return false;
      final state = _snapshot.rulePlugins;
      if (!state.installedIds.contains(id)) return false;
      final rule = repositoryFor(state).byId(id);
      if (rule == null || !rule.canResolveNatively) return false;
      final manifest = rule.effectiveManifest;
      if (manifest.permissionDigest != expectedDigest) return false;
      await _replaceRulePlugins(
        scope,
        state.copyWith(
          enabledIds: {...state.enabledIds, id},
          approvedPermissionDigests: {
            ...state.approvedPermissionDigests,
            if (manifest.requiresApproval) id: expectedDigest,
          },
        ),
      );
      return _gate.isCurrent(scope) && _snapshot.rulePlugins.isEnabled(id);
    });
  }

  Future<void> setInstalledRulePluginsEnabled(
    Iterable<String> ids,
    bool enabled,
  ) {
    final requested = ids.toSet();
    return _changeRules((state) {
      final targets = requested.intersection(state.installedIds);
      if (targets.isEmpty) return null;
      return state.copyWith(
        enabledIds: enabled
            ? state.enabledIds.union(targets)
            : state.enabledIds.difference(targets),
      );
    });
  }

  Future<RuleRepositoryRefreshResult> refreshRuleRepositories() =>
      _refreshRuleRepositories(_gate.capture(), dueOnly: false);

  Future<RuleRepositoryRefreshResult> _refreshRuleRepositories(
    _SourceScope scope, {
    required bool dueOnly,
  }) async {
    if (!dueOnly) {
      _gate.ensureCurrent(scope);
      await _changeRules((current) {
        final updated = _installNewRecommendedRules(current);
        return identical(current, updated) ? null : updated;
      });
    }
    _gate.ensureCurrent(scope);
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
      _gate.ensureCurrent(scope);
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

  Future<void> setAllInstalledRulePluginsEnabled(bool enabled) =>
      _setSources(enabled);

  Future<void> resetRulePlugins() {
    final scope = _gate.capture();
    retireBootstrap();
    final origin = _origin;
    bool active() => _gate.isCurrent(scope) && origin == _origin;
    return _mutate(scope, () async {
      if (!active()) return;
      // Let queued local edits proceed even if the retired server never replies.
      final seed = await Future.any([
        _fetchSeed(origin, optional: true, forceRefresh: true),
        origin.retired,
      ]);
      if (!active()) return;
      final current = _snapshot.rulePlugins;
      final defaults = repositoryFor(current).defaultState().copyWith(
        customRules: current.customRules,
        repositories: current.repositories,
        communitySeedVersion: current.communitySeedVersion,
      );
      final restored = seed.isEmpty
          ? defaults
          : _applyCommunitySubscriptionSeed(
              defaults,
              seed,
              respectUninstalled: false,
              forceEnableSeeded: true,
            );
      await _replaceRulePlugins(scope, restored, commitIfCurrent: active);
    });
  }

  Future<RuleImportResult> importRuleRepositoryUrl(String url) async {
    final scope = _gate.capture();
    final bundle = await _importer.importFromUrl(url);
    _gate.ensureCurrent(scope);
    return _importRuleBundle(bundle, scope: scope);
  }

  Future<RuleImportResult> importRuleRepositoryText(String text) {
    final scope = _gate.capture();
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
    final scope = _gate.capture();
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

  Future<void> setVideoSourcesEnabled(Iterable<String> ids, bool enabled) =>
      _setSources(enabled, selected: ids.toSet());

  Future<void> _setSources(bool enabled, {Set<String>? selected}) async {
    final scope = _gate.capture();
    final published = await _mutate(scope, () async {
      final catalog = _snapshot.sourceCatalog;
      bool targets(VideoSource source) =>
          selected?.contains(source.id) ??
          (catalog.playbackRuleCountFor(source.id) > 0 ||
              _sourceRuleBridge.mayContributePlaybackRules(source));
      if (selected != null && !catalog.sources.any(targets)) return null;

      final updated = catalog.copyWith(
        sources: [
          for (final source in catalog.sources)
            targets(source) ? source.copyWith(enabled: enabled) : source,
        ],
        loadError: catalog.loadError,
      );
      final visible = _sourceRuleBridge.build(updated).attachTo(updated);
      final rules = _snapshot.rulePlugins;
      final all = selected == null
          ? _normalizeRulePlugins(
              rules.copyWith(
                enabledIds: enabled ? rules.installedIds : const <String>{},
              ),
            )
          : null;
      await _storage.putAll({
        if (all != null)
          AccountController.settingsKeyFor(scope.accountId, 'rulePlugins'): all
              .toJson(),
        AccountController.settingsKeyFor(scope.accountId, 'sourceEnabled'):
            visible.enabledById,
      });
      if (_gate.isCurrent(scope)) {
        _publish(_snapshot.copyWith(sourceCatalog: visible, rulePlugins: all));
      }
      return visible;
    });
    if (published == null) return;

    // One catalog instance per selection. New choices replace that instance,
    // unrelated rule changes keep it. Slow hydration cannot undo a newer edit.
    bool current() =>
        _gate.isCurrent(scope) && identical(_snapshot.sourceCatalog, published);
    if (!current()) return;
    final hydrated = (await _sourceRuleBridge.buildHydrated(
      published,
    )).attachTo(published);
    if (hydrated.activePlaybackRuleCount == published.activePlaybackRuleCount &&
        hydrated.availablePlaybackRuleCount ==
            published.availablePlaybackRuleCount &&
        mapEquals(hydrated.playbackRuleCounts, published.playbackRuleCounts)) {
      return;
    }
    await _mutations.run(() {
      if (!current()) return;
      _publish(_snapshot.copyWith(sourceCatalog: hydrated));
    });
  }

  Future<RuleImportResult> _importRuleBundle(
    RuleImportBundle bundle, {
    required _SourceScope scope,
    bool enable = false,
    RuleRepositoryRecord? refreshing,
  }) async {
    _gate.ensureCurrent(scope);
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

  Future<void> _replaceRulePlugins(
    _SourceScope scope,
    RulePluginState value, {
    bool Function()? commitIfCurrent,
  }) async {
    final old = _snapshot.rulePlugins;
    var normalized = _normalizeRulePlugins(value);
    bool sameIds(Set<String> a, Set<String> b) =>
        listEquals(a.toList(), b.toList());
    if (identical(old.customRules, value.customRules) &&
        sameIds(old.installedIds, normalized.installedIds) &&
        sameIds(old.enabledIds, normalized.enabledIds) &&
        sameIds(old.uninstalledIds, normalized.uninstalledIds) &&
        mapEquals(
          old.approvedPermissionDigests,
          normalized.approvedPermissionDigests,
        )) {
      if (old.communitySeedVersion == normalized.communitySeedVersion &&
          identical(old.repositories, value.repositories)) {
        return;
      }
      normalized = old.copyWith(
        repositories: normalized.repositories,
        communitySeedVersion: normalized.communitySeedVersion,
      );
    }
    if (await _saveRules(scope, normalized, commitIfCurrent) &&
        _gate.isCurrent(scope)) {
      _publish(_snapshot.copyWith(rulePlugins: normalized));
    }
  }

  // Only a fetched seed can expire while writing. Restore the exact prior
  // value inside the same queue before the next load can observe that write.
  Future<bool> _saveRules(
    _SourceScope scope,
    RulePluginState next,
    bool Function()? current,
  ) async {
    if (current?.call() == false) return false;
    final key = AccountController.settingsKeyFor(
      scope.accountId,
      'rulePlugins',
    );
    final previous = current == null ? null : _storage.get(key);
    final value = next.toJson();
    await _storage.putAll({key: value});
    if (current?.call() != false) return true;
    if (identical(_storage.get(key), value)) {
      await _storage.putAll({key: previous});
    }
    return false;
  }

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
    // A background poll for a supplement must not reapply the base seed.
    // An explicit refresh still follows the normal subscription workflow.
    final appendOnly =
        !refreshExisting &&
        seed.hasLiveActionAdditions &&
        !forceEnableSeeded &&
        !migrateLegacy &&
        current.communitySeedVersion == seed.version;
    final upgrade =
        appendOnly ||
        refreshExisting ||
        forceEnableSeeded ||
        (current.communitySeedVersion > 0 &&
            current.communitySeedVersion < seed.version);
    final original = {for (final rule in current.customRules) rule.id: rule};
    // A private import can use another name or category for the same API.
    // Respect it even when it has been disabled or uninstalled.
    String endpoint(String value) {
      final uri = Uri.tryParse(value.trim());
      if (uri == null) return '';
      var address = uri.removeFragment().toString();
      // MacCMS replaces only these fields on every search and detail call.
      // Keep distinct datasets and authenticated endpoints separate.
      if (uri.hasQuery &&
          uri.queryParameters.keys.every(const {'ac', 'wd', 'ids'}.contains)) {
        address = address.split('?').first;
      }
      return address.replaceFirst(RegExp(r'/+$'), '');
    }

    bool duplicatesImport(RulePlugin rule) {
      if (!rule.liveActionOnly || original.containsKey(rule.id)) return false;
      final target = endpoint(rule.baseUrl);
      return original.values.any(
        (r) =>
            r.engine == rule.engine &&
            (endpoint(r.baseUrl) == target || endpoint(r.searchUrl) == target),
      );
    }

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
      // A supplement carries no authority to refresh the base list or
      // restore a subscription that the viewer removed.
      if (appendOnly &&
          (index < 0 || !bundle.rules.any((r) => r.liveActionOnly))) {
        continue;
      }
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
          if ((!appendOnly ||
                  r.liveActionOnly && !original.containsKey(r.id)) &&
              !duplicatesImport(r) &&
              !isSpecialtyAdultProvider(r.id, r.name, r.name, r.baseUrl))
            r.id: r,
      };
      // A manual refresh can clear a subscription containing only rejected entries.
      if (filtered.isEmpty && (appendOnly || !refreshExisting)) continue;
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
      if (!appendOnly && index >= 0 && bundle.isComplete) {
        // Keep legacy selections until normalization maps any declared renames.
        custom.removeWhere((id, rule) {
          if (ids.contains(id) || !owns(rule)) return false;
          // A server without video extensions may temporarily withdraw the
          // rule. Forget its endpoint, but keep the viewer's opt-out by ID.
          if (respectUninstalled &&
              rule.liveActionOnly &&
              installedIds.contains(id) &&
              !enabledIds.contains(id)) {
            uninstalledIds.add(id);
          }
          return true;
        });
      }
      pending[bundle] = (index: index, recordId: recordId, ids: ids);
    }

    if (appendOnly && pending.isEmpty) return current;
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
    // A new provider can serve both categories. Never reactivate a whole
    // subscription or a category the viewer has switched off.
    bool videoBundleOff(RulePlugin rule) {
      if (!rule.liveActionOnly) return false;
      final origin = rule.effectiveManifest.sourceRepository;
      final prior = current.customRules.where(
        (r) =>
            r.managedInternal &&
            r.effectiveManifest.sourceRepository == origin &&
            (current.installedIds.contains(r.id) ||
                current.uninstalledIds.contains(r.id)),
      );
      if (prior.isEmpty) return false;
      final enabled = prior.where((r) => current.isEnabled(r.id));
      if (enabled.isEmpty) return true;
      return rule.supportedContentTypes.any(
        (type) =>
            prior.any((r) => r.supportsContentType(type)) &&
            !enabled.any((r) => r.supportsContentType(type)),
      );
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
          (added && !allDisabled && !videoBundleOff(rule));
      if (rule.canResolveNatively && shouldEnable) {
        final manifest = rule.effectiveManifest;
        if (manifest.requiresApproval) {
          approvals[id] = manifest.permissionDigest;
        }
        enabledIds.add(id);
      }
      return true;
    }

    if (!appendOnly && seed.includeOptionalBuiltInRules) {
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
      if (appendOnly) {
        if (ids.isEmpty || prior == null) continue;
        repositories[item.index] = RuleRepositoryRecord(
          id: prior.id,
          name: prior.name,
          url: prior.url,
          importedAt: prior.importedAt,
          ruleCount: prior.ruleCount + ids.length,
          autoRefresh: prior.autoRefresh,
          managedInternal: prior.managedInternal,
          legacyIds: prior.legacyIds,
        );
        continue;
      }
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

  Future<BundledCommunitySubscriptionSeed> _fetchSeed(
    _Origin origin, {
    bool optional = false,
    bool forceRefresh = false,
  }) async {
    final repo = _communitySubscriptions;
    if (repo != null) {
      try {
        return await repo.loadSeed(
          backendBaseUrl: origin.endpoint,
          client: _bootstrapHttpClient?.call(),
          forceRefresh: forceRefresh,
        );
      } catch (_) {
        if (!optional) rethrow;
      }
    }
    return const BundledCommunitySubscriptionSeed.empty();
  }

  // A scheduled poll joins any current fetch. A manual refresh may replace
  // a cached check and is allowed to reapply the same remote revision.
  Future<bool> _refreshBootstrap(
    _SourceScope scope, {
    required bool forceRefresh,
    bool manual = false,
  }) async {
    if (_communitySubscriptions == null || !_gate.isCurrent(scope)) {
      return false;
    }
    final origin = _origin;
    final active = _activeBootstrap;
    if (active != null &&
        active.origin == origin &&
        (!manual || active.manual)) {
      return active.result;
    }
    late final Future<bool> result;
    bool current() =>
        identical(_activeBootstrap?.result, result) &&
        _gate.isCurrent(scope) &&
        origin == _origin;
    Future<bool> refresh() async {
      final seed = await _fetchSeed(origin, forceRefresh: forceRefresh);
      if (seed.isEmpty || !current()) return false;
      return _mutations.run(() async {
        if (!current()) return false;
        final state = _snapshot.rulePlugins;
        if (seed.version < state.communitySeedVersion ||
            (!manual &&
                seed.version == state.communitySeedVersion &&
                !seed.hasLiveActionAdditions)) {
          return false;
        }
        final updated = _applyCommunitySubscriptionSeed(
          state,
          seed,
          refreshExisting: manual,
        );
        if (identical(updated, state)) return manual;
        await _replaceRulePlugins(scope, updated, commitIfCurrent: current);
        return current();
      });
    }

    result = refresh();
    _activeBootstrap = (origin: origin, manual: manual, result: result);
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

  Future<T> _mutate<T>(_SourceScope scope, Future<T> Function() action) =>
      _mutations.run(() async {
        _gate.ensureCurrent(scope);
        return action();
      });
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
