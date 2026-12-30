import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../accounts/local_account_repository.dart';
import '../app/async_anime_gate.dart';
import '../core/identity/stable_identity.dart';
import '../data/anime_controller.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/settings_navigation.dart';
import '../sources/source_catalog_models.dart';
import 'bundled_community_subscriptions.dart';
import 'github_rule_repository_scanner.dart';
import 'rule_importer.dart';
import 'rule_models.dart';
import 'rule_plugin_repository.dart';
import 'rule_security.dart';

Color _surfaceText(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface;

Color _surfaceMuted(BuildContext context) =>
    Theme.of(context).colorScheme.onSurfaceVariant;

Color _surfaceHigh(BuildContext context) =>
    Theme.of(context).colorScheme.surfaceContainerHigh;

Color _surfaceBorder(BuildContext context) =>
    Theme.of(context).colorScheme.outlineVariant;

Color _accent(BuildContext context) => Theme.of(context).colorScheme.primary;

/// One page owns one projection. Refresh it when the session or rule snapshot
/// changes. Local expansion, health checks and tab changes reuse the same lists.
class _RuleLists {
  _RuleLists._(this._session, this._plugins);

  factory _RuleLists.forState(AnimeState state, _RuleLists? previous) {
    if (previous != null &&
        identical(previous._session, state.accountSession) &&
        identical(previous._plugins, state.rulePlugins)) {
      return previous;
    }
    return _RuleLists._(state.accountSession, state.rulePlugins);
  }

  final LocalAccountSession _session;
  final RulePluginState _plugins;
  late final _repository = RulePluginRepository(
    extraRules: _plugins.customRules,
  );
  late final repositories = visibleUserRuleRepositories(_plugins.repositories);

  List<RulePlugin> _visible(List<RulePlugin> rules) =>
      visibleUserRules(rules, repositories: _plugins.repositories);

  late final installed = _visible(_repository.installedRules(_plugins));
  late final executable = installed
      .where((rule) => _repository.canActivateRule(rule, _plugins))
      .toList(growable: false);
  late final executableIds = {for (final rule in executable) rule.id};
  bool _enabled(RulePlugin rule) => _plugins.isEnabled(rule.id);
  late final enabledCount = installed.where(_enabled).length;
  late final playbackCount = executable
      .where((rule) => rule.searchable && _enabled(rule))
      .length;
  late final allEnabled = executable.every(_enabled);
  late final installedByType = {
    for (final type in RuleContentType.values)
      type: installed
          .where((rule) => rule.contentType == type)
          .toList(growable: false),
  };

  // Category support and the primary category used for sidebar counts differ.
  final _byType = <RuleContentType, List<RulePlugin>>{};
  List<RulePlugin> forType(RuleContentType type) =>
      _byType.putIfAbsent(type, () => _visible(_repository.rulesFor(type)));

  _AutomaticRules? _packages;
  _AutomaticRules packagesFor(SourceCatalogState catalog) {
    final prior = _packages;
    if (prior != null && identical(prior.catalog, catalog)) return prior;
    return _packages = _AutomaticRules(catalog);
  }

  late final counts = _counts();
  Map<RuleContentType, ({int installed, int total})> _counts() {
    final counts = {
      for (final type in RuleContentType.values) type: (installed: 0, total: 0),
    };
    for (final rule in _visible(_repository.allRules)) {
      final previous = counts[rule.contentType]!;
      counts[rule.contentType] = (
        installed:
            previous.installed +
            (_plugins.installedIds.contains(rule.id) ? 1 : 0),
        total: previous.total + 1,
      );
    }
    return counts;
  }
}

class RuleManagementPage extends ConsumerStatefulWidget {
  const RuleManagementPage({super.key});

  @override
  ConsumerState<RuleManagementPage> createState() => _RuleManagementPageState();
}

class _RuleManagementPageState extends ConsumerState<RuleManagementPage> {
  _RuleLists? _lists;
  LocalAccountSession? _updatingAll;
  final Set<RuleContentType> _expandedGroups = <RuleContentType>{};
  final Set<RuleContentType> _refreshingGroups = <RuleContentType>{};
  final Map<String, RuleHealthProbeResult> _healthResults =
      <String, RuleHealthProbeResult>{};
  LocalAccountSession? _healthSession;
  Object? _healthBatch;
  bool _checkingHealth = false;

  void _retireHealthBatch() {
    _healthBatch = null;
    _checkingHealth = false;
  }

  Future<void> _checkRuleHealth() async {
    if (_checkingHealth) return;
    // Cancellation can finish with an empty list after a retry has started.
    // Only this batch may update the rows, action or busy indicator.
    final batch = Object();
    bool isCurrent() =>
        mounted &&
        identical(batch, _healthBatch) &&
        identical(
          ref.read(animeControllerProvider).value?.accountSession,
          _healthSession,
        ) &&
        ref.read(animeControllerProvider.notifier).isAccountViewCurrent;
    setState(() {
      _healthBatch = batch;
      _checkingHealth = true;
    });
    try {
      final results = await ref
          .read(animeControllerProvider.notifier)
          .probeEnabledRulePlugins();
      if (!isCurrent()) return;
      setState(() {
        _healthResults
          ..clear()
          ..addEntries(
            results.map((result) => MapEntry(result.ruleId, result)),
          );
      });
      final failed = results.where((result) => result.shouldDisable).toList();
      if (failed.isNotEmpty && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('体检完成，${failed.length} 条规则不可达'),
            action: SnackBarAction(
              label: '禁用失效源',
              onPressed: () async {
                if (!isCurrent()) return;
                final disabled = await ref
                    .read(animeControllerProvider.notifier)
                    .disableFailedRulePlugins(failed);
                if (disabled > 0 && isCurrent()) {
                  setState(() {
                    for (final result in failed) {
                      _healthResults.remove(result.ruleId);
                    }
                  });
                }
              },
            ),
          ),
        );
      }
    } finally {
      if (mounted && identical(_healthBatch, batch)) {
        setState(() => _checkingHealth = false);
      }
    }
  }

  void _cancelRuleHealth() {
    ref.read(animeControllerProvider.notifier).cancelRuleHealthProbe();
    if (mounted) setState(_retireHealthBatch);
  }

  Future<void> _refreshGroup(RuleContentType type) async {
    if (_refreshingGroups.contains(type)) return;
    setState(() => _refreshingGroups.add(type));
    try {
      await _refreshRules(context, ref, groupLabel: type.label);
    } finally {
      if (mounted) setState(() => _refreshingGroups.remove(type));
    }
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: (state) =>
          (state.accountSession, state.rulePlugins, state.sourceCatalog),
      builder: (context, state) {
        final session = state.accountSession;
        if (!identical(_healthSession, session)) {
          _healthSession = session;
          _retireHealthBatch();
          _healthResults.clear();
        }
        final lists = _lists = _RuleLists.forState(state, _lists);
        final installed = lists.installed;
        final playbackCount =
            lists.playbackCount + state.sourceCatalog.activePlaybackRuleCount;
        final packages = lists.packagesFor(state.sourceCatalog);
        final updatingAll = identical(_updatingAll, session);
        bool sameSession() =>
            mounted &&
            context.mounted &&
            ref.read(animeControllerProvider.notifier).isAccountViewCurrent &&
            identical(
              ref.read(animeControllerProvider).value?.accountSession,
              session,
            );
        bool sameCatalog() =>
            sameSession() &&
            identical(
              ref.read(animeControllerProvider).value?.sourceCatalog,
              packages.catalog,
            );
        bool sameRules() =>
            sameSession() &&
            identical(
              ref.read(animeControllerProvider).value?.rulePlugins,
              state.rulePlugins,
            );
        Future<void> setAllEnabled(bool enabled) async {
          if (identical(_updatingAll, session) ||
              !sameRules() ||
              !sameCatalog()) {
            return;
          }
          final controller = ref.read(animeControllerProvider.notifier);
          setState(() => _updatingAll = session);
          try {
            final rules = enabled ? lists.executable : installed;
            await controller.setInstalledRulePluginsEnabled(
              rules.map((rule) => rule.id),
              enabled,
            );
            // Starting a second mutation after a switch would target the new account.
            if (!sameCatalog()) return;
            final ids = enabled ? packages.disabledIds : packages.enabledIds;
            if (ids.isNotEmpty) {
              await controller.setVideoSourcesEnabled(ids, enabled);
            }
            if (context.mounted && sameSession()) {
              final latest = ref.read(animeControllerProvider).requireValue;
              final current = _RuleLists.forState(latest, _lists);
              final automatic = current.packagesFor(latest.sourceCatalog);
              final applied = enabled
                  ? current.allEnabled && automatic.disabledIds.isEmpty
                  : current.enabledCount == 0 && automatic.enabledIds.isEmpty;
              _showSnack(
                context,
                !applied
                    ? '部分来源的状态已变化，请检查当前开关。'
                    : !enabled
                    ? '已关闭全部扩展来源'
                    : current.executable.length == current.installed.length
                    ? '已启用全部扩展来源'
                    : '已启用可用来源，未授权或不兼容的规则保持关闭。',
              );
            }
          } catch (_) {
            if (context.mounted && sameSession()) {
              _showSnack(context, '未能更新全部扩展来源，请稍后重试');
            }
          } finally {
            if (mounted && identical(_updatingAll, session)) {
              setState(() => _updatingAll = null);
            }
          }
        }

        final compact = MediaQuery.sizeOf(context).width < 760;
        final horizontalPadding = compact
            ? const EdgeInsets.symmetric(horizontal: 14)
            : const EdgeInsets.fromLTRB(24, 0, 20, 0);
        final topActions = _RuleTopActions(
          onRefresh: () => _refreshRules(context, ref),
          onAdd: () => _showImportSheet(context, ref),
          onHealth: _checkingHealth ? _cancelRuleHealth : _checkRuleHealth,
          checkingHealth: _checkingHealth,
        );
        final rulesByType = lists.installedByType;
        return AppChrome(
          active: ChromeDestination.settings,
          showSearch: false,
          title: '扩展来源',
          onBack: () => safeNavigateBack(context, fallbackRoute: '/settings'),
          trailing: topActions,
          compactAction: topActions,
          rightRail: _RuleStatsRail(lists),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  horizontalPadding.left,
                  6,
                  horizontalPadding.right,
                  0,
                ),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _RuleHero(
                        installedCount:
                            installed.length +
                            state.sourceCatalog.availablePlaybackRuleCount,
                        enabledCount:
                            lists.enabledCount +
                            state.sourceCatalog.activePlaybackRuleCount,
                        playbackCount: playbackCount,
                        catalogPlaybackCount:
                            state.sourceCatalog.activePlaybackRuleCount,
                        repositoryCount: lists.repositories.length + 1,
                        onOpenRepository: () =>
                            context.push('/profile/rules/repository'),
                        onEnableAll:
                            updatingAll ||
                                (lists.allEnabled &&
                                    packages.disabledIds.isEmpty)
                            ? null
                            : () => setAllEnabled(true),
                        onDisableAll:
                            updatingAll ||
                                (lists.enabledCount == 0 &&
                                    packages.enabledIds.isEmpty)
                            ? null
                            : () => setAllEnabled(false),
                        onReset: () {
                          if (sameRules()) {
                            ref
                                .read(animeControllerProvider.notifier)
                                .resetRulePlugins();
                          }
                        },
                      ),
                      const SizedBox(height: 16),
                      if (state.sourceCatalog.hasError)
                        const Padding(
                          padding: EdgeInsets.only(bottom: 16),
                          child: Text('自动来源暂时无法加载，请稍后重试。'),
                        )
                      else if (installed.isEmpty && packages.groups.isEmpty)
                        _RuleEmpty(
                          onOpenRepository: () =>
                              context.push('/profile/rules/repository'),
                        ),
                    ],
                  ),
                ),
              ),
              if (packages.groups.isNotEmpty)
                SliverPadding(
                  padding: horizontalPadding.copyWith(bottom: 16),
                  sliver: _AutomaticRulePackages(packages.groups, sameCatalog),
                ),
              if (installed.isNotEmpty)
                for (final type in RuleContentType.values) ...[
                  SliverPadding(
                    padding: horizontalPadding,
                    sliver: SliverToBoxAdapter(
                      child: _InstalledRuleGroupHeader(
                        type: type,
                        rules: rulesByType[type]!,
                        executableIds: lists.executableIds,
                        state: state.rulePlugins,
                        expanded: _expandedGroups.contains(type),
                        refreshing: _refreshingGroups.contains(type),
                        onToggleExpanded: () => setState(() {
                          if (!_expandedGroups.remove(type)) {
                            _expandedGroups.add(type);
                          }
                        }),
                        onSetEnabled: (rules, enabled) async {
                          if (!sameRules()) return;
                          await ref
                              .read(animeControllerProvider.notifier)
                              .setInstalledRulePluginsEnabled(
                                rules.map((rule) => rule.id),
                                enabled,
                              );
                        },
                        onRefresh: () => _refreshGroup(type),
                      ),
                    ),
                  ),
                  if (_expandedGroups.contains(type))
                    if (rulesByType[type]!.isEmpty)
                      SliverPadding(
                        padding: horizontalPadding,
                        sliver: SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                            child: Text(
                              '还没有安装这一类规则。',
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(color: _surfaceMuted(context)),
                            ),
                          ),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          horizontalPadding.left,
                          10,
                          horizontalPadding.right,
                          0,
                        ),
                        sliver: SliverList.builder(
                          itemCount: rulesByType[type]!.length,
                          itemBuilder: (_, index) {
                            final rule = rulesByType[type]![index];
                            return _InstalledRuleRow(
                              rule: rule,
                              state: state.rulePlugins,
                              health: _healthResults[rule.id],
                              onToggle: (value) async {
                                if (!sameRules()) return;
                                await _toggleRulePluginWithApproval(
                                  context,
                                  ref,
                                  state.rulePlugins,
                                  rule,
                                  value,
                                );
                              },
                              isCurrent: sameRules,
                              onRemove: () async {
                                if (!sameRules()) return;
                                try {
                                  await ref
                                      .read(animeControllerProvider.notifier)
                                      .uninstallRulePlugin(rule.id);
                                  if (!context.mounted || !sameSession()) {
                                    return;
                                  }
                                  final latest = ref
                                      .read(animeControllerProvider)
                                      .requireValue;
                                  if (!latest.rulePlugins.installedIds.contains(
                                    rule.id,
                                  )) {
                                    _showSnack(context, '已移除 ${rule.name}');
                                  }
                                } catch (_) {
                                  if (context.mounted && sameSession()) {
                                    _showSnack(context, '移除失败，请稍后重试');
                                  }
                                }
                              },
                            );
                          },
                        ),
                      ),
                  const SliverToBoxAdapter(child: SizedBox(height: 14)),
                ],
              const SliverPadding(padding: EdgeInsets.only(bottom: 120)),
            ],
          ),
        );
      },
    );
  }
}

