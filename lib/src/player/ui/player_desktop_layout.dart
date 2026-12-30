part of '../player_page.dart';

const _windowsSidebarHeaderHeight = 46.0;

class _ResponsivePlayerLayout extends StatelessWidget {
  const _ResponsivePlayerLayout({
    required this.portrait,
    required this.desktopSplit,
    required this.offline,
    this.windowsSidebar,
    this.onToggleTheaterMode,
    required this.player,
    required this.subject,
    required this.episodes,
    required this.schedule,
    required this.episode,
    required this.line,
    required this.lines,
    required this.failedRequests,
    required this.loadingLines,
    required this.onEpisodePanel,
    required this.onEpisodeSelected,
    required this.onLinePanel,
    required this.onLineSelected,
    required this.onReportAd,
  });

  final bool portrait;
  final bool desktopSplit;
  final bool offline;
  final _WindowsSidebarData? windowsSidebar;
  final VoidCallback? onToggleTheaterMode;
  final Widget player;
  final AnimeSubject subject;
  final List<AnimeEpisode> episodes;
  final EpisodeSchedule schedule;
  final AnimeEpisode episode;
  final PlaybackLine? line;
  final List<PlaybackLine> lines;
  final Set<PlaybackRequestKey> failedRequests;
  final bool loadingLines;
  final VoidCallback onEpisodePanel;
  final ValueChanged<AnimeEpisode> onEpisodeSelected;
  final VoidCallback onLinePanel;
  final ValueChanged<PlaybackLine> onLineSelected;
  final ValueChanged<PlaybackLine> onReportAd;

  String get episodeKey => episode.scopedKey(subjectKey: subject.identityKey);

  @override
  Widget build(BuildContext context) {
    if (portrait) {
      return ColoredBox(
        key: const ValueKey('portraitPlayerLayout'),
        color: AppColors.theaterBg,
        child: Column(
          children: [
            AspectRatio(
              key: const ValueKey('portraitPlayerVideo'),
              aspectRatio: 16 / 9,
              child: player,
            ),
            const Divider(height: 1, color: AppColors.theaterBorder),
            Expanded(child: _PortraitPlayerDetails(this)),
          ],
        ),
      );
    }

    if (!desktopSplit) return player;

    return _DesktopTheaterLayout(
      this,
      key: const ValueKey('desktopTheaterLayout'),
    );
  }
}

/// Keep the player mounted as the Windows sidebar folds. Other desktop
/// layouts retain the tabbed episode and route lists.
class _DesktopTheaterLayout extends StatefulWidget {
  const _DesktopTheaterLayout(this.layout, {super.key});

  final _ResponsivePlayerLayout layout;

  @override
  State<_DesktopTheaterLayout> createState() => _DesktopTheaterLayoutState();
}

class _DesktopTheaterLayoutState extends State<_DesktopTheaterLayout> {
  _ResponsivePlayerLayout get _layout => widget.layout;

  var _sidebarTab = 0; // 0 = 选集, 1 = 播放线路

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final quality = PlaybackMetricScope.quality(context, _layout.line);
    final displayLines = withSelectedPlaybackLine(
      allPlaybackLinesForDisplay(_layout.lines),
      _layout.line,
    );
    final rows = _PlaybackRows(
      displayLines,
      _layout.line,
      _layout.failedRequests,
      order: context.getInheritedWidgetOfExactType<AnimeLineScope>()?.order,
      onSelected: _layout.onLineSelected,
      onReportAd: _layout.onReportAd,
    );

