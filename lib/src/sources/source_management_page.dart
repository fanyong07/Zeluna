import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/anime_app.dart';
import '../data/anime_controller.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/settings_navigation.dart';
import 'source_catalog_models.dart';

class SourceManagementPage extends ConsumerWidget {
  const SourceManagementPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.sourceCatalog),
      builder: (context, state) {
        final catalog = state.sourceCatalog;
        final showSources = !catalog.hasError && catalog.sources.isNotEmpty;
        return AppChrome(
          active: ChromeDestination.favorite,
          showSearch: false,
          title: '外部来源',
          onBack: () => safeNavigateBack(context, fallbackRoute: '/profile'),
          rightRail: _SourceStatsRail(catalog: catalog),
          child: ListView.separated(
            padding: EdgeInsets.fromLTRB(24, 6, 0, showSources ? 132 : 120),
            itemCount: showSources ? 1 + catalog.sources.length : 2,
            separatorBuilder: (_, index) =>
                SizedBox(height: index == 0 ? 16 : 12),
            itemBuilder: (context, index) {
              if (index == 0) return _SourceHeader(catalog: catalog);
              if (!showSources) {
                return _SourceNotice(
                  error: catalog.hasError ? catalog.loadError ?? '读取失败' : null,
                );
              }
              final source = catalog.sources[index - 1];
              return _SourceCard(
                source: source,
                playbackRuleCount: catalog.playbackRuleCountFor(source.id),
                onChanged: (enabled) => ref
                    .read(animeControllerProvider.notifier)
                    .toggleVideoSource(source.id, enabled),
              );
            },
          ),
        );
      },
    );
  }
}

class _SourceHeader extends StatelessWidget {
  const _SourceHeader({required this.catalog});

  final SourceCatalogState catalog;

  @override
  Widget build(BuildContext context) {
    return AppPanel(
      borderColor: AppColors.borderBright,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.hub_outlined, color: AppColors.primary),
              SizedBox(width: 10),
              Expanded(
                child: SectionTitle(
                  title: '已登记外部资源',
                  subtitle: 'TVBox 用于查找影视播放地址，M3U 提供直播，BT 资源交给外部客户端',
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          SettingsMetricRow(
            borderColor: AppColors.border,
            items: [
              ('来源', catalog.importedCount),
              ('启用', catalog.enabledCount),
              ('可搜索', catalog.searchableCount),
            ],
          ),
          if (catalog.generatedAt != null) ...[
            const SizedBox(height: 12),
            Text(
              '来源更新于 ${_formatDate(catalog.generatedAt!)}，版本 ${catalog.version}',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: context.inkMuted),
            ),
          ],
        ],
      ),
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    required this.source,
    required this.playbackRuleCount,
    required this.onChanged,
  });

  final VideoSource source;
  final int playbackRuleCount;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 720;
    return AppPanel(
      color: source.enabled
          ? Theme.of(context).colorScheme.surfaceContainerHigh
          : Theme.of(context).colorScheme.surfaceContainer,
      borderColor: source.enabled
          ? Theme.of(context).colorScheme.outline
          : Theme.of(context).colorScheme.outlineVariant,
      child: compact ? _compactLayout(context) : _wideLayout(context),
    );
  }

  Widget get _toggle => Switch(
    key: ValueKey('sourceToggle:${source.id}'),
    value: source.enabled,
    onChanged: onChanged,
  );

  Widget _wideLayout(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SourceIcon(source: source),
        const SizedBox(width: 14),
        Expanded(
          child: _SourceText(
            source: source,
            playbackRuleCount: playbackRuleCount,
          ),
        ),
        const SizedBox(width: 14),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _HealthBadge(source: source),
            const SizedBox(height: 12),
            _toggle,
          ],
        ),
      ],
    );
  }

  Widget _compactLayout(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _SourceIcon(source: source),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                source.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  color: context.ink,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            _toggle,
          ],
        ),
        const SizedBox(height: 10),
        _SourceText(
          source: source,
          playbackRuleCount: playbackRuleCount,
          showTitle: false,
        ),
        const SizedBox(height: 10),
        _HealthBadge(source: source),
      ],
    );
  }
}

class _SourceIcon extends StatelessWidget {
  const _SourceIcon({required this.source});

  final VideoSource source;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: source.enabled
            ? AppColors.primary.withValues(alpha: 0.18)
            : Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: source.enabled ? AppColors.primary : AppColors.border,
        ),
      ),
      child: SizedBox(
        width: 48,
        height: 48,
        child: Icon(
          source.kind == VideoSourceKind.liveM3u
              ? Icons.live_tv_outlined
              : source.kind == VideoSourceKind.torrent
              ? Icons.cloud_download_outlined
              : Icons.account_tree_outlined,
          color: source.enabled ? AppColors.primary : context.inkMuted,
        ),
      ),
    );
  }
}