class RuleRepositoryPage extends ConsumerStatefulWidget {
  const RuleRepositoryPage({super.key});

  @override
  ConsumerState<RuleRepositoryPage> createState() => _RuleRepositoryPageState();
}

class _RuleRepositoryPageState extends ConsumerState<RuleRepositoryPage> {
  _RuleLists? _lists;
  RuleContentType _type = RuleContentType.anime;

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.rulePlugins),
      builder: (context, state) {
        final lists = _lists = _RuleLists.forState(state, _lists);
        final rules = lists.forType(_type);
        bool current() {
          if (!mounted || !context.mounted) return false;
          final latest = ref.read(animeControllerProvider).value;
          return ref
                  .read(animeControllerProvider.notifier)
                  .isAccountViewCurrent &&
              identical(latest?.accountSession, state.accountSession) &&
              identical(latest?.rulePlugins, state.rulePlugins);
        }

        final compact = MediaQuery.sizeOf(context).width < 760;
        final topActions = _RuleTopActions(
          onAdd: () => _showImportSheet(context, ref),
        );
        return AppChrome(
          active: ChromeDestination.settings,
          showSearch: false,
          title: '来源合集',
          onBack: () =>
              safeNavigateBack(context, fallbackRoute: '/profile/rules'),
          trailing: topActions,
          compactAction: topActions,
          rightRail: _RepositoryRail(
            lists: lists,
            selected: _type,
            onSelected: (value) => setState(() => _type = value),
          ),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: compact
                    ? const EdgeInsets.fromLTRB(14, 6, 14, 16)
                    : const EdgeInsets.fromLTRB(24, 6, 20, 16),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _RepositoryHeader(
                        selected: _type,
                        repositories: lists.repositories,
                        onSelected: (value) => setState(() => _type = value),
                        onImport: () => _showRepositoryUrlDialog(context, ref),
                        onReviewSubscription: (url) async {
                          if (!current()) return;
                          try {
                            await _handleRepositoryAddress(
                              context,
                              ref,
                              url,
                              isCurrent: current,
                            );
                          } catch (error) {
                            if (context.mounted && current()) {
                              _showSnack(context, _friendlyImportError(error));
                            }
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: compact
                    ? const EdgeInsets.fromLTRB(14, 0, 14, 120)
                    : const EdgeInsets.fromLTRB(24, 0, 20, 120),
                sliver: SliverList.builder(
                  itemCount: rules.length,
                  itemBuilder: (_, index) {
                    final rule = rules[index];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _RepositoryRuleCard(
                        rule: rule,
                        state: state.rulePlugins,
                        onInstall: () {
                          if (!current()) return;
                          ref
                              .read(animeControllerProvider.notifier)
                              .installRulePlugin(rule.id);
                        },
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _RuleTopActions extends StatelessWidget {
  const _RuleTopActions({
    this.onRefresh,
    this.onAdd,
    this.onHealth,
    this.checkingHealth = false,
  });

  final VoidCallback? onRefresh;
  final VoidCallback? onAdd;
  final VoidCallback? onHealth;
  final bool checkingHealth;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onHealth != null)
          _RoundToolButton(
            icon: checkingHealth
                ? Icons.hourglass_top_rounded
                : Icons.speed_rounded,
            tooltip: checkingHealth ? '体检中' : '一键测速体检',
            onTap: onHealth!,
          ),
        if (onRefresh != null)
          _RoundToolButton(
            icon: Icons.refresh_rounded,
            tooltip: '刷新',
            onTap: onRefresh!,
          ),
        if (onAdd != null) ...[
          const SizedBox(width: 8),
          _RoundToolButton(
            icon: Icons.add_rounded,
            tooltip: '添加规则',
            onTap: onAdd!,
          ),
        ],
      ],
    );
  }
}

class _RuleHero extends StatelessWidget {
  const _RuleHero({
    required this.installedCount,
    required this.enabledCount,
    required this.playbackCount,
    required this.catalogPlaybackCount,
    required this.repositoryCount,
    required this.onOpenRepository,
    required this.onEnableAll,
    required this.onDisableAll,
    required this.onReset,
  });

  final int installedCount;
  final int enabledCount;
  final int playbackCount;
  final int catalogPlaybackCount;
  final int repositoryCount;
  final VoidCallback onOpenRepository;
  final VoidCallback? onEnableAll;
  final VoidCallback? onDisableAll;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AppPanel(
      borderColor: scheme.primary.withValues(alpha: 0.25),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionTitle(
            title: '扩展播放来源',
            icon: Icons.extension_outlined,
            subtitle:
                '番剧、电视剧、电影分开管理 · $repositoryCount 个合集'
                '${catalogPlaybackCount > 0 ? ' · 已自动启用 $catalogPlaybackCount 个来源' : ''}',
          ),
          const SizedBox(height: 16),
          SettingsMetricRow(
            boxKey: (label) => ValueKey('ruleMetric:$label'),
            items: [
              ('已安装', installedCount),
              ('已启用', enabledCount),
              ('用于找线路', playbackCount),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.icon(
                onPressed: onOpenRepository,
                icon: const Icon(Icons.inventory_2_outlined, size: 18),
                label: const Text('打开来源合集'),
              ),
              OutlinedButton.icon(
                onPressed: onEnableAll,
                icon: const Icon(Icons.toggle_on_outlined, size: 18),
                label: const Text('全部启用'),
              ),
              OutlinedButton.icon(
                onPressed: onDisableAll,
                icon: const Icon(Icons.toggle_off_outlined, size: 18),
                label: const Text('全部关闭'),
              ),
              OutlinedButton.icon(
                onPressed: onReset,
                icon: const Icon(Icons.restore_rounded, size: 18),
                label: const Text('恢复推荐规则'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AutomaticRulePackages extends ConsumerWidget {
  const _AutomaticRulePackages(this.groups, this.isCurrent);
  final List<_AutomaticRulePackageGroup> groups;
  final bool Function() isCurrent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _surfaceBorder(context), width: 0.75),
      ),
      sliver: SliverPadding(
        padding: const EdgeInsets.all(16),
        sliver: SliverList.builder(
          itemCount: groups.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return const Padding(
                padding: EdgeInsets.only(bottom: 10),
                child: SectionTitle(
                  title: '自动来源',
                  subtitle: '跟着在线服务自动更新，不用单独管理',
                ),
              );
            }
            return Column(
              children: [
                if (index > 1)
                  Divider(height: 1, color: _surfaceBorder(context)),
                _row(context, ref, groups[index - 1]),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    WidgetRef ref,
    _AutomaticRulePackageGroup group,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Icon(Icons.account_tree_outlined, color: _accent(context), size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  group.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    color: _surfaceText(context),
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  group.ids.length == 1
                      ? '可以提供 ${group.candidateRuleCount} 条播放线路'
                      : '同名来源已启用 ${group.enabledCount}/${group.ids.length}，'
                            '共 ${group.candidateRuleCount} 条线路，查找时自动去重',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: _surfaceMuted(context),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Switch(
            key: ValueKey('automaticRulePackage:${group.key}'),
            value: group.enabled,
            onChanged: (enabled) async {
              if (!context.mounted || !isCurrent()) return;
              final controller = ref.read(animeControllerProvider.notifier);
              final ids = group.ids;
              if (ids.length == 1) {
                await controller.toggleVideoSource(ids.single, enabled);
              } else {
                await controller.setVideoSourcesEnabled(ids, enabled);
              }
            },
          ),
        ],
      ),
    );
  }
}

class _AutomaticRules {
  _AutomaticRules(this.catalog) {
    final grouped = <String, _AutomaticRulePackageGroup>{};
    for (final source in catalog.sources) {
      final count = catalog.playbackRuleCountFor(source.id);
      if (count <= 0) continue;
      (source.enabled ? enabledIds : disabledIds).add(source.id);
      final name = source.displayName;
      final group = grouped.putIfAbsent(
        name.trim().toLowerCase(),
        () => _AutomaticRulePackageGroup(name),
      );
      group.ids.add(source.id);
      if (source.enabled) group.enabledCount++;
      group.candidateRuleCount += count;
    }
    groups = grouped.values.toList(growable: false);
  }

  final SourceCatalogState catalog;
  final enabledIds = <String>[];
  final disabledIds = <String>[];
  late final List<_AutomaticRulePackageGroup> groups;
}

class _AutomaticRulePackageGroup {
  _AutomaticRulePackageGroup(this.displayName);
  final String displayName;
  final ids = <String>[];
  late final key = ids.join('|');
  int enabledCount = 0;
  bool get enabled => enabledCount == ids.length;
  int candidateRuleCount = 0;
}

// An unsupported core cannot be made compatible by granting permissions.
extension on RulePlugin {
  bool get _supportsCore =>
      isRuleCoreVersionCompatible(effectiveManifest.minimumCoreVersion);
  bool get _canToggle => canResolveNatively && _supportsCore;
  String get _statusLabel => _supportsCore ? executionStatus.label : '版本不兼容';
}

class _InstalledRuleGroupHeader extends StatelessWidget {
  const _InstalledRuleGroupHeader({
    required this.type,
    required this.rules,
    required this.executableIds,
    required this.state,
    required this.expanded,
    required this.refreshing,
    required this.onToggleExpanded,
    required this.onSetEnabled,
    required this.onRefresh,
  });

  final RuleContentType type;
  final List<RulePlugin> rules;
  final Set<String> executableIds;
  final RulePluginState state;
  final bool expanded;
  final bool refreshing;
  final VoidCallback onToggleExpanded;
  final Future<void> Function(List<RulePlugin> rules, bool enabled)
  onSetEnabled;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    final executableRules = rules
        .where((rule) => executableIds.contains(rule.id))
        .toList(growable: false);
    final pending = rules
        .where((rule) => rule._canToggle && !state.hasApprovedPermissions(rule))
        .length;
    final enabledCount = executableRules
        .where((rule) => state.isEnabled(rule.id))
        .length;
    final allEnabled =
        executableRules.isNotEmpty && enabledCount == executableRules.length;
    final title = '${type.label}规则';

    Widget expandButton() => IconButton(
      key: ValueKey('ruleGroupExpand:${type.name}'),
      tooltip: expanded ? '收起$title' : '展开$title',
      onPressed: onToggleExpanded,
      icon: AnimatedRotation(
        turns: expanded ? 0.5 : 0,
        duration: const Duration(milliseconds: 180),
        child: const Icon(Icons.keyboard_arrow_down_rounded),
      ),
    );

    final refreshButton = OutlinedButton.icon(
      key: ValueKey('ruleGroupRefresh:${type.name}'),
      onPressed: refreshing ? null : onRefresh,
      icon: refreshing
          ? const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.refresh_rounded, size: 18),
      label: Text(refreshing ? '更新中' : '更新'),
    );
    final toggleButton = FilledButton.tonalIcon(
      key: ValueKey('ruleGroupToggle:${type.name}'),
      onPressed: executableRules.isEmpty
          ? null
          : () => onSetEnabled(executableRules, !allEnabled),
      icon: Icon(
        allEnabled ? Icons.toggle_off_outlined : Icons.toggle_on_outlined,
        size: 19,
      ),
      label: Text(allEnabled ? '全部关闭' : '全部开启'),
    );

    return AppPanel(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final heading = SectionTitle(
            title: title,
            subtitle:
                '${rules.length} 个已安装 · '
                '$enabledCount/${executableRules.length} 个可用的已开启'
                '${pending > 0 ? ' · $pending 个需单独授权' : ''}',
          );
          if (constraints.maxWidth < 720) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: heading),
                    expandButton(),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [refreshButton, toggleButton],
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: heading),
              refreshButton,
              const SizedBox(width: 8),
              toggleButton,
              const SizedBox(width: 4),
              expandButton(),
            ],
          );
        },
      ),
    );
  }
}

