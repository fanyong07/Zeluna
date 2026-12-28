part of '../player_page.dart';

class _PortraitPlayerDetails extends StatefulWidget {
  const _PortraitPlayerDetails(this.layout);

  final _ResponsivePlayerLayout layout;

  @override
  State<_PortraitPlayerDetails> createState() => _PortraitPlayerDetailsState();
}

class _PortraitPlayerDetailsState extends State<_PortraitPlayerDetails> {
  _ResponsivePlayerLayout get _layout => widget.layout;

  var _summaryExpanded = false;

  @override
  Widget build(BuildContext context) {
    final summary = _portraitPlayerSummary(_layout.subject, _layout.episode);
    final episodeIndex = _layout.episodes.indexWhere(
      (item) => item.id == _layout.episode.id,
    );
    final previewEpisodes = _portraitEpisodePreview(
      _layout.episodes,
      _layout.episode,
    );
    final displayLines = withSelectedPlaybackLine(_layout.lines, _layout.line);
    final routeCount = displayLines.where((line) => line.hasRouteUrl).length;
    final pendingCount = displayLines.length - routeCount;
    final playableCount = selectablePlaybackLines(
      displayLines,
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
                          : '${episodeIndex < 0 ? 1 : episodeIndex + 1}/${_layout.episodes.length}',
                      onTap: _layout.onEpisodePanel,
                    ),
                    const Divider(height: 25, color: AppColors.theaterBorder),
                    if (previewEpisodes.isEmpty)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 4),
                        child: Text(
                          '暂无可选剧集',
                          style: TextStyle(color: AppColors.theaterMuted),
                        ),
                      )
                    else
                      SizedBox(
                        height: 142,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: previewEpisodes.length,
                          separatorBuilder: (context, index) =>
                              const SizedBox(width: 10),
                          itemBuilder: (context, index) {
                            final episode = previewEpisodes[index];
                            return _PortraitEpisodeCard(
                              subject: _layout.subject,
                              episode: episode,
                              release: _layout.schedule[episode],
                              selected: episode.id == _layout.episode.id,
                              onTap: () => _layout.onEpisodeSelected(episode),
                            );
                          },
                        ),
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
                                '${pendingCount > 0 ? ' · $pendingCount 项待查' : ''}',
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
      onSelected: onSelected,
      onReportAd: onReportAd,
    );
    return SizedBox(
      height: math.min(visible.length * 168.0, 420),
      child: ListView.separated(
        primary: false,
        itemCount: visible.length,
        separatorBuilder: (_, _) =>
            const Divider(height: 1, color: AppColors.theaterBorder),
        itemBuilder: (_, index) {
          return rows.tile(visible[index], portrait: true);
        },
      ),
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
    required this.title,
    required this.trailing,
    required this.onTap,
  });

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
          const Icon(
            Icons.chevron_right_rounded,
            size: 20,
            color: AppColors.theaterMuted,
          ),
        ],
      ),
    );
  }
}

class _PortraitEpisodeCard extends StatelessWidget {
  const _PortraitEpisodeCard({
    required this.subject,
    required this.episode,
    required this.release,
    required this.selected,
    required this.onTap,
  });

  final AnimeSubject subject;
  final AnimeEpisode episode;
  final EpisodeRelease? release;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 160,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 16 / 9,
              child: DecoratedBox(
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
                        coverUrl: episode.thumbnailUrl ?? subject.coverUrl,
                        title: episode.displayTitle,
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
              episode.displayTitle,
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

List<AnimeEpisode> _portraitEpisodePreview(
  List<AnimeEpisode> episodes,
  AnimeEpisode selected,
) {
  if (episodes.length <= 4) return episodes;
  final selectedIndex = episodes.indexWhere((item) => item.id == selected.id);
  final safeIndex = selectedIndex < 0 ? 0 : selectedIndex;
  final start = (safeIndex - 1).clamp(0, episodes.length - 4);
  return episodes.sublist(start, start + 4);
}
