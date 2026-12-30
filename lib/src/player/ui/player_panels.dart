part of '../player_page.dart';

class _SuperResolutionPanelStatus extends StatelessWidget {
  const _SuperResolutionPanelStatus({
    required this.status,
    required this.onCompareStart,
    required this.onCompareEnd,
  });

  final Anime4KDisplayStatus status;
  final VoidCallback onCompareStart;
  final VoidCallback onCompareEnd;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.primary.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.28)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
        child: Row(
          children: [
            Icon(
              status.previewingOriginal
                  ? Icons.visibility_outlined
                  : Icons.auto_awesome_rounded,
              size: 17,
              color: status.previewingOriginal
                  ? AppColors.theaterMuted
                  : AppColors.primary2,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    status.title,
                    style: const TextStyle(
                      color: AppColors.theaterInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    status.detail,
                    style: const TextStyle(
                      color: AppColors.theaterMuted,
                      fontSize: 10,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Semantics(
              button: true,
              label: '按住查看原画',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                onTapDown: (_) => onCompareStart(),
                onTapUp: (_) => onCompareEnd(),
                onTapCancel: onCompareEnd,
                onLongPressStart: (_) => onCompareStart(),
                onLongPressEnd: (_) => onCompareEnd(),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: status.previewingOriginal
                        ? AppColors.primary.withValues(alpha: 0.22)
                        : AppColors.theaterPanelHigh,
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    child: Text(
                      '按住原画',
                      style: TextStyle(
                        color: AppColors.theaterInk,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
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

class _SuperResolutionPanelNotice extends StatelessWidget {
  const _SuperResolutionPanelNotice({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppStatusColors.probing.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: AppStatusColors.probing.withValues(alpha: 0.28),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(
              Icons.info_outline_rounded,
              size: 17,
              color: AppStatusColors.probing,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(
                  color: AppColors.theaterInk,
                  fontSize: 11,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

bool _isPlayableLine(PlaybackLine? line) {
  return line?.availableWithUrl == true;
}

bool _canSelectPlaybackLine(PlaybackLine line) {
  if (line.isChapterResolution) {
    return false;
  }
  return line.hasRouteUrl && (line.available || line.requiresClientProbe);
}

bool _usesProgressiveRuleLookup(AnimeSubject subject) {
  final source = subject.source.toLowerCase();
  return source != 'direct' &&
      !source.startsWith('m3u-channel:') &&
      !source.startsWith('peertube:') &&
      !source.startsWith('archive:') &&
      !source.startsWith('commons:');
}

String _progressiveLookupMessage(PlaybackLineLookupUpdate update) {
  final progress = update.totalRules <= 0
      ? ''
      : ' ${update.completedRules}/${update.totalRules}';
  return update.phase == PlaybackLineLookupPhase.verification
      ? '正在确认哪些线路可以流畅播放$progress…'
      : '正在查找可用播放线路$progress…';
}

bool _isHlsLine(PlaybackLine? line) {
  if (line == null) return false;
  final format = line.format.trim().toLowerCase();
  if (format.contains('hls') ||
      format.contains('m3u8') ||
      format.contains('mpegurl')) {
    return true;
  }
  final url = line.url?.trim().toLowerCase() ?? '';
  return RegExp(r'\.m3u8(?:$|[?#])').hasMatch(url) ||
      url.contains('type=m3u8') ||
      url.contains('format=m3u8');
}

List<PlaybackLine> _availableLines(List<PlaybackLine> lines) {
  return playablePlaybackLinesInSourceOrder(lines);
}

String _emptyLineMessage(
  List<PlaybackLine> lines, {
  required AnimeSubject subject,
}) {
  final source = subject.source.toLowerCase();
  final isMetadataOnly =
      source.startsWith('cinemeta:') ||
      source.startsWith('tvmaze') ||
      source == 'wikidata';
  if (lines.isEmpty) {
    if (source.startsWith('m3u-channel:')) {
      return '这个直播暂时打不开。可以稍后再试，或到「扩展来源」确认直播源已开启。';
    }
    if (source.startsWith('archive:') ||
        source.startsWith('peertube:') ||
        source.startsWith('commons:')) {
      return '这个公开视频暂时没有可播文件，可能还在处理、已下架或暂时访问不了。';
    }
    if (isMetadataOnly) {
      return '目前只有作品资料，还没有找到可以播放的线路。';
    }
    return '还没有找到适合这部作品的播放线路。可在「扩展来源」里添加更多来源后再试。';
  }
  if (isMetadataOnly) {
    return '已检查 ${lines.length} 条候选线路，但暂时都不能播放。';
  }
  final unavailableCount = lines.where((line) => !line.available).length;
  return playbackUnavailableMessage(lines, count: unavailableCount);
}

String playbackUnavailableMessage(List<PlaybackLine> lines, {int? count}) {
  final unavailableLines = lines.where((line) => !line.available).toList();
  final total = count ?? unavailableLines.length;
  final backendLines = unavailableLines
      .where(
        (line) =>
            line.sourceInventoryId.isNotEmpty ||
            line.providerId.startsWith('zeluna:') ||
            line.providerId.startsWith('aggregate.'),
      )
      .toList();
  final backendMediaCount = backendLines
      .where((line) => line.hasRouteUrl)
      .length;
  if (backendMediaCount > 0) {
    return '找到了 $backendMediaCount 条视频线路，但当前网络下无法打开。请检查网络或代理后重试。';
  }
  if (backendLines.any((line) => line.sourceInventoryId.isNotEmpty)) {
    final summary = summarizePlaybackSourceDiagnostics(backendLines);
    final unqueried = summary.totalSources - summary.queriedSources;
    final pending = unqueried > 0 ? '；其余 $unqueried 项未查询或未接入' : '';
    return '来源库共 ${summary.totalSources} 项，本次实际查询 ${summary.queriedSources} 项$pending。暂未找到这集的可播放地址。';
  }
  if (backendLines.isNotEmpty) {
    return '已经找过 ${backendLines.length} 个在线来源，都没有找到能播的地址。这部作品可能在这些来源里用了别的名字，或者暂时没有资源。';
  }
  final deadCount = unavailableLines
      .where((line) => (line.message ?? '').contains('视频 CDN'))
      .length;
  if (deadCount > 0) {
    return '找到 $total 条线路，其中 $deadCount 条已失效或连接超时，暂时不能播放。';
  }
  return '找到 $total 条线路，但都需要验证或当前设备打不开，暂时不能播放。';
}

String _friendlyPlaybackError(Object error) {
  final text = error.toString();
  if (text.contains('TimeoutException')) return '连接超时';
  if (text.contains('SocketException')) return '网络不可用，或对方暂时无法访问';
  if (text.contains('HTTP 403') || text.contains('403')) return '对方拒绝了访问';
  if (text.contains('HTTP 404') || text.contains('404')) return '视频地址已失效';
  if (text.contains('FormatException')) return '视频地址格式不正确';
  if (text.contains('Failed to open')) return '播放器无法打开这个地址';
  if (text.contains('Empty src') || text.contains('MEDIA_ELEMENT_ERROR')) {
    return '当前没有可播放地址';
  }
  return text.length > 90 ? '${text.substring(0, 90)}...' : text;
}

bool _multipleSeasons(List<AnimeEpisode> episodes) {
  final first = episodes.firstOrNull?.seasonNumber ?? 0;
  return episodes.any((item) => (item.seasonNumber ?? 0) != first);
}

String _episodeLabel(
  AnimeEpisode episode,
  bool multiple, {
  bool compact = false,
}) {
  final season = multiple ? episode.seasonNumber : null;
  if (compact) {
    final number = episode.displayNumber.toString().padLeft(2, '0');
    return season != null && season > 0 ? 'S$season·$number' : number;
  }
  return season != null && season > 0
      ? '第$season季 · ${episode.displayTitle}'
      : episode.displayTitle;
}

class _EpisodePanel extends StatelessWidget {
  const _EpisodePanel({
    required this.subject,
    required this.episodes,
    required this.schedule,
    required this.selected,
    required this.onSelected,
  });
  final AnimeSubject subject;
  final List<AnimeEpisode> episodes;
  final EpisodeSchedule schedule;
  final AnimeEpisode selected;
  final ValueChanged<AnimeEpisode> onSelected;

  @override
  Widget build(BuildContext context) {
    final multiple = _multipleSeasons(episodes);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
      itemCount: episodes.length + 1,
      separatorBuilder: (context, index) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 12, top: 4),
            child: Text(
              '${subject.title} · 共 ${episodes.length} 集',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: AppColors.theaterMuted),
            ),
          );
        }
        final episode = episodes[index - 1];
        final release = schedule[episode];
        final key = episode.scopedKey(subjectKey: subject.identityKey);
        final active =
            key == selected.scopedKey(subjectKey: subject.identityKey);
        return Semantics(
          key: ValueKey(('panelEpisode', key)),
          selected: active,
          button: true,
          label: _episodeLabel(episode, multiple),
          child: Material(
            color: active ? AppColors.theaterPanelHigh : Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(
                color: active
                    ? AppColors.theaterBorderBright
                    : Colors.transparent,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => onSelected(episode),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 14,
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 34,
                      child: Text(
                        episode.displayNumber.toString().padLeft(2, '0'),
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(
                              color: active
                                  ? AppColors.theaterInk
                                  : AppColors.theaterMuted,
                            ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            multiple || episode.title.trim().isEmpty
                                ? _episodeLabel(episode, multiple)
                                : episode.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(color: AppColors.theaterInk),
                          ),
                          if (active || (episode.airdate ?? '').isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              active
                                  ? '当前选集'
                                  : (release?.label ?? episode.airdate!),
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: AppColors.theaterMuted),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (active) ...[
                      const SizedBox(width: 12),
                      const Icon(
                        Icons.play_arrow_rounded,
                        size: 22,
                        color: AppColors.theaterInk,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

Widget _panelSpinner(double size) => SizedBox.square(
  dimension: size,
  child: const CircularProgressIndicator(strokeWidth: 2),
);

Uri? _networkPlaybackAddress(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
          const {'http', 'https'}.contains(uri.scheme.toLowerCase()) &&
          uri.host.isNotEmpty
      ? uri
      : null;
}

enum _PlaybackSourceMode { lines, local, network }

class PlaybackSourcePanel extends StatefulWidget {
  const PlaybackSourcePanel({
    super.key,
    required this.selected,
    required this.lines,
    required this.failedRequests,
    required this.scanning,
    required this.completedRules,
    required this.totalRules,
    required this.onSelected,
    required this.onPickLocal,
    required this.onOpenNetwork,
    required this.onSearch,
    this.ruleCoverage,
    this.onContinue,
    this.onCopyDiagnostics,
    this.onReportAd,
  });

  final PlaybackLine? selected;
  final List<PlaybackLine> lines;
  final Set<PlaybackRequestKey> failedRequests;
  final bool scanning;
  final int completedRules;
  final int totalRules;
  final ValueChanged<PlaybackLine> onSelected;
  final Future<void> Function() onPickLocal;
  final Future<void> Function(String url, Map<String, String> headers)
  onOpenNetwork;
  final Future<void> Function() onSearch;
  final PlaybackRuleCoverage? ruleCoverage;
  final ValueChanged<PlaybackRuleCoverage>? onContinue;
  final Future<void> Function()? onCopyDiagnostics;
  final ValueChanged<PlaybackLine>? onReportAd;

  @override
  State<PlaybackSourcePanel> createState() => _LinePanelState();
}

class _LinePanelState extends State<PlaybackSourcePanel> {
  final _networkUrl = TextEditingController();
  final _networkHeaders = TextEditingController();
  _PlaybackSourceMode _mode = _PlaybackSourceMode.lines;
  bool _working = false;
  String? _error;

  @override
  void dispose() {
    _networkUrl.dispose();
    _networkHeaders.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final coverage = _mode == _PlaybackSourceMode.lines && !widget.scanning
        ? widget.ruleCoverage
        : null;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
          child: _modeBar(context),
        ),
        if (coverage != null || widget.onCopyDiagnostics != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                if (coverage != null) ...[
                  Expanded(
                    child: Text(
                      '规则来源已查 ${coverage.checked} 个，剩余 ${coverage.remaining} 个',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppColors.theaterMuted,
                      ),
                    ),
                  ),
                  if (coverage.remaining > 0 && widget.onContinue != null)
                    TextButton(
                      onPressed: _working
                          ? null
                          : () => widget.onContinue!(coverage),
                      child: const Text('继续查找'),
                    ),
                ] else
                  const Spacer(),
                if (widget.onCopyDiagnostics != null)
                  if (coverage != null)
                    IconButton(
                      onPressed: widget.onCopyDiagnostics,
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      tooltip: '复制播放诊断',
                    )
                  else
                    TextButton.icon(
                      onPressed: widget.onCopyDiagnostics,
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('复制播放诊断'),
                    ),
              ],
            ),
          ),
        if (_mode == _PlaybackSourceMode.lines && _error != null)
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        Expanded(child: _modeBody(context)),
      ],
    );
  }

  Widget _modeBar(BuildContext context) {
    final compact = _isMobilePlayerLayout(context);
    final accent = Theme.of(context).colorScheme.primary;
    Widget tab(_PlaybackSourceMode mode, IconData icon, String label) {
      final selected = _mode == mode;
      final color = selected ? accent : AppColors.theaterMuted;
      return Expanded(
        child: Padding(
          padding: EdgeInsets.all(compact ? 2 : 4),
          child: Material(
            color: selected
                ? accent.withValues(alpha: 0.18)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              key: ValueKey('playbackSourceMode:$label'),
              onTap: () => setState(() {
                _mode = mode;
                _error = null;
              }),
              borderRadius: BorderRadius.circular(10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, color: color, size: compact ? 16 : 19),
                  SizedBox(width: compact ? 3 : 6),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        style: TextStyle(
                          color: color,
                          fontSize: compact ? 11 : 12,
                          fontWeight: selected
                              ? FontWeight.w800
                              : FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.theaterPanelHigh,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SizedBox(
        height: 48,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            tab(_PlaybackSourceMode.lines, Icons.alt_route_rounded, '线路'),
            tab(_PlaybackSourceMode.local, Icons.folder_rounded, '本地'),
            tab(_PlaybackSourceMode.network, Icons.link_rounded, '直链'),
            _searchButton(),
          ],
        ),
      ),
    );
  }

  Widget _searchButton() {
    final busy = widget.scanning || _working;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: TextButton.icon(
          key: const ValueKey('playbackSourceMode:搜索'),
          onPressed: busy
              ? null
              : () {
                  setState(() => _mode = _PlaybackSourceMode.lines);
                  _perform(widget.onSearch);
                },
          style: TextButton.styleFrom(padding: EdgeInsets.zero),
          icon: const Icon(Icons.search_rounded, size: 17),
          label: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(widget.scanning ? '搜索中' : '重新查找'),
          ),
        ),
      ),
    );
  }

  Widget _modeBody(BuildContext context) {
    return switch (_mode) {
      _PlaybackSourceMode.lines => _LinePanelBody(widget),
      _PlaybackSourceMode.local => _sourceAction(
        context,
        icon: Icons.folder_open_rounded,
        title: '播放本地视频',
        message: '选择设备里的视频文件，文件不会上传。',
        buttonLabel: '选择视频文件',
        onPressed: () => _perform(widget.onPickLocal),
      ),
      _PlaybackSourceMode.network => _networkSource(context),
    };
  }

  Widget _sourceAction(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String message,
    required String buttonLabel,
    required Future<void> Function()? onPressed,
  }) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 100),
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: AppColors.theaterPanelHigh,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.theaterBorder),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Icon(
                  icon,
                  size: 42,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 14),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: AppColors.theaterInk,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: AppColors.theaterMuted,
                    height: 1.5,
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: _working || onPressed == null ? null : onPressed,
                  icon: _working ? _panelSpinner(17) : Icon(icon, size: 19),
                  label: Text(_working ? '处理中' : buttonLabel),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _networkSource(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 100),
      children: [
        TextField(
          key: const ValueKey('lineNetworkUrl'),
          controller: _networkUrl,
          keyboardType: TextInputType.url,
          minLines: 2,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: '视频直链',
            hintText: 'https://example.com/video.m3u8',
            prefixIcon: Icon(Icons.link_rounded),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('lineNetworkHeaders'),
          controller: _networkHeaders,
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(
            labelText: '请求头（可选，每行一个）',
            hintText: 'Referer: https://example.com/\nUser-Agent: ...',
            prefixIcon: Icon(Icons.http_rounded),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('lineNetworkPlay'),
          onPressed: _working ? null : _openNetwork,
          icon: _working
              ? _panelSpinner(17)
              : const Icon(Icons.play_arrow_rounded),
          label: Text(_working ? '正在打开' : '播放网络地址'),
        ),
      ],
    );
  }

  Future<void> _perform(Future<void> Function() action) async {
    if (_working) return;
    final mode = _mode;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted && _mode == mode) _error = _friendlyPlaybackError(error);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _openNetwork() async {
    final url = _networkUrl.text.trim();
    if (_networkPlaybackAddress(url) == null) {
      setState(() => _error = '请输入完整的 http/https 视频地址');
      return;
    }
    await _perform(
      () => widget.onOpenNetwork(url, parseMediaHeaders(_networkHeaders.text)),
    );
  }
}

class _LinePanelBody extends StatefulWidget {
  const _LinePanelBody(this.panel);

  final PlaybackSourcePanel panel;

  @override
  State<_LinePanelBody> createState() => _LinePanelBodyState();
}

class _LinePanelBodyState extends State<_LinePanelBody> {
  bool _showPassive = false;

  Widget _buildCardRow(
    _PlaybackRows rows,
    List<PlaybackLine> items,
    int index,
  ) {
    final item = items[index];
    final isFirst = index == 0;
    final isLast = index == items.length - 1;
    final radius = BorderRadius.vertical(
      top: isFirst ? const Radius.circular(10) : Radius.zero,
      bottom: isLast ? const Radius.circular(10) : Radius.zero,
    );
    return Material(
      color: AppColors.theaterPanelHigh,
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          rows.tile(item, index: index),
          if (!isLast)
            const Divider(
              height: 1,
              indent: 12,
              endIndent: 12,
              color: AppColors.theaterBorder,
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final panel = widget.panel;
    final displayLines = panel.lines;
    final groups = groupPlaybackLinesForDiagnostics(
      displayLines,
      selectedLine: panel.selected,
    );
    final cards = [...groups.primary, ...groups.other];
    final rows = _PlaybackRows(
      cards,
      panel.selected,
      panel.failedRequests,
      order: context.getInheritedWidgetOfExactType<AnimeLineScope>()?.order,
      onSelected: panel.onSelected,
      onReportAd: panel.onReportAd,
    );
    final routeCount = rows.routeCount;
    final playableCount = rows.readyCount;
    final unresolvedCount = cards.length - routeCount;
    final sourceSummary = summarizePlaybackSourceDiagnostics(displayLines);
    final progress = panel.totalRules <= 0
        ? ''
        : '（${panel.completedRules}/${panel.totalRules}）';
    bool isPassiveInventoryPlaceholder(PlaybackLine line) {
      if (line.hasRouteUrl ||
          samePlaybackRoute(panel.selected, line) ||
          line.clientQuerySupported) {
        return false;
      }
      return inactivePlaybackSources.contains(line.diagnosticStatus);
    }

    final activeCards = <PlaybackLine>[];
    final passivePlaceholders = <PlaybackLine>[];
    for (final card in rows.items) {
      final group = isPassiveInventoryPlaceholder(card)
          ? passivePlaceholders
          : activeCards;
      group.add(card);
    }

    Widget group(List<PlaybackLine> items) => SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      sliver: rows.sliver(
        items,
        (_, index) => _buildCardRow(rows, items, index),
      ),
    );
    return AnimeProbePanel(
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (panel.scanning || displayLines.isNotEmpty) ...[
                    _PanelInlineStatus(
                      loading: panel.scanning,
                      playable: playableCount > 0,
                      text: panel.scanning
                          ? '正在查找线路$progress · 已找到 $routeCount 条'
                          : '共 $routeCount 条线路，$playableCount 条可以播放'
                                '${unresolvedCount > 0 ? ' · $unresolvedCount 项待解析或暂无线路' : ''}',
                    ),
                    if (unresolvedCount > 0 && panel.ruleCoverage == null) ...[
                      const SizedBox(height: 6),
                      Text(
                        '来源状态：共 ${sourceSummary.totalSources} 个来源，已检查 ${sourceSummary.queriedSources} 个',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.theaterMuted,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                  ],
                  if (displayLines.isEmpty && panel.scanning)
                    const Center(child: CircularProgressIndicator())
                  else if (displayLines.isEmpty)
                    const _PanelEmpty(
                      title: '当前没有可播放线路',
                      message: '也可重新查找，或播放本地视频、直链。',
                    ),
                ],
              ),
            ),
          ),
          if (activeCards.isNotEmpty) group(activeCards),
          if (passivePlaceholders.isNotEmpty) ...[
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                12,
                activeCards.isNotEmpty ? 10 : 0,
                12,
                0,
              ),
              sliver: SliverToBoxAdapter(
                child: Theme(
                  data: Theme.of(
                    context,
                  ).copyWith(dividerColor: Colors.transparent),
                  child: ExpansionTile(
                    tilePadding: const EdgeInsets.symmetric(horizontal: 8),
                    collapsedIconColor: AppColors.theaterMuted,
                    iconColor: AppColors.theaterMuted,
                    initiallyExpanded: _showPassive,
                    onExpansionChanged: (expanded) =>
                        setState(() => _showPassive = expanded),
                    title: Text(
                      '未查询 / 未启用来源（${passivePlaceholders.length}）',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppColors.theaterMuted,
                      ),
                    ),
                    children: const [],
                  ),
                ),
              ),
            ),
            if (_showPassive) group(passivePlaceholders),
          ],
          const SliverPadding(padding: EdgeInsets.only(bottom: 110)),
        ],
      ),
    );
  }
}