class _InstalledRuleRow extends StatelessWidget {
  const _InstalledRuleRow({
    required this.rule,
    required this.state,
    this.health,
    required this.onToggle,
    required this.isCurrent,
    required this.onRemove,
  });

  final RulePlugin rule;
  final RulePluginState state;
  final RuleHealthProbeResult? health;
  final ValueChanged<bool> onToggle;
  final bool Function() isCurrent;
  final Future<void> Function() onRemove;

  @override
  Widget build(BuildContext context) {
    final canExecute = rule._canToggle;
    final effectiveEnabled =
        state.isEnabled(rule.id) &&
        canExecute &&
        state.hasApprovedPermissions(rule);
    return Padding(
      key: ValueKey('installedRule:${rule.id}'),
      padding: const EdgeInsets.only(bottom: 10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _surfaceHigh(context),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _surfaceBorder(context)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
          child: Row(
            children: [
              Icon(
                effectiveEnabled
                    ? Icons.power_settings_new
                    : Icons.power_off_outlined,
                color: effectiveEnabled
                    ? _accent(context)
                    : _surfaceMuted(context),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _RuleCardText(rule: rule, state: state),
                    if (health != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          health!.label,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color:
                                    health!.status == RuleHealthStatus.healthy
                                    ? Colors.green.shade700
                                    : health!.status == RuleHealthStatus.slow
                                    ? Colors.orange.shade700
                                    : Theme.of(context).colorScheme.error,
                              ),
                        ),
                      ),
                  ],
                ),
              ),
              Tooltip(
                message: canExecute ? '开启或关闭这个规则' : rule._statusLabel,
                child: Switch(
                  key: ValueKey('ruleToggle:${rule.id}'),
                  value: effectiveEnabled,
                  onChanged: canExecute ? onToggle : null,
                ),
              ),
              IconButton(
                tooltip: '更多操作',
                onPressed: () =>
                    _showRuleActionSheet(context, rule, isCurrent, onRemove),
                icon: const Icon(Icons.more_vert_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

void _showRuleActionSheet(
  BuildContext context,
  RulePlugin rule,
  bool Function() isCurrent,
  Future<void> Function() onRemove,
) {
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: _surfaceHigh(context),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                rule.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  color: _surfaceText(context),
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 10),
              if (rule.baseUrl.trim().isNotEmpty) ...[
                _RuleAction(
                  icon: Icons.open_in_browser_rounded,
                  title: '打开原站',
                  subtitle: '跳到规则对应的网站，手动完成验证或查找资源',
                  onTap: () async {
                    Navigator.of(sheetContext).pop();
                    if (isCurrent()) {
                      await _openRuleSite(context, rule, isCurrent);
                    }
                  },
                ),
              ],
              _RuleAction(
                icon: Icons.delete_outline,
                title: '移除规则',
                subtitle: '从已安装列表移除，同时撤销这条规则的授权',
                destructive: true,
                onTap: () async {
                  Navigator.of(sheetContext).pop();
                  await onRemove();
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _RuleAction extends StatelessWidget {
  const _RuleAction({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.destructive = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final color = destructive
        ? Theme.of(context).colorScheme.error
        : _surfaceText(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        height: 72,
        child: Row(
          children: [
            Icon(icon, color: color),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: color,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: _surfaceMuted(context),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RepositoryHeader extends StatelessWidget {
  const _RepositoryHeader({
    required this.selected,
    required this.repositories,
    required this.onSelected,
    required this.onImport,
    required this.onReviewSubscription,
  });

  final RuleContentType selected;
  final List<RuleRepositoryRecord> repositories;
  final ValueChanged<RuleContentType> onSelected;
  final VoidCallback onImport;
  final ValueChanged<String> onReviewSubscription;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: SectionTitle(
                  title: '自定义仓库',
                  subtitle: '预览扩展来源，整组订阅启用或挑选安装',
                ),
              ),
              OutlinedButton.icon(
                onPressed: onImport,
                icon: const Icon(Icons.add_link_rounded),
                label: const Text('粘贴仓库地址'),
              ),
            ],
          ),
          const SizedBox(height: 14),
          DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Text(
                '支持标准自定义规则订阅地址。确认订阅后，应用运行时会定期刷新。新增或变更的规则不会自动启用，点订阅名称可整组重新确认。',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          SegmentedButton<RuleContentType>(
            segments: [
              for (final type in RuleContentType.values)
                ButtonSegment(
                  value: type,
                  label: Text(
                    type.label,
                    key: ValueKey('ruleRepositorySegment:${type.name}'),
                  ),
                  icon: Icon(_iconForType(type)),
                ),
            ],
            selected: {selected},
            onSelectionChanged: (value) => onSelected(value.first),
          ),
          if (repositories.isNotEmpty) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final repository in repositories)
                  if (repository.url.isEmpty)
                    SmallBadge(
                      label: '${repository.name} · ${repository.ruleCount}',
                      active: true,
                    )
                  else
                    ActionChip(
                      label: Text(
                        '${repository.name} · ${repository.ruleCount}'
                        '${repository.autoRefresh ? ' · 定时刷新' : ''}',
                      ),
                      tooltip: '预览订阅并确认权限',
                      onPressed: () => onReviewSubscription(repository.url),
                    ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _RepositoryRuleCard extends StatelessWidget {
  const _RepositoryRuleCard({
    required this.rule,
    required this.state,
    required this.onInstall,
  });

  final RulePlugin rule;
  final RulePluginState state;
  final VoidCallback onInstall;

  @override
  Widget build(BuildContext context) {
    final installed = state.isInstalled(rule.id);
    return AppPanel(
      child: Row(
        children: [
          Expanded(
            child: _RuleCardText(rule: rule, state: state),
          ),
          const SizedBox(width: 12),
          TextButton(
            onPressed: installed ? null : onInstall,
            child: Text(installed ? '已安装' : '安装'),
          ),
        ],
      ),
    );
  }
}

class _RuleCardText extends StatelessWidget {
  const _RuleCardText({required this.rule, required this.state});

  final RulePlugin rule;
  final RulePluginState state;

  @override
  Widget build(BuildContext context) {
    final canToggle = rule._canToggle;
    final pending = canToggle && !state.hasApprovedPermissions(rule);
    return Column(
      key: ValueKey('ruleCard:${rule.id}'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                rule.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  color: _surfaceText(context),
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            const SizedBox(width: 8),
            SmallBadge(label: rule.version, active: true),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            SmallBadge(label: _ruleEngineLabel(rule.engine)),
            SmallBadge(label: rule.sourceLabel),
            SmallBadge(
              label: rule.effectiveManifest.trustLevel.label,
              active:
                  rule.effectiveManifest.trustLevel == RuleTrustLevel.official,
            ),
            if (rule.requiresCaptcha) const SmallBadge(label: '需验证码'),
            SmallBadge(
              label: pending ? '待授权' : rule._statusLabel,
              active: canToggle && !pending,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '更新时间：${rule.updateLabel}',
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: _surfaceMuted(context)),
        ),
        const SizedBox(height: 4),
        Text(
          pending ? '开启前请先确认这条规则的权限。' : _ruleDisplayNote(rule),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: _surfaceMuted(context)),
        ),
      ],
    );
  }
}

Future<void> _toggleRulePluginWithApproval(
  BuildContext context,
  WidgetRef ref,
  RulePluginState state,
  RulePlugin rule,
  bool enabled,
) async {
  final controller = ref.read(animeControllerProvider.notifier);
  // A new account can be active before its rule list replaces the old view.
  if (!controller.isAccountViewCurrent ||
      !identical(ref.read(animeControllerProvider).value?.rulePlugins, state)) {
    _showSnack(context, '规则列表正在更新，请稍后重试');
    return;
  }
  if (!enabled || state.hasApprovedPermissions(rule)) {
    await controller.toggleRulePlugin(rule.id, enabled);
    return;
  }
  final version = controller.accountContextVersion;
  final digest = rule.effectiveManifest.permissionDigest;
  final approved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => _RulePermissionDialog(rule: rule),
  );
  if (approved != true || !context.mounted) return;
  if (!controller.isAccountContextCurrent(version)) {
    _showSnack(context, '账号已切换，请重新确认规则权限');
    return;
  }
  try {
    final enabled = await controller.approveRulePluginPermissionsAndEnable(
      rule.id,
      expectedDigest: digest,
      expectedAccountContextVersion: version,
    );
    if (!enabled &&
        context.mounted &&
        controller.isAccountContextCurrent(version)) {
      _showSnack(context, '规则已变更，请重新确认权限');
    }
  } catch (_) {
    if (context.mounted && controller.isAccountContextCurrent(version)) {
      _showSnack(context, '未能保存规则权限，请稍后重试');
    }
  }
}

class _RulePermissionDialog extends StatelessWidget {
  const _RulePermissionDialog({required this.rule});

  final RulePlugin rule;

  @override
  Widget build(BuildContext context) {
    final manifest = rule.effectiveManifest;
    final customHeaders = <String>[
      if (manifest.customReferer) 'Referer',
      if (manifest.customOrigin) 'Origin',
      if (manifest.customUserAgent) 'User-Agent',
    ];
    return AlertDialog(
      title: const Text('确认规则权限'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${manifest.name} · ${manifest.version}',
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              _PermissionLine(label: '来源', value: manifest.sourceRepository),
              _PermissionLine(
                label: '版本指纹',
                value: _permissionFingerprint(manifest.contentHash),
                monospace: true,
              ),
              _PermissionLine(label: '信任等级', value: manifest.trustLevel.label),
              _PermissionLine(
                label: '页面域名',
                value: _permissionList(manifest.pageDomains),
              ),
              _PermissionLine(
                label: '媒体域名',
                value: _permissionList(manifest.mediaDomains),
              ),
              _PermissionLine(
                label: 'JavaScript',
                value: _permissionBool(manifest.javascript),
              ),
              _PermissionLine(
                label: 'Cookie',
                value: manifest.cookiePolicy.label,
              ),
              _PermissionLine(
                label: 'WebView',
                value: _permissionBool(manifest.webViewSniffing),
              ),
              _PermissionLine(
                label: '不加密的连接（HTTP）',
                value: _permissionBool(manifest.cleartextHttp),
              ),
              _PermissionLine(
                label: '自定义请求头',
                value: _permissionList(customHeaders),
              ),
              const SizedBox(height: 10),
              Text(
                '这次只授权当前这个版本；规则更新后会再问你一次。',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: _surfaceMuted(context)),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('批准并启用'),
        ),
      ],
    );
  }
}

class _PermissionLine extends StatelessWidget {
  const _PermissionLine({
    required this.label,
    required this.value,
    this.monospace = false,
  });

  final String label;
  final String value;
  final bool monospace;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              label,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: _surfaceMuted(context)),
            ),
          ),
          Expanded(
            child: SelectableText(
              value.trim().isEmpty ? '无' : value,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontFamily: monospace ? 'monospace' : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _permissionBool(bool enabled) => enabled ? '允许' : '不允许';

String _permissionList(Iterable<String> values) {
  final normalized = values.where((value) => value.trim().isNotEmpty).toList();
  return normalized.isEmpty ? '无' : normalized.join('、');
}

/// 只展示指纹前 8 位，完整摘要对用户没有判断价值。
String _permissionFingerprint(String hash) {
  final normalized = hash.trim();
  if (normalized.length <= 8) return normalized;
  return normalized.substring(0, 8);
}

/// 把内部引擎代号换成可读的规则类型名，避免 `xbpq` / `drpy-js` 这类裸代号上屏。
String _ruleEngineLabel(String engine) {
  return switch (engine.trim().toLowerCase()) {
    'xbpq' => 'XBPQ 规则',
    'drpy-js' => 'drpy 规则',
    'animeko-web-selector' => '网页规则',
    'animeko-rss' => '订阅来源',
    'tvbox-json-api' || 'tvbox-xml-api' => 'TVBox 接口',
    'tvbox-spider' => 'TVBox 扩展',
    'android-csp' || 'csp' => 'CSP 规则',
    'native' => '原生解析',
    'aikanbot-api' || 'sorani-api' || 'xgcartoon-api' => '站点接口',
    'repository-link' => '合集地址',
    _ => '其他规则',
  };
}

const _siteNote = '仅保存站点，可从更多操作打开原站。要自动查线，请导入完整规则。';

String _ruleDisplayNote(RulePlugin rule) {
  if (!rule._supportsCore) return '当前版本不支持这条规则，请更新 Zeluna 后再试。';
  final reason = rule.unsupportedReason?.trim() ?? '';
  // Older clients stored this instruction, but there is no in-app parser editor.
  if (reason == '手动新建规则还缺少播放页 XPath 字段，请继续补全后再启用播放。') return _siteNote;
  if (!rule.canResolveNatively && reason.isNotEmpty) return reason;
  if (rule.canResolveNatively) {
    return rule.note.trim().isEmpty ? '这个来源可以直接用来找线路。' : rule.note;
  }
  return switch (rule.executionStatus) {
    RuleExecutionStatus.needsWebView => '需要你在网页里手动过一次验证。',
    RuleExecutionStatus.needsPrivateAuth => '需要登录、Cookie 或其他私密授权后才能使用。',
    RuleExecutionStatus.missingConfig => '这条规则信息不全，暂时用不了。',
    RuleExecutionStatus.unsupportedEngine => '这类来源暂时不支持。',
    RuleExecutionStatus.executable => rule.note,
  };
}

Uri? _ruleSite(RulePlugin rule) {
  final uri = Uri.tryParse(rule.baseUrl.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      !RuleUrlPolicy(rule.effectiveManifest).allows(uri, RuleUrlPurpose.page)) {
    return null;
  }
  try {
    if (uri.port < 1 ||
        uri.port > 65535 ||
        Uri.decodeComponent(uri.host).contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
      return null;
    }
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
  return uri;
}

Future<void> _openRuleSite(
  BuildContext context,
  RulePlugin rule,
  bool Function() isCurrent,
) async {
  final uri = _ruleSite(rule);
  if (uri == null) {
    _showSnack(context, '这个规则没有可打开的网站地址');
    return;
  }
  try {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
  } catch (_) {
    // The OS may reject the request even with a valid address.
  }
  if (context.mounted && isCurrent()) {
    _showSnack(context, '无法打开网站，请检查浏览器设置');
  }
}

class _RuleEmpty extends StatelessWidget {
  const _RuleEmpty({required this.onOpenRepository});

  final VoidCallback onOpenRepository;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      child: Column(
        children: [
          Icon(Icons.extension_off_outlined, color: _accent(context)),
          const SizedBox(height: 12),
          Text(
            '还没有扩展来源',
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: _surfaceText(context),
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '可从来源合集添加推荐项。日常播放主要靠在线服务；扩展来源用于补充更多线路。',
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: _surfaceMuted(context)),
          ),
          const SizedBox(height: 14),
          FilledButton(onPressed: onOpenRepository, child: const Text('去来源合集')),
        ],
      ),
    );
  }
}

class _RuleStatsRail extends StatelessWidget {
  const _RuleStatsRail(this.lists);
  final _RuleLists lists;

  @override
  Widget build(BuildContext context) {
    final counts = lists.counts;
    return SettingsStatusRail(
      title: '规则状态',
      subtitle: '番剧、电视剧、电影分开管理',
      values: [
        for (final type in RuleContentType.values)
          (
            _iconForType(type),
            type.label,
            '${counts[type]!.installed}/${counts[type]!.total}',
          ),
      ],
      noteTitle: '筛选原则',
      notes: const [
        '只收信息齐全、能搜索、分类清楚的来源',
        '不收直播、教育，以及要登录网盘或走本地代理的来源',
        '番剧、电视剧、电影分别安装和启停',
      ],
    );
  }
}

class _RepositoryRail extends StatelessWidget {
  const _RepositoryRail({
    required this.lists,
    required this.selected,
    required this.onSelected,
  });

  final _RuleLists lists;
  final RuleContentType selected;
  final ValueChanged<RuleContentType> onSelected;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(0, 6, 20, 24),
      children: [
        AppPanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionTitle(title: '仓库分组'),
              const SizedBox(height: 12),
              for (final type in RuleContentType.values)
                SettingsRailRow(
                  key: ValueKey('ruleRepositoryRail:${type.name}'),
                  title: type.label,
                  value: '${lists.counts[type]!.total}',
                  selected: type == selected,
                  onTap: () => onSelected(type),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _RoundToolButton extends StatelessWidget {
  const _RoundToolButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _surfaceHigh(context),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: _surfaceBorder(context)),
          ),
          child: SizedBox(
            width: 40,
            height: 38,
            child: Icon(icon, color: _surfaceText(context)),
          ),
        ),
      ),
    );
  }
}

IconData _iconForType(RuleContentType type) {
  return switch (type) {
    RuleContentType.anime => Icons.auto_awesome_motion_outlined,
    RuleContentType.series => Icons.live_tv_outlined,
    RuleContentType.movie => Icons.movie_outlined,
  };
}

void _showImportSheet(BuildContext context, WidgetRef ref) {
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetContext) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.add_circle_outline, color: _accent(context)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '添加规则',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: _surfaceText(context),
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _ImportAction(
                icon: Icons.edit_note_rounded,
                title: '手动添加站点',
                subtitle: '仅保存站点，方便打开原站，不会自动查线',
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _showManualRuleDialog(context, ref);
                },
              ),
              const SizedBox(height: 10),
              _ImportAction(
                icon: Icons.inventory_2_outlined,
                title: '从来源合集导入',
                subtitle: '可安装推荐项，也可粘贴自己的合集地址',
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (context.mounted) {
                      context.push('/profile/rules/repository');
                    }
                  });
                },
              ),
              const SizedBox(height: 10),
              _ImportAction(
                icon: Icons.content_paste_go_rounded,
                title: '从剪贴板导入',
                subtitle: '读取剪贴板里的规则 JSON 或 TVBox 配置并导入',
                onTap: () async {
                  Navigator.of(sheetContext).pop();
                  await _importFromClipboard(context, ref);
                },
              ),
              const SizedBox(height: 10),
              _ImportAction(
                icon: Icons.add_link_rounded,
                title: '粘贴 GitHub 仓库或规则文件地址',
                subtitle: '先预览内容，再整组启用或挑选安装',
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _showRepositoryUrlDialog(context, ref);
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _ImportAction extends StatelessWidget {
  const _ImportAction({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _surfaceHigh(context),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _surfaceBorder(context)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 13, 12, 13),
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: _accent(context).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: Icon(icon, color: _accent(context)),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: _surfaceText(context),
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: _surfaceMuted(context),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: _surfaceMuted(context)),
            ],
          ),
        ),
      ),
    );
  }
}

