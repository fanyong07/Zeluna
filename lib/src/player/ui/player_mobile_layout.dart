part of '../player_page.dart';

class _PortraitPlayerDetails extends StatefulWidget {
  const _PortraitPlayerDetails(this.layout, {this.windowsOverview});

  final _WindowsOverviewData? windowsOverview;

  final _ResponsivePlayerLayout layout;

  @override
  State<_PortraitPlayerDetails> createState() => _PortraitPlayerDetailsState();
}

class _PortraitPlayerDetailsState extends State<_PortraitPlayerDetails> {
  _ResponsivePlayerLayout get _layout => widget.layout;

  var _summaryExpanded = false;
  static const _inset = 4.0;
  static const _stride = _PortraitEpisodeCard.width + 2 * _inset;
  ScrollController? _episodeScroll;
  late int _episodeIndex = _selectedIndex();

  int _selectedIndex() {
    final subjectKey = _layout.subject.identityKey;
    final selectedKey = _layout.episodeKey;
    return _layout.episodes.indexWhere(
      (item) => item.scopedKey(subjectKey: subjectKey) == selectedKey,
    );
  }

  double _episodeOffset(double width) {
    final center = (_episodeIndex + 0.5) * _stride;
    final end = math.max(0.0, _layout.episodes.length * _stride - width);
    return (center - width / 2).clamp(0.0, end);
  }