class _DanmakuPanel extends ConsumerStatefulWidget {
  const _DanmakuPanel({
    super.key,
    required this.subject,
    required this.episode,
    required this.onMatched,
    required this.comments,
    required this.onDelete,
    required this.onReload,
  });
  final AnimeSubject subject;
  final AnimeEpisode episode;
  final void Function(int, DanmakuTimeline) onMatched;
  final List<DanmakuComment> comments;
  final Future<void> Function(DanmakuComment comment) onDelete;
  final Future<void> Function() onReload;
  @override
  ConsumerState<_DanmakuPanel> createState() => _DanmakuPanelState();
}

class _DanmakuPanelState extends ConsumerState<_DanmakuPanel> {
  late final _keyword = TextEditingController(text: widget.subject.title);
  late final _number = TextEditingController(text: '${widget.episode.number}');
  List<ManualDanmakuCandidate> _candidates = const [];
  bool _matching = false;
  String? _matchMessage;
  String? _deletingId;

  @override
  void dispose() {
    _keyword.dispose();
    _number.dispose();
    super.dispose();
  }

  Future<void> _match([ManualDanmakuCandidate? choice]) async {
    if (_matching) return;
    final query = _keyword.text.trim();
    final number = int.tryParse(_number.text.trim());
    if (query.isEmpty || number == null || number <= 0) {
      setState(() => _matchMessage = '请填写作品名和有效集数');
      return;
    }
    final repo = ref.read(danmakuRepositoryProvider);
    final services = ref.read(animeControllerProvider).requireValue.services;
    setState(() {
      _matching = true;
      _matchMessage = null;
    });
    if (choice == null) {
      final results = await repo.searchManualCandidates(query, services);
      if (!mounted) return;
      setState(() {
        _matching = false;
        _candidates = results;
        if (results.isEmpty) _matchMessage = '未找到候选，请检查弹幕来源或更换关键词';
      });
      return;
    }
    final episode = widget.episode;
    final timeline = await repo.loadManualTimeline(
      subject: widget.subject,
      episode: episode,
      settings: services,
      keyword: choice.title,
      episodeNumber: number,
      bilibiliSeasonId: choice.seasonId,
    );
    if (!mounted) return;
    if (timeline.comments.isNotEmpty) widget.onMatched(episode.id, timeline);
    setState(() {
      _matching = false;
      _matchMessage = timeline.comments.isNotEmpty
          ? '已匹配第 $number 集，加载 ${timeline.comments.length} 条弹幕'
          : (timeline.sources.firstOrNull?.message ?? '本集未找到弹幕，已保留原时间线');
    });
  }