// One route owns one submission. Child previews return to their caller, so
// a late response cannot dismiss the next dialog or start a second write.
class _ImportDialog<T> extends StatefulWidget {
  const _ImportDialog(this.builder);

  final Widget Function(BuildContext context, _ImportStep<T> step) builder;

  @override
  State<_ImportDialog<T>> createState() => _ImportStep<T>();
}

class _ImportStep<T> extends State<_ImportDialog<T>> {
  bool busy = false;

  void change(VoidCallback update) => setState(update);

  VoidCallback? submit(Future<T> Function()? action) {
    if (busy || action == null) return null;
    return () async {
      if (busy || !mounted) return;
      final route = ModalRoute.of(context);
      if (route == null || !route.isCurrent) return;
      setState(() => busy = true);
      try {
        final result = await action();
        if (mounted && route.isCurrent) Navigator.of(context).pop(result);
      } catch (error) {
        if (!mounted || !route.isCurrent) return;
        setState(() => busy = false);
        _showSnack(context, _friendlyImportError(error));
      }
    };
  }

  Widget get cancel => TextButton(
    onPressed: busy ? null : () => Navigator.of(context).pop(),
    child: const Text('取消'),
  );

  Widget confirm(
    String label,
    IconData icon,
    Future<T> Function()? action, {
    String pending = '读取中',
  }) => FilledButton.icon(
    onPressed: submit(action),
    icon: busy
        ? TickerMode(
            enabled: ModalRoute.isCurrentOf(context) == true,
            child: const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : Icon(icon),
    label: Text(busy ? pending : label),
  );

  @override
  Widget build(BuildContext context) => widget.builder(context, this);
}

Widget _importChoices(
  BuildContext context, {
  required String description,
  required double height,
  required int count,
  required IndexedWidgetBuilder item,
  String? warning,
  String? empty,
}) => SizedBox(
  width: 680,
  height: height,
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        description,
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: _surfaceMuted(context)),
      ),
      if (warning != null) ...[
        const SizedBox(height: 6),
        Text(
          warning,
          style: TextStyle(color: Theme.of(context).colorScheme.tertiary),
        ),
      ],
      const SizedBox(height: 12),
      Expanded(
        child: count == 0 && empty != null
            ? Center(child: Text(empty))
            : ListView.separated(
                itemCount: count,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: item,
              ),
      ),
    ],
  ),
);