  @override
  void didUpdateWidget(_PortraitPlayerDetails oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.layout;
    if (old.episodeKey == _layout.episodeKey &&
        identical(old.episodes, _layout.episodes)) {
      return;
    }
    final index = _selectedIndex();
    if (index == _episodeIndex) return;
    _episodeIndex = index;
    if (index < 0) return;
    // Playback ticks must not pull the user back while browsing other episodes.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _episodeScroll;
      if (!mounted ||
          scroll == null ||
          !scroll.hasClients ||
          index != _episodeIndex) {
        return;
      }
      final position = scroll.position;
      final start = index * _stride + _inset - position.pixels;
      if (start < 0 ||
          start + _PortraitEpisodeCard.width > position.viewportDimension) {
        scroll.jumpTo(_episodeOffset(position.viewportDimension));
      }
    });
  }

  @override
  void dispose() {
    _episodeScroll?.dispose();
    super.dispose();
  }

  Widget _episodeStrip(BuildContext context, BoxConstraints constraints) {
    final scroll = _episodeScroll ??= ScrollController(
      initialScrollOffset: _episodeOffset(constraints.maxWidth),
      keepScrollOffset: false,
    );
    final multiple = _multipleSeasons(_layout.episodes);
    return ListView.builder(
      controller: scroll,
      scrollDirection: Axis.horizontal,
      itemExtent: _stride,
      itemCount: _layout.episodes.length,
      itemBuilder: (context, index) {
        final episode = _layout.episodes[index];
        final key = episode.scopedKey(subjectKey: _layout.subject.identityKey);
        return Semantics(
          key: ValueKey(('playerEpisode', key)),
          selected: index == _episodeIndex,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: _inset),
            child: _PortraitEpisodeCard(
              subject: _layout.subject,
              desktop: widget.windowsOverview != null,
              allowImages: widget.windowsOverview == null || !_layout.offline,
              episode: episode,
              multiple: multiple,
              release: _layout.schedule[episode],
              selected: index == _episodeIndex,
              onTap: () => _layout.onEpisodeSelected(episode),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = _portraitPlayerSummary(_layout.subject, _layout.episode);
    if (widget.windowsOverview case final overview?) {
      return _WindowsPlayerOverview(
        layout: _layout,
        data: overview,
        summary: summary,
        expanded: _summaryExpanded,
        toggleSummary: () =>
            setState(() => _summaryExpanded = !_summaryExpanded),
        index: _episodeIndex,
        episodes: SizedBox(
          height: _PortraitEpisodeCard.heightFor(context),
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(context).copyWith(
              dragDevices: {
                ...ScrollConfiguration.of(context).dragDevices,
                PointerDeviceKind.mouse,
              },
            ),
            child: LayoutBuilder(builder: _episodeStrip),
          ),
        ),
      );
    }
    final displayLines = withSelectedPlaybackLine(_layout.lines, _layout.line);
    final routeCount = displayLines
        .where((line) => line.hasRouteUrl && !line.isChapterResolution)
        .length;
    final pendingCount = displayLines.length - routeCount;
    final playableCount = selectablePlaybackLines(
      displayLines.where(
        (line) => !line.isChapterResolution && !playbackRowNeedsCheck(line),
      ),
      _layout.failedRequests,
    ).length;
    final metadata = <String>[
      if (_layout.subject.year != '未知') _layout.subject.year,
      if (_layout.subject.platform.trim().isNotEmpty) _layout.subject.platform,
      ..._layout.subject.categories
          .map((item) => item.name.trim())
          .where((item) => item.isNotEmpty)
          .take(3),
    ];
    return ListView(
      key: const ValueKey('portraitPlayerDetails'),
      padding: const EdgeInsets.only(bottom: 36),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _layout.subject.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  color: AppColors.theaterInk,
                  fontWeight: FontWeight.w900,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _layout.episode.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (metadata.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 7,
                  runSpacing: 7,
                  children: [
                    for (final item in metadata)
                      _PortraitMetadataChip(label: item),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Text(
                summary,
                maxLines: _summaryExpanded ? null : 3,
                overflow: _summaryExpanded
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: AppColors.theaterMuted,
                  height: 1.55,
                ),
              ),
              if (summary.length > 72)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () =>
                        setState(() => _summaryExpanded = !_summaryExpanded),
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.primary,
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      minimumSize: const Size(0, 34),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(_summaryExpanded ? '收起' : '展开'),
                  ),
                ),
              const SizedBox(height: 18),
              _PortraitSectionCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _PortraitSectionHeader(
                      title: '选集 · ${_layout.episode.displayTitle}',
                      trailing: _layout.episodes.isEmpty
                          ? '0/0'
                          : '${_episodeIndex < 0 ? 1 : _episodeIndex + 1}/${_layout.episodes.length}',
                      onTap: _layout.onEpisodePanel,
                    ),
                    const Divider(height: 25, color: AppColors.theaterBorder),
                    if (_layout.episodes.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 4),
                        child: Text(
                          '暂无可选剧集',
                          style: TextStyle(color: AppColors.theaterMuted),
                        ),
                      )
                    else
                      SizedBox(
                        height: _PortraitEpisodeCard.heightFor(context),
                        child: LayoutBuilder(builder: _episodeStrip),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              _PortraitSectionCard(
                child: Column(
                  children: [
                    _PortraitSectionHeader(
                      title: '播放线路',
                      trailing: displayLines.isEmpty
                          ? (_layout.loadingLines ? '查找中' : '暂无')
                          : '$routeCount 条 · $playableCount 可播'
                                '${pendingCount > 0 ? ' · $pendingCount 项暂无线路' : ''}',
                      onTap: _layout.onLinePanel,
                    ),
                    const Divider(height: 21, color: AppColors.theaterBorder),
                    if (displayLines.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          children: [
                            if (_layout.loadingLines) ...[
                              const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              child: Text(
                                _layout.loadingLines
                                    ? '正在查找并验证可用线路…'
                                    : '当前没有可直接播放的线路',
                                style: const TextStyle(
                                  color: AppColors.theaterMuted,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: _layout.onLinePanel,
                              child: const Text('管理'),
                            ),
                          ],
                        ),
                      )
                    else
                      PortraitPlaybackLineList(
                        key: ValueKey(_layout.episodeKey),
                        lines: displayLines,
                        selectedLine: _layout.line,
                        failedRequests: _layout.failedRequests,
                        onSelected: _layout.onLineSelected,
                        onReportAd: _layout.onReportAd,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Scrollable full inventory: no hidden "first four" subset on mobile.
class PortraitPlaybackLineList extends StatelessWidget {
  const PortraitPlaybackLineList({
    super.key,
    required this.lines,
    required this.selectedLine,
    required this.failedRequests,
    required this.onSelected,
    this.onReportAd,
  });
  final List<PlaybackLine> lines;
  final PlaybackLine? selectedLine;
  final Set<PlaybackRequestKey> failedRequests;
  final ValueChanged<PlaybackLine> onSelected;
  final ValueChanged<PlaybackLine>? onReportAd;

  @override
  Widget build(BuildContext context) {
    final visible = allPlaybackLinesForDisplay(lines);
    final rows = _PlaybackRows(
      visible,
      selectedLine,
      failedRequests,
      order: context.getInheritedWidgetOfExactType<AnimeLineScope>()?.order,
      onSelected: onSelected,
      onReportAd: onReportAd,
    );
    return SizedBox(
      height: math.min(
        visible.length * 168.0 +
            (context.getInheritedWidgetOfExactType<AnimeLineScope>() == null
                ? 0
                : 88),
        420,
      ),
      child: rows.compactList(portrait: true),
    );
  }
}

class _PortraitMetadataChip extends StatelessWidget {
  const _PortraitMetadataChip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.theaterPanelHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.theaterBorder),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: AppColors.theaterMuted,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _PortraitSectionCard extends StatelessWidget {
  const _PortraitSectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.theaterPanel,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: AppColors.theaterBorder.withValues(alpha: 0.7),
          width: 0.75,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        child: child,
      ),
    );
  }
}

class _PortraitSectionHeader extends StatelessWidget {
  const _PortraitSectionHeader({
    super.key,
    this.expanded,
    required this.title,
    required this.trailing,
    required this.onTap,
  });

  final bool? expanded;
  final String title;
  final String trailing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: AppColors.theaterInk,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            trailing,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: AppColors.theaterMuted),
          ),
          const SizedBox(width: 2),
          AnimatedRotation(
            turns: expanded == true ? 0.25 : 0,
            duration: const Duration(milliseconds: 150),
            child: const Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: AppColors.theaterMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _PortraitEpisodeCard extends StatelessWidget {
  static const width = 160.0;

  static double heightFor(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    // Reserve two lines below the 16:9 thumbnail, including large system text.
    final labels = (scaler.scale(14) + scaler.scale(11)) * 1.5;
    return width * 9 / 16 + 14 + math.max(38.0, labels);
  }

  const _PortraitEpisodeCard({
    required this.desktop,
    required this.allowImages,
    required this.subject,
    required this.episode,
    required this.multiple,
    required this.release,
    required this.selected,
    required this.onTap,
  });

  final bool desktop;
  final bool allowImages;
  final AnimeSubject subject;
  final AnimeEpisode episode;
  final bool multiple;
  final EpisodeRelease? release;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hasCover =
        allowImages &&
        ((episode.thumbnailUrl?.trim().isNotEmpty ?? false) ||
            (subject.coverUrl?.trim().isNotEmpty ?? false));
    return SizedBox(
      width: width,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(
                    color: selected
                        ? Theme.of(context).colorScheme.primary
                        : AppColors.theaterBorder,
                    width: selected ? 1.8 : 0.8,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      PosterArt(
                        coverUrl: allowImages ? episode.thumbnailUrl : null,
                        fallbackCoverUrl: allowImages ? subject.coverUrl : null,
                      ),
                      if (!hasCover)
                        const Center(
                          child: Icon(
                            Icons.movie_filter_rounded,
                            color: AppColors.theaterMuted,
                          ),
                        ),
                      Positioned(
                        left: 6,
                        bottom: 5,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.68),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 3,
                            ),
                            child: Text(
                              episode.duration.trim().isEmpty
                                  ? '第${episode.displayNumber}集'
                                  : episode.duration,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 7),
            Text(
              multiple &&
                      (desktop ||
                          MediaQuery.textScalerOf(context).scale(14) * 9 >
                              width)
                  ? _episodeLabel(episode, multiple, compact: true)
                  : _episodeLabel(episode, multiple),
              semanticsLabel: _episodeLabel(episode, multiple),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: selected
                    ? Theme.of(context).colorScheme.primary
                    : AppColors.theaterInk,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                release?.label ?? episode.airdate ?? '播出日期未知',
                maxLines: 1,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: release == null
                      ? AppColors.theaterFaint
                      : AppColors.theaterMuted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _portraitPlayerSummary(AnimeSubject subject, AnimeEpisode episode) {
  final subjectSummary = subject.summary.trim();
  if (subjectSummary.isNotEmpty && !subjectSummary.startsWith('暂无')) {
    return subjectSummary;
  }
  final episodeSummary = episode.description.trim();
  if (episodeSummary.isNotEmpty && !episodeSummary.startsWith('暂无')) {
    return episodeSummary;
  }
  return '这部作品暂时没有可用的简介。';
}