  bool _reloading = false;
  Future<void> _delete(DanmakuComment comment) async {
    if (_deletingId != null) return;
    setState(() => _deletingId = comment.id);
    try {
      await widget.onDelete(comment);
    } finally {
      if (mounted) setState(() => _deletingId = null);
    }
  }

  Future<void> _reload() async {
    if (_reloading) return;
    setState(() => _reloading = true);
    try {
      await widget.onReload();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('弹幕暂时无法刷新，请稍后重试')));
      }
    } finally {
      if (mounted) setState(() => _reloading = false);
    }
  }

  static const _matchStyle = TextStyle(
    color: AppColors.theaterInk,
    fontSize: 13,
  );

  InputDecoration _matchDecoration(String label, double horizontal) {
    const border = OutlineInputBorder(
      borderRadius: BorderRadius.all(Radius.circular(8)),
      borderSide: BorderSide(color: AppColors.theaterBorder),
    );
    return InputDecoration(
      labelText: label,
      isDense: true,
      filled: true,
      fillColor: AppColors.theaterBg.withValues(alpha: 0.65),
      contentPadding: EdgeInsets.symmetric(
        horizontal: horizontal,
        vertical: 10,
      ),
      border: border,
      enabledBorder: border,
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings =
        ref.watch(animeControllerProvider).value?.danmaku ??
        const DanmakuSettings();
    final mine = widget.comments
        .where((c) => c.provider == 'Zeluna' && c.isMine)
        .toList(growable: false);
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        DanmakuDisplayControls(
          settings: settings,
          theater: true,
          onChanged: ref.read(animeControllerProvider.notifier).updateDanmaku,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.comments.isEmpty
                      ? '本集暂无弹幕'
                      : '已加载 ${widget.comments.length} 条弹幕',
                  style: const TextStyle(
                    color: AppColors.theaterMuted,
                    fontSize: 11,
                  ),
                ),
              ),
              TextButton.icon(
                key: const ValueKey('reloadDanmaku'),
                onPressed: _reloading ? null : _reload,
                icon: _reloading
                    ? _panelSpinner(14)
                    : const Icon(Icons.refresh_rounded, size: 16),
                label: Text(
                  _reloading ? '刷新中' : '刷新',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: AppColors.theaterPanelHigh.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.theaterBorder),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.manage_search_rounded,
                        size: 16,
                        color: AppColors.theaterMuted,
                      ),
                      SizedBox(width: 6),
                      Text(
                        '手动匹配弹幕',
                        style: TextStyle(
                          color: AppColors.theaterInk,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _keyword,
                          enabled: !_matching,
                          style: _matchStyle,
                          decoration: _matchDecoration('作品关键词', 10),
                          onChanged: (_) => setState(() {
                            _candidates = const [];
                            _matchMessage = null;
                          }),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 64,
                        child: TextField(
                          controller: _number,
                          enabled: !_matching,
                          keyboardType: TextInputType.number,
                          textAlign: TextAlign.center,
                          style: _matchStyle,
                          decoration: _matchDecoration('集数', 8),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  FilledButton.tonalIcon(
                    onPressed: _matching ? null : () => _match(),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 36),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    icon: _matching
                        ? _panelSpinner(14)
                        : const Icon(Icons.search_rounded, size: 17),
                    label: Text(_matching ? '匹配中…' : '搜索匹配'),
                  ),
                  if (_matchMessage case final message?) ...[
                    const SizedBox(height: 8),
                    Text(
                      message,
                      style: const TextStyle(
                        color: AppColors.theaterMuted,
                        fontSize: 12,
                        height: 1.4,
                      ),
                    ),
                  ],
                  if (_candidates.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    for (final candidate in _candidates)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Material(
                          color: AppColors.theaterBg.withValues(alpha: 0.65),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                            side: const BorderSide(
                              color: AppColors.theaterBorder,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: _matching ? null : () => _match(candidate),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 9,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          candidate.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: AppColors.theaterInk,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          candidate.provider,
                                          style: const TextStyle(
                                            color: AppColors.theaterMuted,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: AppColors.theaterMuted,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (mine.isNotEmpty) ...[
          const _PanelSectionTitle('我的弹幕'),
          for (final comment in mine)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: _OwnedDanmakuRow(
                key: ValueKey('owned-danmaku-${comment.id}'),
                comment: comment,
                deleting: _deletingId == comment.id,
                onDelete: () => _delete(comment),
              ),
            ),
        ],
      ],
    );
  }
}

class _PanelSectionTitle extends StatelessWidget {
  const _PanelSectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
    child: Text(
      text,
      style: Theme.of(context).textTheme.labelLarge?.copyWith(
        color: AppColors.theaterMuted,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

class _OwnedDanmakuRow extends StatelessWidget {
  const _OwnedDanmakuRow({
    super.key,
    required this.comment,
    required this.deleting,
    required this.onDelete,
  });

  final DanmakuComment comment;
  final bool deleting;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final seconds = comment.time.inSeconds;
    final position =
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    comment.text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: AppColors.theaterInk,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '出现在 $position',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppColors.theaterMuted,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              width: 44,
              height: 44,
              child: deleting
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : IconButton(
                      tooltip: '删除这条弹幕',
                      onPressed: onDelete,
                      icon: const Icon(Icons.delete_outline_rounded, size: 20),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PanelEmpty extends StatelessWidget {
  const _PanelEmpty({required this.title, required this.message});

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return AppEmptyState(
      onTheater: true,
      compact: true,
      icon: Icons.inbox_outlined,
      title: title,
      message: message,
    );
  }
}

class _PanelInlineStatus extends StatelessWidget {
  const _PanelInlineStatus({
    required this.text,
    required this.loading,
    required this.playable,
  });
  final bool playable;

  final String text;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.theaterPanelHigh,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.theaterBorder),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            if (loading)
              _panelSpinner(16)
            else if (playable)
              const Icon(
                Icons.verified_rounded,
                size: 18,
                color: AppStatusColors.available,
              )
            else
              const Icon(
                Icons.info_outline_rounded,
                size: 18,
                color: AppColors.theaterMuted,
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: AppColors.theaterMuted),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Provider-supplied labels can contain URLs. Do not dump route fields in diagnostics.
class _RouteKey extends ValueKey<Object> {
  _RouteKey(PlaybackLine line) : super(playbackRouteKey(line));

  @override
  String toString() => '[Playback route]';
}

/// All layouts bind selection, retry state and actions to the rendered
/// request. Preserve the old public keys for unambiguous provider ids.
final class _PlaybackRows {
  _PlaybackRows(
    Iterable<PlaybackLine> lines,
    this.selected,
    this.failedRequests, {
    AnimePanelOrder? order,
    required this.onSelected,
    required this.onReportAd,
  }) {
    final seen = <String>{};
    final other = <PlaybackLine>[];
    // Keep the existing order within each group. A failed low-latency
    // request and a chapter page should never displace a playable option.
    for (final line in lines) {
      if (!seen.add(line.id)) _ambiguous.add(line.id);
      final media = line.hasRouteUrl && !line.isChapterResolution;
      if (media) routeCount++;
      if (media &&
          line.available &&
          !playbackRowNeedsCheck(line) &&
          !playbackRequestFailed(line, failedRequests)) {
        items.add(line);
      } else {
        other.add(line);
      }
    }
    readyCount = items.length;
    items.addAll(other);
    order?.stabilize(items, selected: selected);
  }

  final items = <PlaybackLine>[];
  int routeCount = 0;
  late final int readyCount;
  final PlaybackLine? selected;
  final Set<PlaybackRequestKey> failedRequests;
  final ValueChanged<PlaybackLine> onSelected;
  final ValueChanged<PlaybackLine>? onReportAd;
  final _ambiguous = <String>{};

  // A slot may be reused for another episode, URL or request headers while
  // the finger is down. Move the original gesture only with its exact request.
  Widget sliver(List<PlaybackLine> items, IndexedWidgetBuilder builder) {
    final indexByKey = <Key, int>{};
    final keys = <Key>[];
    for (final line in items) {
      final route = _RouteKey(line);
      final key = indexByKey.containsKey(route) ? UniqueKey() : route;
      indexByKey[key] = keys.length;
      keys.add(key);
    }
    return SliverList.builder(
      itemCount: items.length,
      findChildIndexCallback: (key) => indexByKey[key],
      itemBuilder: (context, index) =>
          KeyedSubtree(key: keys[index], child: builder(context, index)),
    );
  }

  Widget compactList({bool portrait = false}) => AnimeProbePanel(
    preview: portrait,
    child: CustomScrollView(
      primary: false,
      slivers: [
        SliverPadding(
          padding: portrait
              ? EdgeInsets.zero
              : const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          sliver: sliver(
            items,
            (_, index) => Column(
              children: [
                tile(
                  items[index],
                  index: index,
                  portrait: portrait,
                  compact: true,
                ),
                if (index + 1 < items.length)
                  const Divider(height: 1, color: AppColors.theaterBorder),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  PlaybackLineTile tile(
    PlaybackLine line, {
    required int index,
    bool portrait = false,
    bool compact = false,
  }) {
    final current = samePlaybackRoute(selected, line);
    return PlaybackLineTile(
      key: _ambiguous.contains(line.id)
          ? _RouteKey(line)
          : ValueKey(portrait ? 'portrait-route-${line.id}' : line.id),
      line: line,
      index: index,
      selected: current,
      compact: compact,
      runtimeFailed: playbackRequestFailed(line, failedRequests),
      onTap: _canSelectPlaybackLine(line) ? () => onSelected(line) : null,
      onReportAd: line.available && (!compact || current) && onReportAd != null
          ? () => onReportAd!(line)
          : null,
    );
  }
}

ThemeData _buildPlayerTheaterTheme(
  ThemeData theme, {
  double fontSizeFactor = 1.0,
  Color scaffoldBackgroundColor = AppColors.theaterBg,
}) {
  final darkBase = theme.brightness == Brightness.dark
      ? theme
      : AnimeTheme.dark(
          appearance: theme.colorScheme.primary == AppColors.lightPrimary
              ? const AppearanceSettings(darkMode: true)
              : AppearanceSettings(
                  darkMode: true,
                  accentMode: ThemeAccentMode.custom,
                  accentColorValue: theme.colorScheme.primary.toARGB32(),
                ),
        );
  final cinemaScheme = darkBase.colorScheme.copyWith(
    surface: AppColors.theaterBg,
    surfaceContainerLowest: AppColors.theaterBg,
    surfaceContainerLow: const Color(0xFF14171E),
    surfaceContainer: const Color(0xFF191D26),
    surfaceContainerHigh: const Color(0xFF212632),
    surfaceContainerHighest: const Color(0xFF2A303E),
    onSurface: AppColors.theaterInk,
    outlineVariant: AppColors.theaterBorder,
  );
  return darkBase.copyWith(
    scaffoldBackgroundColor: scaffoldBackgroundColor,
    colorScheme: cinemaScheme,
    textTheme: darkBase.textTheme.apply(
      bodyColor: AppColors.theaterInk,
      displayColor: AppColors.theaterInk,
      fontSizeFactor: fontSizeFactor,
    ),
  );
}

class _PlayerDrawerTransitionScope extends InheritedWidget {
  const _PlayerDrawerTransitionScope({
    required this.animation,
    required super.child,
  });

  final Animation<double> animation;

  static Animation<double>? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_PlayerDrawerTransitionScope>()
      ?.animation;

  @override
  bool updateShouldNotify(_PlayerDrawerTransitionScope oldWidget) =>
      animation != oldWidget.animation;
}

class _PlayerFunctionPage extends StatelessWidget {
  const _PlayerFunctionPage({
    super.key,
    required this.title,
    required this.child,
    required this.onClose,
  });

  final String title;
  final Widget child;
  final VoidCallback onClose;

  static final Animatable<Offset> _sheetSlideTween = Tween<Offset>(
    begin: const Offset(0.12, 0),
    end: Offset.zero,
  );

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final sheetWidth = playerFunctionPanelWidthForSize(size);
    final panelTheme = _buildPlayerTheaterTheme(
      Theme.of(context),
      fontSizeFactor: 0.90,
      scaffoldBackgroundColor: Colors.transparent,
    );
    final transition = _PlayerDrawerTransitionScope.maybeOf(context);
    final Widget sheet = Material(
      color: AppColors.theaterBg.withValues(alpha: 0.95),
      elevation: 0,
      shape: const Border(left: BorderSide(color: AppColors.theaterBorder)),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: panelTheme,
        child: SizedBox(
          width: sheetWidth,
          height: size.height,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title.isNotEmpty)
                DecoratedBox(
                  decoration: const BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: AppColors.theaterBorder,
                        width: 0.75,
                      ),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            style: panelTheme.textTheme.titleMedium?.copyWith(
                              color: AppColors.theaterInk,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: onClose,
                          constraints: const BoxConstraints.tightFor(
                            width: 36,
                            height: 36,
                          ),
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.close_rounded,
                            size: 20,
                            color: AppColors.theaterInk,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(child: child),
            ],
          ),
        ),
      ),
    );
    return PlayerPanelDismissLayer(
      onDismiss: onClose,
      panel: Align(
        alignment: Alignment.centerRight,
        child: transition == null
            ? sheet
            : SlideTransition(
                position: _sheetSlideTween.animate(transition),
                child: sheet,
              ),
      ),
    );
  }
}

@visibleForTesting
double playerFunctionPanelWidthForSize(Size size) {
  if (size.height >= size.width) return size.width;
  final minimum = math.min(220.0, size.width);
  final maximum = math.min(520.0, size.width);
  return (size.width * 0.30).clamp(minimum, maximum).toDouble();
}

@visibleForTesting
class PlayerPanelDismissLayer extends StatelessWidget {
  const PlayerPanelDismissLayer({
    super.key,
    required this.panel,
    required this.onDismiss,
  });

  final Widget panel;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final transition = _PlayerDrawerTransitionScope.maybeOf(context);
    final barrier = Semantics(
      button: true,
      label: '点击播放器区域关闭侧边面板',
      child: GestureDetector(
        key: const ValueKey('playerPanelDismissBarrier'),
        behavior: HitTestBehavior.opaque,
        onTap: onDismiss,
        child: transition == null
            ? const SizedBox.expand()
            : FadeTransition(
                opacity: transition,
                child: ColoredBox(color: Colors.black.withValues(alpha: 0.24)),
              ),
      ),
    );
    final animatedPanel = transition == null
        ? panel
        : FadeTransition(
            opacity: transition,
            // Sliders attach their value overlays on the first frame. Keep
            // their semantic parents attached even while opacity is zero.
            alwaysIncludeSemantics: true,
            child: panel,
          );
    final stack = Stack(
      fit: StackFit.expand,
      children: [barrier, animatedPanel],
    );
    if (transition == null) return stack;
    return AnimatedBuilder(
      animation: transition,
      builder: (context, child) => IgnorePointer(
        ignoring: transition.status == AnimationStatus.reverse,
        child: child,
      ),
      child: stack,
    );
  }
}