Future<void> _importFromClipboard(BuildContext context, WidgetRef ref) async {
  final controller = ref.read(animeControllerProvider.notifier);
  final version = controller.accountContextVersion;
  try {
    _checkImportAccount(controller, version);
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!context.mounted) return;
    _checkImportAccount(controller, version);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) throw const FormatException('剪贴板里没有可导入内容');
    final bundle = const RuleImporter().importFromText(text);
    await _showRuleSelectionDialog(context, ref, bundle);
  } catch (error) {
    if (context.mounted) _showSnack(context, _friendlyImportError(error));
  }
}

Future<void> _handleRepositoryAddress(
  BuildContext context,
  WidgetRef ref,
  String url, {
  bool Function()? isCurrent,
}) async {
  final trimmed = url.trim();
  if (trimmed.isEmpty) throw const FormatException('请输入 GitHub 仓库或规则文件地址');
  final controller = ref.read(animeControllerProvider.notifier);
  final version = controller.accountContextVersion;
  final RuleImportBundle? bundle;
  if (GitHubRuleRepositoryScanner.isRepositoryUrl(trimmed)) {
    final scan = await const GitHubRuleRepositoryScanner().scan(trimmed);
    if (!context.mounted || isCurrent?.call() == false) return;
    _checkImportAccount(controller, version);
    bundle = await _showGitHubCandidateDialog(context, scan);
  } else {
    bundle = await const RuleImporter().importFromUrl(trimmed);
  }
  if (bundle == null || !context.mounted || isCurrent?.call() == false) return;
  _checkImportAccount(controller, version);
  await _showRuleSelectionDialog(context, ref, bundle);
}

