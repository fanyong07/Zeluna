part of '../player_page.dart';

/// The strip belongs to the video controls. Leave the resize border to Windows.
class _SidebarHandle extends StatelessWidget {
  const _SidebarHandle({required this.collapsed, required this.onTap});

  static const hitWidth = 32.0;
  static const hitHeight = 84.0;
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = collapsed ? '展开右侧栏' : '收起右侧栏';
    return Tooltip(
      message: label,
      child: SizedBox(
        width: hitWidth,
        height: hitHeight,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(12),
            ),
            child: Align(
              alignment: Alignment.centerRight,
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  color: Color(0x96090B12),
                  borderRadius: BorderRadius.horizontal(
                    left: Radius.circular(10),
                  ),
                  border: Border.fromBorderSide(
                    BorderSide(color: Colors.white24, width: 0.7),
                  ),
                ),
                child: SizedBox(
                  width: 22,
                  height: 68,
                  child: Center(
                    child: AnimatedRotation(
                      turns: collapsed ? 0.5 : 0,
                      duration: const Duration(milliseconds: 150),
                      child: const CustomPaint(
                        size: Size(8, 14),
                        painter: _SidebarChevron(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarChevron extends CustomPainter {
  const _SidebarChevron();

  @override
  void paint(Canvas canvas, Size size) {
    final arrow = Path()
      ..moveTo(1, 1)
      ..lineTo(size.width - 1, size.height / 2)
      ..lineTo(1, size.height - 1);
    canvas.drawPath(
      arrow,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(_SidebarChevron oldDelegate) => false;
}

typedef _WindowsSidebarData = ({
  bool collapsed,
  VoidCallback onDanmaku,
  VoidCallback? onDownload,
  bool danmakuEnabled,
  int remoteCount,
  int localCount,
});

typedef _WindowsOverviewData = ({
  _WindowsSidebarData sidebar,
  _PlaybackRows rows,
});

class _WindowsPlayerSidebar extends StatelessWidget {
  const _WindowsPlayerSidebar({
    required this.layout,
    required this.data,
    required this.rows,
  });

  final _ResponsivePlayerLayout layout;
  final _WindowsSidebarData data;
  final _PlaybackRows rows;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return Container(
      width: (width / 3).clamp(290.0, 388.0),
      decoration: const BoxDecoration(
        color: AppColors.theaterBg,
        border: Border(left: BorderSide(color: AppColors.theaterBorder)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: _windowsSidebarHeaderHeight,
            child: Row(
              children: [
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    '简介',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: AppColors.theaterMuted,
                    ),
                  ),
                ),
                WindowsCaptionButtons(width: width < 960 ? 36 : 44),
              ],
            ),
          ),
          const Divider(height: 1, color: AppColors.theaterBorder),
          Expanded(
            child: _PortraitPlayerDetails(
              layout,
              windowsOverview: (sidebar: data, rows: rows),
            ),
          ),
          if (!layout.offline && layout.subject.source != 'direct') ...[
            const Divider(height: 1, color: AppColors.theaterBorder),
            _WindowsWorkActions(
              key: const ValueKey('windowsWorkActions'),
              subject: layout.subject,
              onDownload: data.onDownload,
            ),
          ],
        ],
      ),
    );
  }
}

class _WindowsPlayerOverview extends StatelessWidget {
  const _WindowsPlayerOverview({
    required this.layout,
    required this.data,
    required this.summary,
    required this.expanded,
    required this.toggleSummary,
    required this.index,
    required this.episodes,
  });

  final _ResponsivePlayerLayout layout;
  final _WindowsOverviewData data;
  final String summary;
  final bool expanded;
  final VoidCallback toggleSummary;
  final int index;
  final Widget episodes;

  @override
  Widget build(BuildContext context) {
    final subject = layout.subject;
    final text = Theme.of(context).textTheme;
    final score = subject.ratingScore;
    final metadata =
        {subject.year, subject.region.trim(), subject.platform.trim()}
            .where(
              (item) => !const {'', '未知', 'local', 'direct'}.contains(item),
            )
            .join(' · ');
    final sidebar = data.sidebar;
    final showScore = score != null && score.isFinite && score > 0;
    final infoStyle = text.bodyMedium?.copyWith(
      color: AppColors.theaterMuted,
      height: 1.5,
    );
    return SingleChildScrollView(
      key: const ValueKey('windowsPlayerOverview'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            subject.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: text.titleLarge?.copyWith(
              color: AppColors.theaterInk,
              fontWeight: FontWeight.w800,
            ),
          ),
          if (metadata.isNotEmpty || showScore) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    metadata,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(
                      color: AppColors.theaterMuted,
                    ),
                  ),
                ),
                if (showScore) ...[
                  const SizedBox(width: 8),
                  const Icon(
                    Icons.star_rounded,
                    size: 17,
                    color: Color(0xffffc450),
                  ),
                  const SizedBox(width: 3),
                  Text(
                    score.toStringAsFixed(1),
                    style: text.titleSmall?.copyWith(
                      color: const Color(0xffffc450),
                    ),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 7),
          LayoutBuilder(
            builder: (context, constraints) {
              final painter = TextPainter(
                text: TextSpan(text: summary, style: infoStyle),
                maxLines: 3,
                textScaler: MediaQuery.textScalerOf(context),
                textDirection: Directionality.of(context),
              )..layout(maxWidth: constraints.maxWidth);
              final truncated = painter.didExceedMaxLines;
              painter.dispose();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    summary,
                    maxLines: expanded ? null : 3,
                    overflow: expanded
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: infoStyle,
                  ),
                  if (truncated)
                    TextButton(
                      onPressed: toggleSummary,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(40, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: EdgeInsets.zero,
                      ),
                      child: Text(expanded ? '收起' : '展开'),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          _WindowsPlaybackSections(
            layout: layout,
            rows: data.rows,
            index: index,
            preview: episodes,
          ),
          const SizedBox(height: 12),
          _PortraitSectionCard(
            child: Column(
              children: [
                _PortraitSectionHeader(
                  title: '弹幕',
                  trailing: sidebar.danmakuEnabled ? '查看与设置' : '已关闭',
                  onTap: sidebar.onDanmaku,
                ),
                const Divider(height: 20, color: AppColors.theaterBorder),
                Row(
                  children: [
                    Text('在线弹幕', style: infoStyle),
                    const Spacer(),
                    Text('${sidebar.remoteCount} 条', style: infoStyle),
                  ],
                ),
                if (sidebar.localCount > 0) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Text('本地弹幕', style: infoStyle),
                      const Spacer(),
                      Text('${sidebar.localCount} 条', style: infoStyle),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WindowsWorkActions extends ConsumerStatefulWidget {
  const _WindowsWorkActions({
    super.key,
    required this.subject,
    required this.onDownload,
  });

  final AnimeSubject subject;
  final VoidCallback? onDownload;

  @override
  ConsumerState<_WindowsWorkActions> createState() =>
      _WindowsWorkActionsState();
}

class _WindowsWorkActionsState extends ConsumerState<_WindowsWorkActions> {
  bool _busy = false;

  Future<void> _toggle(Future<bool> Function(AnimeSubject) toggle) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await toggle(widget.subject);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('未能保存更改，请稍后重试')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final subject = widget.subject;
    final saved = ref.watch(
      animeControllerProvider.select((value) {
        final state = value.value;
        return (
          following:
              state?.following.any(
                (e) => sameSubjectIdentity(e.subject, subject),
              ) ??
              false,
          favorite:
              state?.favorites.any(
                (e) => sameSubjectIdentity(e.subject, subject),
              ) ??
              false,
        );
      }),
    );
    final follow = switch (subjectContentTypeOf(subject)) {
      SubjectContentType.movie => '想看',
      SubjectContentType.series => '追剧',
      SubjectContentType.anime => '追番',
    };
    Widget button(
      IconData icon,
      String label,
      VoidCallback? onPressed, {
      Color? color,
    }) {
      return Expanded(
        child: TextButton.icon(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            foregroundColor: color ?? AppColors.theaterMuted,
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
          ),
          icon: Icon(icon, size: 18),
          label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      child: Row(
        children: [
          button(
            saved.following
                ? Icons.bookmark_rounded
                : Icons.bookmark_border_rounded,
            saved.following ? '已$follow' : follow,
            _busy
                ? null
                : () => _toggle(
                    ref.read(animeControllerProvider.notifier).toggleFollowing,
                  ),
            color: saved.following ? const Color(0xff87bbff) : null,
          ),
          button(
            saved.favorite
                ? Icons.favorite_rounded
                : Icons.favorite_border_rounded,
            saved.favorite ? '已收藏' : '收藏',
            _busy
                ? null
                : () => _toggle(
                    ref.read(animeControllerProvider.notifier).toggleFavorite,
                  ),
            color: saved.favorite ? const Color(0xffff90ab) : null,
          ),
          if (widget.onDownload != null)
            button(
              Icons.download_rounded,
              '下载',
              _busy ? null : widget.onDownload,
            ),
        ],
      ),
    );
  }
}

enum _PlaybackSection { episodes, lines }

class _WindowsPlaybackSections extends StatefulWidget {
  const _WindowsPlaybackSections({
    required this.layout,
    required this.rows,
    required this.index,
    required this.preview,
  });

  final _ResponsivePlayerLayout layout;
  final _PlaybackRows rows;
  final int index;
  final Widget preview;

  @override
  State<_WindowsPlaybackSections> createState() =>
      _WindowsPlaybackSectionsState();
}

class _WindowsPlaybackSectionsState extends State<_WindowsPlaybackSections> {
  _PlaybackSection? _expanded;
  final _contentKey = GlobalKey();

  void _toggle(_PlaybackSection section) {
    setState(() => _expanded = _expanded == section ? null : section);
    if (_expanded == null) return;
    // If the header was near the bottom of a short window, reveal the list too.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final content = _contentKey.currentContext;
      if (!mounted || content == null || _expanded != section) return;
      Scrollable.ensureVisible(
        content,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    final rows = widget.rows;
    final total = layout.episodes.length;
    final index = widget.index;
    final showGrid = _expanded == _PlaybackSection.episodes;
    final showLines = _expanded == _PlaybackSection.lines;
    final line = layout.line;
    final current = line == null ? '' : playbackLineShortLabel(line);
    final style = Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: AppColors.theaterMuted,
      height: 1.5,
    );
    return _PortraitSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: showGrid,
            child: _PortraitSectionHeader(
              key: const ValueKey('windowsToggleEpisodes'),
              title:
                  '选集 · ${_episodeLabel(layout.episode, _multipleSeasons(layout.episodes))}',
              trailing: index < 0 ? '$total 集' : '${index + 1}/$total',
              expanded: showGrid,
              onTap: () => _toggle(_PlaybackSection.episodes),
            ),
          ),
          const Divider(height: 20, color: AppColors.theaterBorder),
          // Keep the preview attached so changing episode also moves its strip.
          Offstage(
            offstage: showGrid,
            child: total == 0 ? Text('暂无可选剧集', style: style) : widget.preview,
          ),
          if (showGrid)
            KeyedSubtree(
              key: _contentKey,
              child: _WindowsEpisodeGrid(
                key: const ValueKey('windowsEpisodeGrid'),
                layout: layout,
                index: index,
              ),
            ),
          const Divider(height: 20, color: AppColors.theaterBorder),
          Semantics(
            button: true,
            expanded: showLines,
            child: _PortraitSectionHeader(
              key: const ValueKey('windowsToggleLines'),
              title: '播放线路',
              trailing: rows.routeCount == 0
                  ? (layout.loadingLines ? '查找中' : '暂无')
                  : '${rows.readyCount}/${rows.routeCount} 可用',
              expanded: showLines,
              onTap: () => _toggle(_PlaybackSection.lines),
            ),
          ),
          if (showLines) ...[
            const SizedBox(height: 8),
            KeyedSubtree(
              key: _contentKey,
              child: ConstrainedBox(
                key: const ValueKey('windowsLineList'),
                constraints: const BoxConstraints(maxHeight: 260),
                child: rows.items.isEmpty
                    ? Text(
                        layout.loadingLines ? '正在检索可用线路…' : '暂无可切换线路',
                        style: style,
                      )
                    : KeyedSubtree(
                        key: ValueKey(layout.episodeKey),
                        child: CustomScrollView(
                          primary: false,
                          shrinkWrap: true,
                          slivers: [
                            rows.sliver(
                              rows.items,
                              (_, index) => _WindowsLineChoice(
                                rows: rows,
                                line: rows.items[index],
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ] else if (current.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              current,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ],
        ],
      ),
    );
  }
}

/// Tapping a route changes playback. The separate info button only reveals
/// that route's existing metrics, address controls and reporting action.
class _WindowsLineChoice extends StatefulWidget {
  const _WindowsLineChoice({required this.rows, required this.line});
  final _PlaybackRows rows;
  final PlaybackLine line;

  @override
  State<_WindowsLineChoice> createState() => _WindowsLineChoiceState();
}

class _WindowsLineChoiceState extends State<_WindowsLineChoice> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: widget.rows.tile(widget.line, summaryOnly: !_expanded),
          ),
          IconButton(
            tooltip: _expanded ? '收起线路详情' : '展开线路详情',
            onPressed: () => setState(() => _expanded = !_expanded),
            icon: Icon(
              _expanded
                  ? Icons.expand_less_rounded
                  : Icons.info_outline_rounded,
              size: 18,
            ),
            color: AppColors.theaterMuted,
          ),
        ],
      ),
    );
  }
}

/// Bound the height even for long-running series. Start one row before the
/// selected episode and leave the scroll position alone during playback ticks.
class _WindowsEpisodeGrid extends StatefulWidget {
  const _WindowsEpisodeGrid({
    super.key,
    required this.layout,
    required this.index,
  });

  final _ResponsivePlayerLayout layout;
  final int index;

  @override
  State<_WindowsEpisodeGrid> createState() => _WindowsEpisodeGridState();
}

class _WindowsEpisodeGridState extends State<_WindowsEpisodeGrid> {
  int get _rows => (widget.layout.episodes.length + 3) ~/ 4;
  int get _visible => _rows.clamp(1, 4);
  double get _height => widget.layout.schedule.next == null ? 42 : 64;
  late final _scroll = ScrollController(
    keepScrollOffset: false,
    initialScrollOffset:
        (widget.index ~/ 4 - 1).clamp(0, math.max(0, _rows - _visible)) *
        (_height + 8),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final layout = widget.layout;
    return SizedBox(
      height: _visible * (_height + 8) - 8,
      child: _DesktopEpisodeGrid(
        controller: _scroll,
        rowHeight: _height,
        episodes: layout.episodes,
        schedule: layout.schedule,
        subjectKey: layout.subject.identityKey,
        selectedKey: layout.episodeKey,
        onSelected: layout.onEpisodeSelected,
      ),
    );
  }
}
