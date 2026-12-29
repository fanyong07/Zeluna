import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/anime_models.dart';
import '../../playback/playback_request_identity.dart'
    show PlaybackRouteFacts, samePlaybackRoute;
import '../../shared_ui/app_design.dart';
import '../playback_line_display.dart';

/// Semantic metric colors deliberately stay independent of the selected route.
/// The darker light-theme shades also remain readable on a white surface.
abstract final class PlaybackLineTileColors {
  static Color latency(PlaybackLineLatencyBand band, Brightness brightness) {
    final dark = brightness == Brightness.dark;
    return switch (band) {
      PlaybackLineLatencyBand.fast =>
        dark ? AppColors.success : const Color(0xFF0B7148),
      PlaybackLineLatencyBand.moderate =>
        dark ? AppColors.warning : const Color(0xFF905607),
      PlaybackLineLatencyBand.slow => danger(brightness),
      PlaybackLineLatencyBand.unknown => unknown(brightness),
    };
  }

  static Color danger(Brightness brightness) => brightness == Brightness.dark
      ? const Color(0xFFFF8D97)
      : const Color(0xFFC81E42);

  static Color size(Brightness brightness) => brightness == Brightness.dark
      ? AppColors.primary2
      : AppColors.lightPrimary;

  static Color resolution(Brightness brightness) =>
      brightness == Brightness.dark
      ? const Color(0xFFB69BFF)
      : const Color(0xFF6D28D9);

  static Color unknown(Brightness brightness) => brightness == Brightness.dark
      ? const Color(0xFFAAAAB6)
      : AppColors.lightMuted;
}

/// A later probe may select another HLS child. Use the decoded rendition
/// only for the visible size and quality. Keep every action on the real row.
class PlaybackMetricScope extends InheritedWidget {
  const PlaybackMetricScope({
    super.key,
    required PlaybackLine? decoded,
    required super.child,
  }) : _decoded = decoded;

  final PlaybackLine? _decoded;

  @override
  bool updateShouldNotify(PlaybackMetricScope oldWidget) =>
      !identical(oldWidget._decoded, _decoded);

  static String? quality(BuildContext context, PlaybackLine? line) =>
      _metricsFor(context, line)?.quality;

  static String? qualityChip(BuildContext context, PlaybackLine? line) =>
      playbackQualityChipLabel(_metricsFor(context, line));

  static bool _measured(PlaybackLine item) =>
      item.available &&
      item.clientVerified &&
      item.adaptive &&
      !item.isLive &&
      item.format == 'HLS' &&
      item.acceptsPublicProbe &&
      playbackLineHasKnownResolution(item);

  static PlaybackLine? _metricsFor(BuildContext context, PlaybackLine? line) {
    final opened = context
        .dependOnInheritedWidgetOfExactType<PlaybackMetricScope>()
        ?._decoded;
    if (opened == null ||
        line == null ||
        (opened.videoWidth == line.videoWidth &&
            opened.videoHeight == line.videoHeight) ||
        !_measured(opened) ||
        !_measured(line) ||
        !samePlaybackRoute(line, opened)) {
      return line;
    }
    return opened;
  }
}

/// Use the same readiness check as the player. A diagnostic label alone
/// does not make a stale or unverified candidate ready to play.
bool playbackRowNeedsCheck(PlaybackLine line) =>
    line.hasRouteUrl &&
    !line.isChapterResolution &&
    (line.available
        ? playbackLineNeedsPreDisplayVerification(line)
        : line.requiresClientProbe ||
              line.diagnosticStatus ==
                  PlaybackDiscoveryStatus.clientProbeRequired);

// IPTV paths can contain account details even without a query string.
final _publicFilename = RegExp(
  r'^(?:index|master|video|playlist|stream|main|[0-9]{1,6})\.(?:m3u8|mpd|mp4|mkv|webm|mov|flv|ts)$',
  caseSensitive: false,
);

String _urlPreview(String value) {
  final uri = Uri.parse(value);
  if (uri.scheme == 'file' || uri.scheme == 'content') return '本地媒体';
  final slash = uri.path.lastIndexOf('/');
  final filename = uri.path.substring(slash + 1);
  if (!_publicFilename.hasMatch(filename)) return '${uri.origin}/…';
  return '${uri.origin}${slash > 0 ? '/…' : ''}/$filename';
}

/// Shared flat route row for detail pages and both player layouts.
///
/// [onTap] is the route-selection action. URL inspection/copy have their own
/// gesture targets and never invoke it. [index] is zero-based.
class PlaybackLineTile extends StatelessWidget {
  const PlaybackLineTile({
    super.key,
    required this.line,
    this.selected = false,
    this.runtimeFailed = false,
    this.onTap,
    this.onReportAd,
    this.index,
    this.compact = false,
    this.summaryOnly = false,
  });