Future<RuleImportBundle?> _showGitHubCandidateDialog(
  BuildContext context,
  GitHubRepositoryScan scan,
) {
  String? selectedUrl;
  return showDialog<RuleImportBundle>(
    context: context,
    builder: (_) => _ImportDialog<RuleImportBundle>((context, step) {
      final colors = Theme.of(context).colorScheme;
      return AlertDialog(
        title: Text('扫描结果 · ${scan.name}'),
        content: _importChoices(
          context,
          height: 480,
          description: '这个仓库用的是 ${scan.defaultBranch} 分支。挑一个文件看看内容，不会一次性全导进来。',
          warning: scan.truncated ? '仓库文件太多，这里只列出了一部分。' : null,
          empty: '这个仓库里没有能导入的规则文件',
          count: scan.candidates.length,
          item: (context, index) {
            final candidate = scan.candidates[index];
            return CheckboxListTile(
              value: selectedUrl == candidate.rawUrl,
              onChanged: candidate.canImport
                  ? (selected) => step.change(() {
                      selectedUrl = selected == true ? candidate.rawUrl : null;
                    })
                  : null,
              title: Text(candidate.path),
              subtitle: Text(
                candidate.blockedReason ??
                    '${candidate.sizeLabel} · 先看内容，再决定装哪些',
              ),
              secondary: Icon(
                candidate.canImport
                    ? Icons.description_outlined
                    : Icons.error_outline_rounded,
                color: candidate.canImport ? colors.primary : colors.error,
              ),
              controlAffinity: ListTileControlAffinity.trailing,
            );
          },
        ),
        actions: [
          step.cancel,
          step.confirm(
            '预览规则',
            Icons.preview_outlined,
            selectedUrl == null
                ? null
                : () => const RuleImporter().importFromUrl(selectedUrl!),
          ),
        ],
      );
    }),
  );
}