    if (_layout.windowsSidebar case final sidebar?) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: _layout.player),
          Offstage(
            offstage: sidebar.collapsed,
            child: TickerMode(
              enabled: !sidebar.collapsed,
              child: ExcludeFocus(
                excluding: sidebar.collapsed,
                child: _WindowsPlayerSidebar(
                  layout: _layout,
                  data: sidebar,
                  rows: rows,
                ),
              ),
            ),
          ),
        ],
      );
    }

    final playableCount = rows.readyCount;
    return ColoredBox(
      color: AppColors.theaterBg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Left stage: video canvas + concise theater info footer
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: _layout.player),
                Container(
                  padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                  decoration: const BoxDecoration(
                    color: AppColors.theaterPanel,
                    border: Border(
                      top: BorderSide(
                        color: AppColors.theaterBorder,
                        width: 0.75,
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    _layout.subject.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleMedium
                                        ?.copyWith(
                                          color: AppColors.theaterInk,
                                          fontWeight: FontWeight.w800,
                                        ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.primary.withValues(
                                      alpha: 0.16,
                                    ),
                                    borderRadius: BorderRadius.circular(
                                      AppRadius.xs,
                                    ),
                                  ),
                                  child: Text(
                                    _layout.episode.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: scheme.primary,
                                          fontWeight: FontWeight.w700,
                                        ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              [
                                if (_layout.line?.providerName.isNotEmpty ==
                                        true &&
                                    !_layout.line!.providerName.contains('://'))
                                  _layout.line!.providerName,
                                if (quality != null && quality.isNotEmpty)
                                  quality,
                                if (playableCount > 0) '$playableCount 条可用线路',
                                if (_layout.subject.year != '未知')
                                  _layout.subject.year,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: AppColors.theaterMuted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      if (_layout.onToggleTheaterMode != null)
                        OutlinedButton.icon(
                          onPressed: _layout.onToggleTheaterMode,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.theaterInk,
                            side: const BorderSide(
                              color: AppColors.theaterBorderBright,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(Icons.width_wide_rounded, size: 16),
                          label: const Text('宽屏'),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Right 344px tabbed sidebar: Episodes + Playback Lines
          Container(
            width: 344,
            decoration: const BoxDecoration(
              color: AppColors.theaterPanel,
              border: Border(
                left: BorderSide(color: AppColors.theaterBorder, width: 0.75),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    children: [
                      _TheaterSidebarTab(
                        label: '选集 (${_layout.episodes.length})',
                        selected: _sidebarTab == 0,
                        onTap: () => setState(() => _sidebarTab = 0),
                      ),
                      const SizedBox(width: 8),
                      _TheaterSidebarTab(
                        label: '线路 (${rows.routeCount})',
                        selected: _sidebarTab == 1,
                        onTap: () => setState(() => _sidebarTab = 1),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: _sidebarTab == 0 ? '展开全部选集' : '管理线路',
                        visualDensity: VisualDensity.compact,
                        onPressed: _sidebarTab == 0
                            ? _layout.onEpisodePanel
                            : _layout.onLinePanel,
                        icon: const Icon(
                          Icons.open_in_full_rounded,
                          size: 16,
                          color: AppColors.theaterMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: AppColors.theaterBorder),
                Expanded(
                  child: _sidebarTab == 0
                      ? _DesktopEpisodeGrid(
                          episodes: _layout.episodes,
                          schedule: _layout.schedule,
                          subjectKey: _layout.subject.identityKey,
                          selectedKey: _layout.episodeKey,
                          onSelected: _layout.onEpisodeSelected,
                        )
                      : displayLines.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Text(
                              _layout.loadingLines ? '正在检索可用线路…' : '暂无可切换线路',
                              style: const TextStyle(
                                color: AppColors.theaterMuted,
                              ),
                            ),
                          ),
                        )
                      : KeyedSubtree(
                          key: ValueKey(_layout.episodeKey),
                          child: rows.compactList(),
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TheaterSidebarTab extends StatelessWidget {
  const _TheaterSidebarTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected ? scheme.primary : AppColors.theaterPanelHigh,
      borderRadius: BorderRadius.circular(AppRadius.sm),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(
            label,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
              color: selected ? scheme.onPrimary : AppColors.theaterMuted,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopEpisodeGrid extends StatelessWidget {
  const _DesktopEpisodeGrid({
    this.controller,
    this.rowHeight,
    required this.episodes,
    required this.schedule,
    required this.subjectKey,
    required this.selectedKey,
    required this.onSelected,
  });

  final ScrollController? controller;
  final double? rowHeight;
  final List<AnimeEpisode> episodes;
  final EpisodeSchedule schedule;
  final String subjectKey;
  final String selectedKey;
  final ValueChanged<AnimeEpisode> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (episodes.isEmpty) {
      return const Center(
        child: Text('暂无可选剧集', style: TextStyle(color: AppColors.theaterMuted)),
      );
    }
    final multiple = _multipleSeasons(episodes);
    return GridView.builder(
      controller: controller,
      padding: controller == null ? const EdgeInsets.all(12) : EdgeInsets.zero,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 4,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        mainAxisExtent: rowHeight ?? (schedule.next == null ? null : 64),
        childAspectRatio: 1.55,
      ),
      itemCount: episodes.length,
      itemBuilder: (context, index) {
        final ep = episodes[index];
        final release = schedule[ep];
        final key = ep.scopedKey(subjectKey: subjectKey);
        final isSelected = key == selectedKey;
        final title = _episodeLabel(ep, multiple);
        return Semantics(
          key: ValueKey(('playerEpisode', key)),
          selected: isSelected,
          child: Tooltip(
            message: release == null ? title : '$title\n${release.label}',
            child: Material(
              color: isSelected ? scheme.primary : AppColors.theaterPanelHigh,
              borderRadius: BorderRadius.circular(AppRadius.sm),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => onSelected(ep),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _episodeLabel(ep, multiple, compact: true),
                          semanticsLabel: title,
                          style: Theme.of(context).textTheme.labelLarge
                              ?.copyWith(
                                color: isSelected
                                    ? scheme.onPrimary
                                    : AppColors.theaterInk,
                                fontWeight: FontWeight.w700,
                              ),
                        ),
                        if (release != null)
                          Text(
                            release.compactLabel,
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: isSelected
                                      ? scheme.onPrimary
                                      : AppColors.theaterMuted,
                                ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

@visibleForTesting
bool usesDesktopTheaterSplitLayoutForSize(
  Size size,
  TargetPlatform platform, {
  required bool fullscreen,
  required bool theaterExpanded,
}) {
  if (fullscreen || theaterExpanded) return false;
  if (usesMobilePlayerLayoutForSize(size, platform)) return false;
  if (platform == TargetPlatform.windows) {
    return size.width >= 800 && size.height >= 450;
  }
  return size.width >= 960 && size.height >= 540;
}

@visibleForTesting
bool usesMobilePlayerLayoutForSize(Size size, TargetPlatform platform) {
  final mobilePlatform =
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;
  // A portrait Android/iOS player is still a mobile surface on large-density
  // emulators and tablets. Using only shortestSide here made MuMu portrait
  // windows fall through to the desktop chrome and cover the video with
  // every desktop control.
  if (mobilePlatform && size.height > size.width) return true;
  return size.width < 640 || (mobilePlatform && size.shortestSide < 600);
}

@visibleForTesting
bool usesCompactPlayerBottomControlsForSize(
  Size size,
  TargetPlatform platform,
) {
  return size.height > size.width &&
      usesMobilePlayerLayoutForSize(size, platform);
}

@visibleForTesting
bool usesPortraitPlayerPageLayoutForSize(
  Size size,
  TargetPlatform platform, {
  required bool fullscreen,
}) {
  return !fullscreen &&
      size.height > size.width &&
      usesMobilePlayerLayoutForSize(size, platform);
}

bool _isMobilePlayerLayout(BuildContext context) =>
    usesMobilePlayerLayoutForSize(
      MediaQuery.sizeOf(context),
      defaultTargetPlatform,
    );

@visibleForTesting
SafeArea buildPlayerSafeArea({
  required bool fullscreen,
  required Widget child,
  Widget? windowsTitleBar,
}) {
  return SafeArea(
    left: !fullscreen,
    top: !fullscreen,
    right: !fullscreen,
    bottom: !fullscreen,
    // Fullscreen hides the row but keeps the same owner and video subtree.
    child: windowsTitleBar == null
        ? child
        : WindowsTitleBarScope(
            child: Column(
              children: [
                windowsTitleBar,
                Expanded(child: child),
              ],
            ),
          ),
  );
}