  final PlaybackLine line;
  final bool selected;
  final bool runtimeFailed;
  final VoidCallback? onTap;
  final VoidCallback? onReportAd;
  final int? index;
  final bool compact;
  final bool summaryOnly;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final brightness = theme.brightness;
    final muted = PlaybackLineTileColors.unknown(brightness);
    final accent = theme.colorScheme.primary;
    final metrics = selected
        ? PlaybackMetricScope._metricsFor(context, line)!
        : line;
    final source = summaryOnly
        ? playbackLineShortLabel(line)
        : playbackLineProviderLabel(line);
    final provider = source.contains('://') ? '线路' : source;
    final title = playbackLineTitleLabel(line);
    final url = playbackLineMediaUrl(line);
    final preview = url == null ? null : _urlPreview(url);
    final pendingResolver = line.isChapterResolution;
    // Do not let a pending chapter task masquerade as a playable media route.
    final routeTap = pendingResolver ? null : onTap;
    final pending = playbackRowNeedsCheck(line);
    final failed =
        runtimeFailed ||
        (!line.available &&
            !pending &&
            !pendingResolver &&
            !inactivePlaybackSources.contains(line.diagnosticStatus) &&
            line.diagnosticStatus != PlaybackDiscoveryStatus.searching &&
            line.diagnosticStatus != PlaybackDiscoveryStatus.matched);
    final status = runtimeFailed
        ? (routeTap == null ? '播放失败' : '播放失败 · 可重试')
        : pendingResolver
        ? '本机解析中'
        : pending
        ? (routeTap == null ? '待验证' : '待验证 · 点按尝试')
        : !line.available
        ? playbackLineFailureLabel(line)
        : null;
    final latency =
        status != null &&
            !pendingResolver &&
            playbackLineLatencyBand(line) == PlaybackLineLatencyBand.unknown
        ? '速度未知'
        : playbackLineLatencyLabel(line);
    final textStyle =
        theme.textTheme.bodySmall ?? const TextStyle(fontSize: 12);
    final metricStyle = textStyle.copyWith(fontWeight: FontWeight.w700);
    final largeLabels = MediaQuery.textScalerOf(context).scale(12) > 16;
    final showTitle =
        title.isNotEmpty &&
        title != provider &&
        !title.contains('://') &&
        title != line.url?.trim() &&
        !RegExp(r'^(?:聚合)?线路\s*\d*$').hasMatch(title);