Future<void> _showRuleSelectionDialog(
  BuildContext context,
  WidgetRef ref,
  RuleImportBundle bundle,
) async {
  final controller = ref.read(animeControllerProvider.notifier);
  final accountVersion = controller.accountContextVersion;
  final isRemote = bundle.sourceUrl.trim().isNotEmpty;
  final selectedIds = <String>{};

  Future<String> install({required bool enable}) async {
    _checkImportAccount(controller, accountVersion);
    final result = await controller.importSelectedRulePlugins(
      repositoryName: bundle.name,
      isComplete: bundle.isComplete,
      rules: enable
          ? bundle.rules
          : bundle.rules
                .where((rule) => selectedIds.contains(rule.id))
                .toList(),
      sourceUrl: bundle.sourceUrl,
      enable: enable,
    );
    return enable
        ? '${isRemote ? '已订阅' : '已安装'} ${result.installedCount} 条规则，已启用 ${result.enabledCount} 条'
        : '已安装 ${result.installedCount} 条规则，未额外启用';
  }

  final message = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ImportDialog<String>(
      (context, step) => AlertDialog(
        title: Text('预览规则 · ${bundle.name}'),
        content: _importChoices(
          context,
          height: 460,
          description:
              '这些规则来自外部来源。整组启用即批准下列可用规则的当前版本及所列权限；新增或变更后需重新确认。只想安装部分规则，可勾选后选「仅安装所选」。',
          count: bundle.rules.length,
          item: (context, index) {
            final rule = bundle.rules[index];
            final manifest = rule.effectiveManifest;
            final capabilities = <String>[
              if (manifest.javascript) 'JavaScript',
              if (manifest.webViewSniffing) 'WebView',
              if (manifest.cookiePolicy != RuleCookiePolicy.none)
                'Cookie（${manifest.cookiePolicy.label}）',
              if (manifest.cleartextHttp) 'HTTP',
              if (manifest.customReferer) 'Referer',
              if (manifest.customOrigin) 'Origin',
              if (manifest.customUserAgent) 'User-Agent',
            ];
            return CheckboxListTile(
              value: selectedIds.contains(rule.id),
              onChanged: step.busy
                  ? null
                  : (selected) => step.change(() {
                      if (selected == true) {
                        selectedIds.add(rule.id);
                      } else {
                        selectedIds.remove(rule.id);
                      }
                    }),
              title: Text(rule.name),
              subtitle: Text(
                '${rule.contentLabel} · ${_ruleEngineLabel(rule.engine)} · '
                '${rule._statusLabel} · ${manifest.version}\n'
                '页面域名：${_permissionList(manifest.pageDomains)}\n'
                '附加权限：${_permissionList(capabilities)}',
              ),
              secondary: Icon(
                Icons.rule_folder_outlined,
                color: _accent(context),
              ),
            );
          },
        ),
        actions: [
          step.cancel,
          OutlinedButton(
            onPressed: step.submit(
              selectedIds.isEmpty ? null : () => install(enable: false),
            ),
            child: const Text('仅安装所选'),
          ),
          step.confirm(
            isRemote ? '订阅并启用' : '全部安装并启用',
            Icons.download_done_rounded,
            () => install(enable: true),
            pending: '正在导入',
          ),
        ],
      ),
    ),
  );
  if (message != null &&
      context.mounted &&
      controller.isAccountContextCurrent(accountVersion)) {
    _showSnack(context, message);
  }
}