class _SourceText extends StatelessWidget {
  const _SourceText({
    required this.source,
    required this.playbackRuleCount,
    this.showTitle = true,
  });

  final VideoSource source;
  final int playbackRuleCount;
  final bool showTitle;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showTitle) ...[
          Row(
            children: [
              Flexible(
                child: Text(
                  source.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: context.ink,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SmallBadge(
                label: source.enabled ? '启用' : '禁用',
                active: source.enabled,
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            SmallBadge(label: source.kind.label, active: source.enabled),
            if (source.canSearchAtRuntime) const SmallBadge(label: '可搜索'),
            if (source.supportsCategories) const SmallBadge(label: '分类'),
            if (source.supportsDanmaku) const SmallBadge(label: '弹幕'),
            if (source.usesNativePlayer) const SmallBadge(label: '原生播放'),
            if (source.kind == VideoSourceKind.tvBox)
              SmallBadge(
                label: '已启用 $playbackRuleCount 条规则',
                active: source.enabled && playbackRuleCount > 0,
              ),
            if (source.antiCrawlerEnabled) const SmallBadge(label: '需验证'),
            ...source.tags.take(3).map((tag) => SmallBadge(label: tag)),
          ],
        ),
        const SizedBox(height: 9),
        Text(
          source.message.trim().isEmpty ? '暂无说明' : source.message,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
        ),
        const SizedBox(height: 5),
        Text(
          source.endpointText,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: context.inkFaint),
        ),
      ],
    );
  }
}

class _HealthBadge extends StatelessWidget {
  const _HealthBadge({required this.source});

  final VideoSource source;

  @override
  Widget build(BuildContext context) {
    final color = context.inkMuted;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.62)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_healthIcon(source), size: 17, color: color),
            const SizedBox(width: 6),
            Text(
              source.healthLabel,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: context.ink,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceStatsRail extends StatelessWidget {
  const _SourceStatsRail({required this.catalog});

  final SourceCatalogState catalog;

  @override
  Widget build(BuildContext context) {
    final tvBoxCount = catalog.sources
        .where((source) => source.kind == VideoSourceKind.tvBox)
        .length;
    return SettingsStatusRail(
      title: '源状态',
      subtitle: '按已导入的源统计',
      accent: AppColors.primary,
      values: [
        (Icons.account_tree_outlined, 'TVBox 配置', '$tvBoxCount'),
        (Icons.live_tv_outlined, 'M3U 直播', '${catalog.liveCount}'),
        (Icons.cloud_download_outlined, 'BT/磁力', '${catalog.torrentCount}'),
        (Icons.search_rounded, '支持搜索', '${catalog.searchableCount}'),
        (
          Icons.rule_folder_outlined,
          '可查找播放地址',
          '${catalog.activePlaybackRuleCount}',
        ),
      ],
      noteTitle: '来源与规则',
      notes: const [
        '启用/禁用会保存到本地设置',
        '能识别的 TVBox 站点会自动用于查找播放地址',
        'M3U、BT 和公开媒体仍按各自功能使用',
      ],
    );
  }
}

class _SourceNotice extends StatelessWidget {
  const _SourceNotice({this.error});

  final String? error;

  @override
  Widget build(BuildContext context) {
    final failed = error != null;
    return AppPanel(
      child: Column(
        children: [
          Icon(
            failed ? Icons.error_outline : Icons.hub_outlined,
            color: AppColors.primary,
            size: 34,
          ),
          const SizedBox(height: 12),
          Text(
            failed ? '来源读取失败' : '还没有导入源',
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: context.ink,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            error ?? '导入外部源之后，这里会列出可管理的资源。',
            textAlign: TextAlign.center,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
          ),
        ],
      ),
    );
  }
}

IconData _healthIcon(VideoSource source) {
  if (source.executableUnsupported) return Icons.block_outlined;
  if (source.antiCrawlerEnabled) return Icons.verified_user_outlined;
  return switch (source.health.trim().toLowerCase()) {
    'ok' || 'healthy' || 'pass' || 'available' => Icons.check_circle_outline,
    'warning' || 'degraded' || 'limited' => Icons.info_outline,
    'error' || 'failed' || 'unhealthy' || 'offline' => Icons.error_outline,
    _ => Icons.help_outline,
  };
}

String _formatDate(DateTime date) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${date.year}-${two(date.month)}-${two(date.day)} ${two(date.hour)}:${two(date.minute)}';
}