    return Material(
      key: ValueKey('line-surface-${line.id}'),
      color: selected
          ? accent.withValues(
              alpha: brightness == Brightness.dark ? 0.13 : 0.08,
            )
          : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: selected
            ? BorderSide(color: accent.withValues(alpha: 0.58), width: 1.2)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('route-tap-${line.id}'),
        onTap: routeTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 12,
            vertical: compact ? 8 : 11,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (index != null) ...[
                SizedBox(
                  key: ValueKey('line-gutter-${line.id}'),
                  // A shared four-digit gutter, not the width of this number.
                  // It grows with text scaling but stays identical across rows.
                  width: MediaQuery.textScalerOf(context).scale(28),
                  child: Text(
                    '${index! + 1}',
                    key: ValueKey('line-index-${line.id}'),
                    style: textStyle.copyWith(color: muted),
                    semanticsLabel: '第 ${index! + 1} 条线路',
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Column(
                  key: ValueKey('line-content-${line.id}'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          provider,
                          key: ValueKey('line-name-${line.id}'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: theme.colorScheme.onSurface,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        if (selected)
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(
                                AppRadius.pill,
                              ),
                              border: Border.all(
                                color: accent.withValues(alpha: 0.45),
                              ),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 1.5,
                              ),
                              child: Text(
                                '当前',
                                key: ValueKey('line-selected-${line.id}'),
                                style: textStyle.copyWith(
                                  color: accent,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 10.5,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (showTitle && !summaryOnly)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          title,
                          key: ValueKey('line-title-${line.id}'),
                          maxLines: compact ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: textStyle.copyWith(color: muted),
                        ),
                      ),
                    const SizedBox(height: 5),
                    if (summaryOnly)
                      Text(
                        [
                          if (status == null || status == latency) latency,
                          if (playbackLineHasKnownResolution(metrics))
                            playbackLineResolutionLabel(metrics),
                          if (line.format.trim().isNotEmpty)
                            playbackLineFormatLabel(line),
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textStyle.copyWith(color: muted),
                      )
                    else
                      _PlaybackLineMetrics(
                        children: [
                          Text(
                            latency,
                            key: ValueKey('line-latency-${line.id}'),
                            semanticsLabel: '延迟：$latency',
                            style: metricStyle.copyWith(
                              color: PlaybackLineTileColors.latency(
                                playbackLineLatencyBand(line),
                                brightness,
                              ),
                            ),
                          ),
                          Text(
                            playbackLineSizeLabel(metrics),
                            key: ValueKey('line-size-${line.id}'),
                            semanticsLabel:
                                '视频大小：${playbackLineSizeLabel(metrics)}',
                            style: metricStyle.copyWith(
                              color: playbackLineHasKnownSize(metrics)
                                  ? PlaybackLineTileColors.size(brightness)
                                  : muted,
                            ),
                          ),
                          Text(
                            playbackLineResolutionLabel(metrics),
                            key: ValueKey('line-resolution-${line.id}'),
                            semanticsLabel:
                                '分辨率：${playbackLineResolutionLabel(metrics)}',
                            style: metricStyle.copyWith(
                              // Keep four-digit dimensions together at larger text sizes.
                              letterSpacing: largeLabels ? -0.5 : null,
                              color: playbackLineHasKnownResolution(metrics)
                                  ? PlaybackLineTileColors.resolution(
                                      brightness,
                                    )
                                  : muted,
                            ),
                          ),
                          Text(
                            playbackLineFormatLabel(line),
                            key: ValueKey('line-format-${line.id}'),
                            style: textStyle.copyWith(color: muted),
                          ),
                        ],
                      ),
                    if (status != null && status != latency)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          status,
                          key: ValueKey('line-status-${line.id}'),
                          style: textStyle.copyWith(
                            color: failed
                                ? PlaybackLineTileColors.latency(
                                    PlaybackLineLatencyBand.slow,
                                    brightness,
                                  )
                                : muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    if (url == null || preview == null) ...[
                      if (!summaryOnly)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            playbackSourceStateExplanation(line),
                            key: ValueKey('line-explanation-${line.id}'),
                            style: textStyle.copyWith(color: muted),
                          ),
                        ),
                    ] else if (!summaryOnly) ...[
                      const SizedBox(height: 4),
                      Text(
                        preview,
                        key: ValueKey('line-url-${line.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textStyle.copyWith(color: muted),
                        semanticsLabel: '视频 URL：$preview',
                      ),
                      if (preview != url)
                        Text(
                          '完整地址可能含私密信息',
                          style: textStyle.copyWith(color: muted),
                        ),
                      Wrap(
                        spacing: largeLabels ? 2 : 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          TextButton.icon(
                            key: ValueKey('view-line-url-${line.id}'),
                            onPressed: () => _showUrl(context, url),
                            style: _urlButtonStyle(theme, muted),
                            icon: largeLabels
                                ? null
                                : const Icon(Icons.link_rounded, size: 16),
                            label: const Text('查看', semanticsLabel: '查看完整 URL'),
                          ),
                          TextButton.icon(
                            key: ValueKey('copy-line-url-${line.id}'),
                            onPressed: () => _copyUrl(context, url),
                            style: _urlButtonStyle(theme, muted),
                            icon: largeLabels
                                ? null
                                : const Icon(Icons.copy_rounded, size: 15),
                            label: const Text('复制', semanticsLabel: '复制完整 URL'),
                          ),
                          if (onReportAd != null)
                            TextButton.icon(
                              key: ValueKey('report-ad-${line.id}'),
                              onPressed: onReportAd,
                              style: _urlButtonStyle(
                                theme,
                                PlaybackLineTileColors.danger(brightness),
                              ),
                              icon: const Icon(Icons.block_outlined, size: 15),
                              label: Text(selected ? '有广告换线' : '标记有广告'),
                            ),
                        ],
                      ),
                    ],
                    if (!summaryOnly &&
                        line.queryLocation.isNotEmpty &&
                        line.queried == true)
                      Text(
                        line.queryLocation == 'local'
                            ? '搜索与解析：本机网络'
                            : line.queryLocation == 'hybrid'
                            ? '搜索：VPS · 媒体解析：本机网络'
                            : '搜索与解析：VPS',
                        key: ValueKey('line-query-location-${line.id}'),
                        style: textStyle.copyWith(color: muted),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  ButtonStyle _urlButtonStyle(ThemeData theme, Color color) =>
      TextButton.styleFrom(
        foregroundColor: color,
        padding: const EdgeInsets.symmetric(vertical: 4),
        minimumSize: const Size(48, 40),
        tapTargetSize: MaterialTapTargetSize.padded,
        textStyle: theme.textTheme.labelMedium?.copyWith(fontSize: 12),
      );

  Future<void> _copyUrl(BuildContext context, String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('已复制完整 URL')));
  }

  void _showUrl(BuildContext context, String url) {
    final muted = PlaybackLineTileColors.unknown(Theme.of(context).brightness);
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: ValueKey('line-url-dialog-${line.id}'),
        title: const Text('完整视频 URL'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: SelectableText(
              url,
              key: ValueKey('line-full-url-${line.id}'),
              style: TextStyle(color: muted, fontSize: 13),
            ),
          ),
        ),
        actions: [
          TextButton.icon(
            key: ValueKey('copy-full-line-url-${line.id}'),
            onPressed: () => _copyUrl(context, url),
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: const Text('复制 URL'),
          ),
          TextButton(
            key: ValueKey('close-line-url-${line.id}'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

/// Equal tracks keep the second metric independent of the first one's text.
/// Each pair keeps its natural height; larger text wraps instead of clipping.
class _PlaybackLineMetrics extends StatelessWidget {
  const _PlaybackLineMetrics({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= scaler.scale(4 * 112) + 3 * 12
            ? 4
            : 2;
        final gap = constraints.maxWidth < scaler.scale(2 * 100) ? 8.0 : 12.0;
        final width = (constraints.maxWidth - (columns - 1) * gap) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: 5,
          children: [
            for (final child in children) SizedBox(width: width, child: child),
          ],
        );
      },
    );
  }
}