void _checkImportAccount(AnimeController controller, int version) {
  if (!controller.isAccountViewCurrent ||
      !controller.isAccountContextCurrent(version)) {
    throw const FormatException('账号已切换，请重新打开规则预览。');
  }
}

void _showRepositoryUrlDialog(BuildContext context, WidgetRef ref) {
  final controller = ref.read(animeControllerProvider.notifier);
  final version = controller.accountContextVersion;
  if (!controller.isAccountViewCurrent) return;
  var url = '';
  showDialog<void>(
    context: context,
    builder: (_) => _ImportDialog<void>(
      (context, step) => AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
        title: const Text('添加自定义仓库'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '粘贴仓库地址会先列出里面的文件；直接粘贴规则文件地址就会跳到规则预览。',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: _surfaceMuted(context),
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  onChanged: (value) => url = value,
                  autofocus: true,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'GitHub 仓库或规则文件地址',
                    hintText: 'https://github.com/owner/repo',
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '订阅并启用后会在应用运行时定期刷新；也可只安装所选规则。',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: _surfaceMuted(context),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          step.cancel,
          step.confirm('扫描 / 预览', Icons.manage_search_rounded, () async {
            _checkImportAccount(controller, version);
            await _handleRepositoryAddress(context, ref, url);
          }),
        ],
      ),
    ),
  );
}

Future<void> _showManualRuleDialog(BuildContext context, WidgetRef ref) async {
  final controller = ref.read(animeControllerProvider.notifier);
  final version = controller.accountContextVersion;
  if (!controller.isAccountViewCurrent) return;
  var name = '';
  var baseUrl = '';
  var searchUrl = '';
  var type = RuleContentType.anime;

  bool current() =>
      context.mounted &&
      controller.isAccountViewCurrent &&
      controller.isAccountContextCurrent(version);
  Future<String?> save() async {
    _checkImportAccount(controller, version);
    if (name.isEmpty || baseUrl.isEmpty) {
      throw const FormatException('请填写站点名称和主页');
    }
    final key = stableRuleKey(
      ruleId: 'manual:${name.toLowerCase()}',
      engine: 'native',
      sourceRepository: baseUrl,
      contentHash: stableDigest('${type.name}|$searchUrl'),
    );
    final rule = {
      'id': 'custom:$key',
      'name': name,
      'source': 'custom',
      'contentType': type.name,
      'engine': 'native',
      'baseUrl': baseUrl,
      'searchUrl': searchUrl,
      'searchable': false,
      'quickSearch': false,
      'filterable': false,
      'unsupportedReason': _siteNote,
    };
    final site = RulePlugin.fromJson(rule);
    if (_ruleSite(site) == null) {
      throw const FormatException('请填写可打开的 http 或 https 站点主页');
    }
    // Use the inventory's own alias resolution. Saving a website must not
    // replace a working parser or change an existing permission decision.
    String? existingMessage({required bool preview}) {
      final plugins = ref
          .read(animeControllerProvider)
          .requireValue
          .rulePlugins;
      // Normalization can drop an alias. Re-resolve the submitted site
      // against the surviving inventory as well as the preview.
      final match = RulePluginRepository(
        extraRules: [...plugins.customRules, site],
      ).byId(site.id);
      if (match == null || !plugins.isInstalled(match.id)) return null;
      if (!preview && !plugins.isEnabled(match.id)) return null;
      return '「${match.name}」已在列表中，保留原有设置';
    }

    final previous = existingMessage(preview: true);
    if (previous != null) return previous;
    try {
      final result = await controller.importRuleRepositoryText(
        jsonEncode({
          'name': '手动规则',
          'rules': [rule],
        }),
      );
      if (result.installedCount == 0) {
        throw const FormatException('未保存站点，请检查名称和地址');
      }
      if (!current()) return null;
      // Another import can finish while this save waits in the account queue.
      return existingMessage(preview: false) ?? '已保存站点「${site.name}」，未启用自动查线';
    } catch (_) {
      if (!current()) return null;
      rethrow;
    }
  }

  final message = await showDialog<String>(
    context: context,
    builder: (_) => _ImportDialog<String?>(
      (context, step) => AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
        title: const Text('手动添加站点'),
        scrollable: true,
        content: SizedBox(
          width: 540,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('保存后可打开原站。要自动查线，请导入完整规则。'),
              const SizedBox(height: 12),
              TextField(
                enabled: !step.busy,
                onChanged: (value) => name = value.trim(),
                decoration: const InputDecoration(labelText: '站点名称'),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<RuleContentType>(
                initialValue: type,
                decoration: const InputDecoration(labelText: '内容类型'),
                items: [
                  for (final value in RuleContentType.values)
                    DropdownMenuItem(value: value, child: Text(value.label)),
                ],
                onChanged: step.busy
                    ? null
                    : (value) {
                        if (value != null) type = value;
                      },
              ),
              const SizedBox(height: 12),
              TextField(
                enabled: !step.busy,
                onChanged: (value) => baseUrl = value.trim(),
                decoration: const InputDecoration(
                  labelText: '站点主页',
                  hintText: 'https://example.com',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                enabled: !step.busy,
                onChanged: (value) => searchUrl = value.trim(),
                decoration: const InputDecoration(
                  labelText: '搜索地址（选填，仅记录）',
                  hintText: 'https://example.com/search?wd=@keyword',
                ),
              ),
            ],
          ),
        ),
        actions: [
          step.cancel,
          FilledButton(onPressed: step.submit(save), child: const Text('保存')),
        ],
      ),
    ),
  );
  if (message != null && context.mounted && current()) {
    _showSnack(context, message);
  }
}

String _friendlyImportError(Object error) {
  final text = error.toString().replaceFirst('FormatException: ', '');
  if (text.contains('SocketException')) return '仓库地址无法访问，请检查网络或地址';
  if (text.contains('TimeoutException')) return '仓库请求超时';
  return text;
}

Future<void> _refreshRules(
  BuildContext context,
  WidgetRef ref, {
  String? groupLabel,
}) async {
  final controller = ref.read(animeControllerProvider.notifier);
  final version = controller.accountContextVersion;
  bool current() =>
      controller.isAccountViewCurrent &&
      controller.isAccountContextCurrent(version);
  if (!current()) return;
  final bool managedRefreshed;
  final RuleRepositoryRefreshResult result;
  try {
    managedRefreshed = await controller.refreshManagedCommunityRules();
    if (!context.mounted || !current()) return;
    result = await controller.refreshRuleRepositories();
  } catch (_) {
    if (context.mounted && current()) _showSnack(context, '规则更新失败，请稍后重试');
    return;
  }
  if (!context.mounted || !current()) return;
  final prefix = groupLabel == null ? '播放规则' : '$groupLabel规则';
  if (!result.hasRemoteRepositories) {
    _showSnack(
      context,
      managedRefreshed ? '$prefix与托管规则已更新' : '$prefix已同步到当前内置版本',
    );
    return;
  }
  if (result.failedCount == 0) {
    _showSnack(
      context,
      managedRefreshed
          ? '已更新$prefix与托管规则 · ${result.refreshedCount} 个仓库，${result.ruleCount} 条规则'
          : '已更新$prefix · ${result.refreshedCount} 个仓库，${result.ruleCount} 条规则',
    );
    return;
  }
  _showSnack(
    context,
    '$prefix更新完成：${result.refreshedCount} 个成功，'
    '${result.failedCount} 个失败',
  );
}

void _showSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}
