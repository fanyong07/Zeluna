import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import '../playback/anime_playback_history.dart';
import '../playback/anime_route_preferences.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/page_account.dart';
import '../shared_ui/settings_ui.dart';

/// Keep the account which opened the page even when a picker or confirmation
/// is still covering it. The next account must never inherit a pending edit.
class AnimePlaybackSettingsPage extends ConsumerStatefulWidget {
  const AnimePlaybackSettingsPage({super.key, required this.account});

  final PageAccount account;

  @override
  ConsumerState<AnimePlaybackSettingsPage> createState() =>
      _AnimePlaybackSettingsState();
}

class _AnimePlaybackSettingsState
    extends ConsumerState<AnimePlaybackSettingsPage> {
  late final _owner = widget.account.controller;
  late final _version = _owner.accountContextVersion;
  late final _preferences = _owner.animeRoutePreferences;
  late final _history = _owner.animePlaybackHistory;
  late final _changes = Listenable.merge([_preferences, _history]);

  bool _confirming = false;
  bool _savingHistory = false;
  List<String> _lastOrder = animeRouteSources;

  bool get _current =>
      mounted &&
      widget.account.current != null &&
      _preferences.contextVersion == _version &&
      _history.contextVersion == _version;

  Future<void> _save(Future<void> Function() write) async {
    if (!_current) return;
    try {
      await write();
      if (_owner.isAccountContextCurrent(_version)) {
        _owner.invalidateAnimeWarmups();
      }
    } catch (_) {
      if (!mounted || !_current) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('未能保存更改，请重试')));
    }
  }

  Future<void> _setDefaults(AnimeRouteDefaults value) => _save(
    () => _preferences.setGlobal(value, expectedContextVersion: _version),
  );

  Future<void> _editHistory(Future<void> Function() write) async {
    if (!_current || _savingHistory) return;
    setState(() => _savingHistory = true);
    try {
      await _save(write);
    } finally {
      if (mounted && _current) setState(() => _savingHistory = false);
    }
  }

  Future<void> _reset({required bool statistics}) async {
    if (!_current || _confirming) return;
    _confirming = true;
    try {
      final approved = await confirmAction(
        context,
        title: statistics ? '清除播放统计？' : '恢复番剧默认偏好？',
        message: statistics
            ? '仅清除当前账号在本机的番剧线路统计。保留播放进度、追番、下载和线路偏好。'
            : '来源和画质恢复自动，字幕不限。保留单部番剧的偏好、线路记忆和播放统计。',
        confirm: statistics ? '清除' : '恢复',
        confirmKey: ValueKey(
          statistics ? 'confirm-anime-statistics' : 'confirm-anime-defaults',
        ),
      );
      if (!approved || !_current) return;
      if (statistics) {
        await _editHistory(
          () => _history.reset(expectedContextVersion: _version),
        );
      } else {
        _lastOrder = animeRouteSources;
        await _setDefaults(const AnimeRouteDefaults());
      }
    } finally {
      _confirming = false;
    }
  }

  void _toggleCustom(bool enabled) {
    if (!_current) return;
    final value = _preferences.global;
    if (enabled == value.sourceOrder.isNotEmpty) return;
    if (!enabled) _lastOrder = value.sourceOrder;
    _setDefaults(value.copyWith(sourceOrder: enabled ? _lastOrder : const []));
  }

  // A saved order can predate new sources. Show them at the end without
  // rewriting the user's preference until they actually reorder a row.
  List<String> _visibleOrder(AnimeRouteDefaults defaults) {
    final saved = defaults.sourceOrder;
    if (saved.isEmpty || saved.length == animeRouteSources.length) return saved;
    return {...saved, ...animeRouteSources}.toList(growable: false);
  }

  void _move(String source, int offset) {
    if (!_current) return;
    final value = _preferences.global;
    final order = _visibleOrder(value).toList();
    final from = order.indexOf(source);
    final to = from + offset;
    if (from == -1 || to == from || to < 0 || to >= order.length) {
      return;
    }
    order.removeAt(from);
    order.insert(to, source);
    _setDefaults(value.copyWith(sourceOrder: order));
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(
      animeControllerProvider.select((state) => state.value?.accountSession),
    );
    return ListenableBuilder(
      listenable: _changes,
      builder: (context, _) {
        if (!_current) {
          // Never pop someone else's dialog. Wait until our own route is on top.
          if (ModalRoute.isCurrentOf(context) == true) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
                Navigator.of(context).pop(true);
              }
            });
          }
          return const SizedBox.shrink();
        }
        final defaults = _preferences.global;
        final order = _visibleOrder(defaults);
        return AppChrome(
          active: ChromeDestination.settings,
          title: '番剧播放偏好',
          showSearch: false,
          onBack: () => Navigator.of(context).pop(),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: ReorderableListView.builder(
                padding: context.pagePadding,
                header: _controls(context, defaults),
                buildDefaultDragHandles: false,
                itemCount: order.length,
                onReorder: (from, to) {
                  // Flutter reports the insertion point before the old row is removed.
                  if (from < 0 || from >= order.length) return;
                  _move(order[from], to - from - (from < to ? 1 : 0));
                },
                itemBuilder: (context, index) => _SourceRow(
                  key: ValueKey(order[index]),
                  name: order[index],
                  index: index,
                  count: order.length,
                  onMove: (offset) => _move(order[index], offset),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _controls(BuildContext context, AnimeRouteDefaults defaults) {
    final theme = Theme.of(context);
    final records = _history.entryCount;
    final modified =
        defaults.sourceOrder.isNotEmpty ||
        defaults.quality != AnimeRouteQuality.auto ||
        defaults.subtitle != AnimeRouteSubtitle.any;
    final hint = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('全局偏好', style: theme.textTheme.titleMedium),
            TextButton.icon(
              key: const ValueKey('reset-anime-defaults'),
              onPressed: modified ? () => _reset(statistics: false) : null,
              icon: const Icon(Icons.restart_alt_rounded, size: 18),
              label: const Text('恢复默认'),
            ),
          ],
        ),
        Text('仅对番剧生效。单独为某部番剧设置的偏好优先。', style: hint),
        const SizedBox(height: 10),
        SettingsCard(
          children: [
            SettingsChoiceRow<AnimeRouteQuality>(
              title: '优先画质',
              presentation: SettingsChoicePresentation.inline,
              value: defaults.quality,
              options: AnimeRouteQuality.values,
              labelOf: (value) => switch (value) {
                AnimeRouteQuality.auto => '自动',
                AnimeRouteQuality.p1080 => '1080P',
                AnimeRouteQuality.p2160 => '4K',
              },
              onChanged: (value) =>
                  _setDefaults(_preferences.global.copyWith(quality: value)),
            ),
            SettingsChoiceRow<AnimeRouteSubtitle>(
              title: '字幕偏好',
              presentation: SettingsChoicePresentation.inline,
              value: defaults.subtitle,
              options: AnimeRouteSubtitle.values,
              labelOf: (value) => switch (value) {
                AnimeRouteSubtitle.any => '不限',
                AnimeRouteSubtitle.simplified => '简中',
                AnimeRouteSubtitle.traditional => '繁中',
              },
              onChanged: (value) =>
                  _setDefaults(_preferences.global.copyWith(subtitle: value)),
            ),
          ],
        ),
        const SizedBox(height: 20),
        Text('线路表现', style: theme.textTheme.titleMedium),
        const SizedBox(height: 10),
        SettingsCard(
          children: [
            SettingsSwitchRow(
              title: '自动学习',
              subtitle: _history.enabled
                  ? '同等条件下优先选择近期播放稳定的线路'
                  : '暂停记录和使用统计，已有数据保留至到期',
              value: _history.enabled,
              onChanged: _savingHistory
                  ? null
                  : (value) => _editHistory(
                      () => _history.setEnabled(
                        value,
                        expectedContextVersion: _version,
                      ),
                    ),
            ),
            SettingsActionRow(
              key: const ValueKey('reset-anime-statistics'),
              title: '清除播放统计',
              subtitle: records == 0 ? '暂无播放统计' : '本机已记录 $records 组线路表现',
              onTap: records == 0 || _savingHistory
                  ? null
                  : () => _reset(statistics: true),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '按网络类型汇总近 ${AnimePlaybackHistory.retentionDays} 天的起播、卡顿和播放成败。数据按账号保存在本机，不上传。',
          style: hint,
        ),
        const SizedBox(height: 20),
        Text('来源排序', style: theme.textTheme.titleMedium),
        const SizedBox(height: 10),
        SettingsCard(
          children: [
            SettingsSwitchRow(
              title: '自定义来源顺序',
              subtitle: defaults.sourceOrder.isEmpty
                  ? '当前自动排序。开启后可拖动调整顺序'
                  : '越靠前越优先，跳过已关闭或不可用的来源',
              value: defaults.sourceOrder.isNotEmpty,
              onChanged: _toggleCustom,
            ),
          ],
        ),
        if (defaults.sourceOrder.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text(
              AppLayout.isWindows(context)
                  ? '拖动手柄、点击箭头或聚焦后按 Alt + ↑ / ↓ 调整。'
                  : '拖动右侧手柄或轻点箭头调整顺序。',
              style: hint,
            ),
          ),
      ],
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({
    super.key,
    required this.name,
    required this.index,
    required this.count,
    required this.onMove,
  });

  final String name;
  final int index;
  final int count;
  final ValueChanged<int> onMove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final up = index > 0 ? () => onMove(-1) : null;
    final down = index < count - 1 ? () => onMove(1) : null;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): ?up,
        const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): ?down,
      },
      child: Material(
        color: theme.colorScheme.surfaceContainerLow,
        shape: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant,
            width: 0.6,
          ),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 40,
              child: Text(
                '${index + 1}',
                textAlign: TextAlign.center,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            Expanded(child: Text(name, style: theme.textTheme.titleSmall)),
            IconButton(
              tooltip: '上移$name',
              onPressed: up,
              icon: const Icon(Icons.keyboard_arrow_up_rounded),
            ),
            IconButton(
              tooltip: '下移$name',
              onPressed: down,
              icon: const Icon(Icons.keyboard_arrow_down_rounded),
            ),
            ReorderableDragStartListener(
              key: ValueKey('drag-$name'),
              index: index,
              child: MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: SizedBox.square(
                  dimension: 48,
                  child: Icon(
                    Icons.drag_handle_rounded,
                    semanticLabel: '拖动$name',
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
