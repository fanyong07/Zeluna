import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../app/anime_app.dart';
import '../catalog/catalog_page.dart';
import '../core/safety/content_safety.dart';
import '../data/anime_controller.dart';
import '../rules/rule_models.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/poster_card.dart';
import 'maccms_catalog_service.dart';

class MacCmsBrowsePage extends ConsumerStatefulWidget {
  const MacCmsBrowsePage({
    super.key,
    this.initialAdultTab = false,
    this.initialRuleId,
  });

  final bool initialAdultTab;
  final String? initialRuleId;

  @override
  ConsumerState<MacCmsBrowsePage> createState() => _MacCmsBrowsePageState();
}

class _MacCmsBrowsePageState extends ConsumerState<MacCmsBrowsePage> {
  final _searchController = TextEditingController();
  bool _adultTab = false;
  String? _selectedRuleId;
  String? _selectedTypeId;
  bool _autoSelectHentaiCategory = false;
  String _activeKeyword = '';
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  int _requestSerial = 0;
  int _page = 1;
  int _pageCount = 1;
  int _total = 0;
  List<MacCmsCategory> _categories = const [];
  List<MacCmsVodItem> _items = const [];
  bool? _lastSafeMode;

  @override
  void initState() {
    super.initState();
    _adultTab = widget.initialAdultTab;
    _selectedRuleId = widget.initialRuleId;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _syncForSafeMode(bool safeMode, List<RulePlugin> availableRules) {
    if (_lastSafeMode == safeMode && _selectedRuleId != null) {
      final stillPresent = availableRules.any((r) => r.id == _selectedRuleId);
      if (stillPresent) return;
    }
    _lastSafeMode = safeMode;
    if (safeMode && _adultTab) {
      _adultTab = false;
      _autoSelectHentaiCategory = false;
    }
    final filtered = _rulesForTab(availableRules, safeMode: safeMode);
    final nextRule =
        filtered.where((r) => r.id == _selectedRuleId).firstOrNull ??
        filtered.firstOrNull;
    if (nextRule == null) {
      _selectedRuleId = null;
      _items = const [];
      _categories = const [];
      _error = null;
      _loading = false;
      return;
    }
    final changedRule = _selectedRuleId != nextRule.id;
    _selectedRuleId = nextRule.id;
    if (changedRule || _items.isEmpty) {
      _selectedTypeId = null;
      _activeKeyword = '';
      _searchController.clear();
      unawaited(Future<void>.microtask(() => _loadPage(nextRule, page: 1)));
    }
  }

  List<RulePlugin> _rulesForTab(
    List<RulePlugin> allEnabled, {
    required bool safeMode,
  }) {
    if (safeMode || !_adultTab) {
      return allEnabled
          .where((rule) => !ContentSafety.isAdultRule(rule))
          .toList(growable: false);
    }
    // Adult / Hentai tab: include dedicated adult sources + regular anime
    // sources that carry a 里番动漫 category.
    return allEnabled
        .where(
          (rule) =>
              ContentSafety.isAdultRule(rule) ||
              rule.rawConfig['hasHentaiCategory'] == true,
        )
        .toList(growable: false);
  }

  Future<void> _loadPage(
    RulePlugin rule, {
    required int page,
    bool append = false,
  }) async {
    final serial = ++_requestSerial;
    if (mounted) {
      setState(() {
        if (append) {
          _loadingMore = true;
        } else {
          _loading = true;
          _error = null;
        }
      });
    }
    try {
      final controller = ref.read(animeControllerProvider.notifier);
      var targetTypeId = _selectedTypeId;
      var result = await controller.browseMacCmsSource(
        rule: rule,
        typeId: targetTypeId,
        page: page,
        keyword: _activeKeyword,
      );
      if (!mounted || serial != _requestSerial) return;

      // When opening a regular anime source from the 成人与里番 tab, auto-jump
      // directly into its 里番动漫 category if present.
      if (!append &&
          page == 1 &&
          _activeKeyword.isEmpty &&
          _autoSelectHentaiCategory &&
          targetTypeId == null &&
          !ContentSafety.isAdultRule(rule)) {
        final hentaiCat = result.categories
            .where((cat) => cat.name.contains('里番') || cat.name.contains('裡番'))
            .firstOrNull;
        if (hentaiCat != null) {
          targetTypeId = hentaiCat.id;
          result = await controller.browseMacCmsSource(
            rule: rule,
            typeId: targetTypeId,
            page: 1,
          );
          if (!mounted || serial != _requestSerial) return;
        }
      }

      setState(() {
        _selectedTypeId = targetTypeId;
        _categories = result.categories;
        _page = result.page;
        _pageCount = result.pageCount;
        _total = result.total;
        _items = append ? [..._items, ...result.items] : result.items;
        _loading = false;
        _loadingMore = false;
        _error = null;
      });
    } catch (_) {
      if (!mounted || serial != _requestSerial) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        _error = '当前采集源暂时无法响应，请切换其他源或稍后重试。';
      });
    }
  }

  void _selectRule(RulePlugin rule) {
    if (_selectedRuleId == rule.id) return;
    setState(() {
      _selectedRuleId = rule.id;
      _selectedTypeId = null;
      _activeKeyword = '';
      _searchController.clear();
      _categories = const [];
      _items = const [];
      _autoSelectHentaiCategory = _adultTab && !ContentSafety.isAdultRule(rule);
    });
    unawaited(_loadPage(rule, page: 1));
  }

  void _selectCategory(RulePlugin rule, String? typeId) {
    setState(() {
      _selectedTypeId = typeId;
      _activeKeyword = '';
      _searchController.clear();
      _autoSelectHentaiCategory = false;
    });
    unawaited(_loadPage(rule, page: 1));
  }

  void _submitSearch(RulePlugin rule) {
    final keyword = _searchController.text.trim();
    setState(() {
      _activeKeyword = keyword;
      _autoSelectHentaiCategory = false;
    });
    unawaited(_loadPage(rule, page: 1));
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      builder: (context, state) {
        final safeMode = state.misc.safeMode;
        final controller = ref.read(animeControllerProvider.notifier);
        final allEnabled = controller.enabledMacCmsRules();
        _syncForSafeMode(safeMode, allEnabled);

        final tabRules = _rulesForTab(allEnabled, safeMode: safeMode);
        final activeRule =
            tabRules.where((r) => r.id == _selectedRuleId).firstOrNull ??
            tabRules.firstOrNull;
        final compact = MediaQuery.sizeOf(context).width < 760;
        final scheme = Theme.of(context).colorScheme;

        return AppChrome(
          active: ChromeDestination.settings,
          showSearch: false,
          title: '采集片库',
          onBack: () => safeNavigateBack(context, fallbackRoute: '/settings'),
          trailing: TextButton.icon(
            onPressed: () => context.push('/profile/rules'),
            icon: const Icon(Icons.tune_rounded, size: 18),
            label: const Text('管理来源'),
          ),
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  compact ? 14 : 24,
                  8,
                  compact ? 14 : 20,
                  12,
                ),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (!safeMode) ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            ChoiceChip(
                              key: const ValueKey('maccmsTabRegular'),
                              label: const Text('常规影视'),
                              selected: !_adultTab,
                              onSelected: (selected) {
                                if (!selected || !_adultTab) return;
                                final nextList = allEnabled
                                    .where((r) => !ContentSafety.isAdultRule(r))
                                    .toList(growable: false);
                                setState(() {
                                  _adultTab = false;
                                  _autoSelectHentaiCategory = false;
                                  _selectedRuleId = nextList.firstOrNull?.id;
                                  _selectedTypeId = null;
                                  _activeKeyword = '';
                                  _searchController.clear();
                                  _categories = const [];
                                  _items = const [];
                                });
                                if (nextList.isNotEmpty) {
                                  unawaited(_loadPage(nextList.first, page: 1));
                                }
                              },
                            ),
                            ChoiceChip(
                              key: const ValueKey('maccmsTabAdult'),
                              label: const Text('成人与里番'),
                              selected: _adultTab,
                              onSelected: (selected) {
                                if (!selected || _adultTab) return;
                                final nextList = allEnabled
                                    .where(
                                      (r) =>
                                          ContentSafety.isAdultRule(r) ||
                                          r.rawConfig['hasHentaiCategory'] ==
                                              true,
                                    )
                                    .toList(growable: false);
                                setState(() {
                                  _adultTab = true;
                                  _selectedRuleId = nextList.firstOrNull?.id;
                                  _selectedTypeId = null;
                                  _activeKeyword = '';
                                  _searchController.clear();
                                  _categories = const [];
                                  _items = const [];
                                  _autoSelectHentaiCategory =
                                      nextList.isNotEmpty &&
                                      !ContentSafety.isAdultRule(
                                        nextList.first,
                                      );
                                });
                                if (nextList.isNotEmpty) {
                                  unawaited(_loadPage(nextList.first, page: 1));
                                }
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (tabRules.isNotEmpty) ...[
                        SizedBox(
                          height: 38,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: tabRules.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 8),
                            itemBuilder: (context, index) {
                              final rule = tabRules[index];
                              final selected = activeRule?.id == rule.id;
                              final isHentaiHost =
                                  _adultTab && !ContentSafety.isAdultRule(rule);
                              final label = isHentaiHost
                                  ? '${rule.name}（里番）'
                                  : rule.name;
                              return FilterChip(
                                key: ValueKey('maccmsSource:${rule.id}'),
                                label: Text(label),
                                selected: selected,
                                onSelected: (_) => _selectRule(rule),
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (activeRule != null) ...[
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const ValueKey('maccmsSearchInput'),
                                controller: _searchController,
                                textInputAction: TextInputAction.search,
                                onSubmitted: (_) => _submitSearch(activeRule),
                                decoration: InputDecoration(
                                  hintText: '在「${activeRule.name}」中搜索片名…',
                                  isDense: true,
                                  prefixIcon: const Icon(
                                    Icons.search_rounded,
                                    size: 20,
                                  ),
                                  suffixIcon:
                                      _searchController.text.isNotEmpty ||
                                          _activeKeyword.isNotEmpty
                                      ? IconButton(
                                          tooltip: '清空',
                                          icon: const Icon(
                                            Icons.close_rounded,
                                            size: 18,
                                          ),
                                          onPressed: () {
                                            _searchController.clear();
                                            _selectCategory(
                                              activeRule,
                                              _selectedTypeId,
                                            );
                                          },
                                        )
                                      : null,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              onPressed: _loading
                                  ? null
                                  : () => _submitSearch(activeRule),
                              child: const Text('搜索'),
                            ),
                          ],
                        ),
                        if (_categories.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 34,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: _categories.length + 1,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(width: 6),
                              itemBuilder: (context, index) {
                                if (index == 0) {
                                  return ChoiceChip(
                                    visualDensity: VisualDensity.compact,
                                    label: const Text('全部'),
                                    selected:
                                        _selectedTypeId == null &&
                                        _activeKeyword.isEmpty,
                                    onSelected: (_) =>
                                        _selectCategory(activeRule, null),
                                  );
                                }
                                final cat = _categories[index - 1];
                                return ChoiceChip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(cat.name),
                                  selected:
                                      _selectedTypeId == cat.id &&
                                      _activeKeyword.isEmpty,
                                  onSelected: (_) =>
                                      _selectCategory(activeRule, cat.id),
                                );
                              },
                            ),
                          ),
                        ],
                        if (!_loading && _total > 0) ...[
                          const SizedBox(height: 8),
                          Text(
                            '${activeRule.name} · 共 $_total 条（第 $_page / $_pageCount 页）',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              if (tabRules.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: Icons.rss_feed_rounded,
                    title: '没有已启用的采集源',
                    message: '请先在「扩展来源」里启用至少一个采集源。',
                    action: FilledButton.icon(
                      onPressed: () => context.push('/profile/rules'),
                      icon: const Icon(Icons.extension_outlined, size: 18),
                      label: const Text('打开扩展来源'),
                    ),
                  ),
                )
              else if (_loading)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_error != null)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: Icons.cloud_off_rounded,
                    title: '加载失败',
                    message: _error!,
                    action: activeRule == null
                        ? null
                        : FilledButton.icon(
                            onPressed: () => _loadPage(activeRule, page: 1),
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: const Text('重试'),
                          ),
                  ),
                )
              else if (_items.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: Icons.movie_filter_outlined,
                    title: '暂无结果',
                    message: '换一个分类、关键词或其他采集源试试。',
                  ),
                )
              else ...[
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 14 : 24,
                    4,
                    compact ? 14 : 20,
                    16,
                  ),
                  sliver: SliverGrid(
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: compact ? 156 : 196,
                      mainAxisSpacing: compact ? 12 : 16,
                      crossAxisSpacing: compact ? 10 : 14,
                      childAspectRatio: 0.62,
                    ),
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final item = _items[index];
                      final subject = item.toSubject();
                      return PosterCard(
                        subject: subject,
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (context) => DetailPage(subject: subject),
                          ),
                        ),
                      );
                    }, childCount: _items.length),
                  ),
                ),
                if (activeRule != null && _page < _pageCount)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 4, 24, 120),
                      child: Center(
                        child: OutlinedButton.icon(
                          onPressed: _loadingMore
                              ? null
                              : () => _loadPage(
                                  activeRule,
                                  page: _page + 1,
                                  append: true,
                                ),
                          icon: _loadingMore
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.expand_more_rounded),
                          label: Text(_loadingMore ? '加载中…' : '加载下一页'),
                        ),
                      ),
                    ),
                  )
                else
                  const SliverToBoxAdapter(child: SizedBox(height: 120)),
              ],
            ],
          ),
        );
      },
    );
  }
}
