part of 'profile_page.dart';

// Progress updates replace a task often. Keep sorting and layout dependent on
// the work, episode and status only. Actions always read the live task.
typedef _DownloadSlot = ({
  int index,
  String id,
  AnimeSubject subject,
  AnimeEpisode episode,
  String statusLabel,
});

class _DownloadIndex {
  _DownloadIndex(this.slots);
  final List<_DownloadSlot> slots;

  @override
  bool operator ==(Object other) =>
      other is _DownloadIndex && listEquals(slots, other.slots);

  @override
  int get hashCode => Object.hashAll(slots);
}

final _downloadIndex = Provider.autoDispose((ref) {
  final tasks =
      ref.watch(animeControllerProvider.select((s) => s.value?.offlineTasks)) ??
      const <MediaDownloadTask>[];
  return _DownloadIndex([
    for (final (index, task) in tasks.indexed)
      (
        index: index,
        id: task.id,
        subject: task.subject,
        episode: task.episode,
        statusLabel: task.statusLabel,
      ),
  ]);
});

MediaDownloadTask? _liveDownload(AnimeState state, _DownloadSlot slot) {
  final task = state.offlineTasks.elementAtOrNull(slot.index);
  return task?.id == slot.id ? task : null;
}

// Keep first appearance order for works, even when names or numeric IDs collide.
final _downloadWorks = Provider.autoDispose((ref) {
  final works = <String, _DownloadWork>{};
  for (final task in ref.watch(_downloadIndex).slots) {
    final key = task.subject.identityKey;
    (works[key] ??= _DownloadWork(key)).tasks.add(task);
  }
  return works;
});

class _DownloadWork {
  _DownloadWork(this.key);
  final String key;
  final tasks = <_DownloadSlot>[];

  AnimeSubject get subject => tasks.first.subject;
  bool get multiple => tasks.length > 1;

  late final ordered = [...tasks]
    ..sort((a, b) {
      final left = a.episode;
      final right = b.episode;
      final bySeason = (left.seasonNumber ?? 0).compareTo(
        right.seasonNumber ?? 0,
      );
      if (bySeason != 0) return bySeason;
      final byNumber = left.displayNumber.compareTo(right.displayNumber);
      if (byNumber != 0) return byNumber;
      return a.id.compareTo(b.id);
    });

  String get summary {
    if (!multiple) {
      final task = tasks.single;
      return '${_episodeLabel(task.episode)} · ${task.statusLabel}';
    }
    final counts = <String, int>{};
    for (final task in tasks) {
      final status = task.statusLabel;
      counts[status] = (counts[status] ?? 0) + 1;
    }
    if (counts.length == 1) {
      return '${tasks.length} 集 · ${counts.keys.single}';
    }
    return [
      '共 ${tasks.length} 集',
      for (final key in {'正在下载', '待校验', '下载失败', ...counts.keys})
        if (counts[key] case final n?) '$n 集$key',
    ].join(' · ');
  }
}

String _episodeLabel(AnimeEpisode ep) {
  final season = ep.seasonNumber;
  return season != null && season > 0
      ? '第$season季 · ${ep.displayTitle}'
      : ep.displayTitle;
}

class _DownloadStrip extends ConsumerWidget {
  const _DownloadStrip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final works = ref.watch(_downloadWorks);
    final windows = AppLayout.isWindows(context);
    final previews = [
      for (final work in works.values.take(2))
        _WorkHeader(
          key: ValueKey(work.key),
          work: work,
          onTap: () => context.push('/profile/offline', extra: work.key),
        ),
    ];
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          inlineActionMinWidth: 280,
          title: '本地下载',
          action: TextButton.icon(
            iconAlignment: IconAlignment.end,
            icon: const Icon(Icons.chevron_right_rounded, size: 18),
            onPressed: () => context.push('/profile/offline'),
            label: Text(windows ? '全部下载' : '全部下载 (${works.length} 部)'),
          ),
        ),
        if (windows)
          LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 740;
              final cards = [
                for (final preview in previews)
                  AppPanel(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 4,
                    ),
                    child: preview,
                  ),
              ];
              if (!wide) return Column(spacing: 10, children: cards);
              return Row(
                spacing: 14,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final card in cards) Expanded(child: card),
                  if (cards.length == 1) const Spacer(),
                ],
              );
            },
          )
        else
          ...previews,
      ],
    );
    return windows ? content : AppPanel(child: content);
  }
}

class _WorkArt extends StatelessWidget {
  const _WorkArt(this.subject);
  final AnimeSubject subject;

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: narrow ? 72 : 104,
        height: narrow ? 48 : 62,
        child:
            (subject.bannerUrl?.trim().isEmpty ?? true) &&
                (subject.coverUrl?.trim().isEmpty ?? true)
            ? ColoredBox(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Icon(Icons.movie_outlined, color: context.inkMuted),
              )
            : PosterArt(
                coverUrl: subject.bannerUrl,
                fallbackCoverUrl: subject.coverUrl,
                title: '',
              ),
      ),
    );
  }
}

class _WorkHeader extends ConsumerWidget {
  const _WorkHeader({
    super.key,
    required this.work,
    required this.onTap,
    this.expanded,
  });

  final _DownloadWork work;
  final VoidCallback onTap;
  // Null opens this work in download management from the profile preview.
  final bool? expanded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = Theme.of(context).textTheme;
    final preview = expanded == null;
    final action = preview
        ? '查看下载任务'
        : expanded!
        ? '收起分集'
        : '展开分集';
    final slot = work.tasks.singleOrNull;
    final single = slot == null
        ? null
        : ref.watch(
            animeControllerProvider.select(
              (state) => state.value == null
                  ? null
                  : _liveDownload(state.value!, slot),
            ),
          );
    return Semantics(
      button: true,
      expanded: expanded,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: preview
                ? const EdgeInsets.symmetric(vertical: 8)
                : const EdgeInsets.all(14),
            child: Row(
              children: [
                _WorkArt(work.subject),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        work.subject.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        work.summary,
                        style: text.bodySmall?.copyWith(
                          color: context.inkMuted,
                        ),
                      ),
                      if (single != null && single.isActive) ...[
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: single.progress,
                          minHeight: 3,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (preview && single != null && single.hasLocalDownload)
                  _DownloadPlayButton(task: single)
                else
                  Tooltip(
                    message: action,
                    child: Icon(
                      preview
                          ? Icons.chevron_right_rounded
                          : expanded!
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      color: context.inkMuted,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DownloadLibrary extends ConsumerStatefulWidget {
  const _DownloadLibrary({
    required super.key,
    this.initialWorkKey,
    this.networkSwitch,
  });
  final Widget? networkSwitch;
  final String? initialWorkKey;

  @override
  ConsumerState<_DownloadLibrary> createState() => _DownloadLibraryState();
}

class _DownloadLibraryState extends ConsumerState<_DownloadLibrary> {
  late final _open = <String>{?widget.initialWorkKey};

  @override
  Widget build(BuildContext context) {
    final works = ref.watch(_downloadWorks);
    final focus = works[widget.initialWorkKey];
    final rows = <({_DownloadWork work, _DownloadSlot? task})>[];
    for (final work in [?focus, ...works.values.where((w) => w != focus)]) {
      if (!work.multiple) {
        rows.add((work: work, task: work.tasks.single));
        continue;
      }
      rows.add((work: work, task: null));
      if (_open.contains(work.key)) {
        for (final task in work.ordered) {
          rows.add((work: work, task: task));
        }
      }
    }
    final n = works.values.fold(0, (n, w) => n + w.tasks.length);
    return CustomScrollView(
      slivers: [
        if (!kIsWeb) const SliverToBoxAdapter(child: _DownloadLocationPanel()),
        if (widget.networkSwitch case final value?)
          SliverToBoxAdapter(child: value),
        if (works.isEmpty)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyState(
              icon: Icons.inbox_outlined,
              compact: true,
              title: '还没有下载任务',
              message: '在详情页点击下载后，任务会显示在这里。',
            ),
          )
        else ...[
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SectionTitle(
                  title: '全部下载',
                  subtitle: '${works.length} 部作品 · $n 个任务',
                ),
                const SizedBox(height: 10),
                const _DownloadStoragePanel(),
              ],
            ),
          ),
          SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final (:work, :task) = rows[index];
              final nested = task != null && work.multiple;
              final last =
                  index + 1 == rows.length || rows[index + 1].work != work;
              final corner = Radius.circular(AppRadius.lg);
              final radius = BorderRadius.vertical(
                top: nested ? Radius.zero : corner,
                bottom: last ? corner : Radius.zero,
              );
              final theme = Theme.of(context);
              return Padding(
                key: ValueKey((work.key, task?.id)),
                padding: EdgeInsets.only(top: nested ? 0 : 10),
                child: Material(
                  color: theme.colorScheme.surfaceContainer,
                  borderRadius: radius,
                  clipBehavior: Clip.antiAlias,
                  child: task == null
                      ? _WorkHeader(
                          work: work,
                          expanded: _open.contains(work.key),
                          onTap: () => setState(() {
                            if (!_open.remove(work.key)) _open.add(work.key);
                          }),
                        )
                      : _watchField(
                          (state) => _liveDownload(state, task),
                          (live) =>
                              _DownloadTaskCard(task: live, nested: nested),
                        ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

class _DownloadTaskCard extends StatelessWidget {
  const _DownloadTaskCard({required this.task, required this.nested});
  final MediaDownloadTask task;
  final bool nested;

  @override
  Widget build(BuildContext context) {
    final statusColor = switch (task.status) {
      MediaDownloadTaskStatus.completed when task.verificationPending =>
        AppStatusColors.probing,
      MediaDownloadTaskStatus.completed => AppStatusColors.available,
      MediaDownloadTaskStatus.failed ||
      MediaDownloadTaskStatus.corrupt ||
      MediaDownloadTaskStatus.missing => AppStatusColors.failed,
      MediaDownloadTaskStatus.cancelled => context.inkMuted,
      MediaDownloadTaskStatus.paused => AppStatusColors.probing,
      _ => Theme.of(context).colorScheme.primary,
    };
    final theme = Theme.of(context);
    final actions = _DownloadTaskActions(task: task);
    final path = task.hasLocalDownload
        ? task.localPath
        : task.temporaryPath ?? task.localPath;
    final caption = [
      if (task.providerName?.trim().isNotEmpty == true) task.providerName!,
      _downloadSizeText(task),
      if (task.verificationPending && task.hasLocalDownload)
        '点击播放可优先校验'
      else if (task.message.trim().isNotEmpty)
        task.message.trim(),
    ].join(' · ');
    final episode = _episodeLabel(task.episode);
    final title = nested ? episode : '${task.subject.title} · $episode';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: LayoutBuilder(
        builder: (context, box) {
          final narrow =
              box.maxWidth < 490 ||
              MediaQuery.textScalerOf(context).scale(14) > 20;
          final label = Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          );
          final status = Text(
            task.statusLabel,
            style: theme.textTheme.labelMedium?.copyWith(
              color: statusColor,
              fontWeight: FontWeight.w700,
            ),
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (nested)
                Divider(height: 1, color: theme.colorScheme.outlineVariant),
              Padding(
                padding: EdgeInsets.symmetric(vertical: narrow ? 10 : 12),
                child: Row(
                  children: [
                    if (nested && !narrow && box.maxWidth >= 680)
                      const SizedBox(width: 116),
                    if (!nested) ...[
                      _WorkArt(task.subject),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (narrow)
                            label
                          else
                            Row(
                              children: [
                                Expanded(child: label),
                                const SizedBox(width: 12),
                                status,
                              ],
                            ),
                          const SizedBox(height: 4),
                          Text(
                            caption,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: context.inkMuted,
                            ),
                          ),
                          if (path != null && path.isNotEmpty)
                            _TaskPath(
                              path: path,
                              temporary: path == task.temporaryPath,
                            ),
                          if (task.isActive ||
                              task.status == MediaDownloadTaskStatus.paused &&
                                  task.progress != null) ...[
                            const SizedBox(height: 7),
                            LinearProgressIndicator(
                              value: task.progress,
                              minHeight: 4,
                              borderRadius: BorderRadius.circular(4),
                              backgroundColor: theme.colorScheme.outlineVariant,
                              color: statusColor,
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (!narrow) ...[const SizedBox(width: 16), actions],
                  ],
                ),
              ),
              if (narrow)
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [status, actions],
                ),
            ],
          );
        },
      ),
    );
  }
}

class _DownloadTaskActions extends ConsumerWidget {
  const _DownloadTaskActions({required this.task});

  final MediaDownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final account = PageAccount(ref);
    final controller = account.controller;

    // Progress replaces the row but keeps its creation time. Re-adding the
    // episode creates a new task, even when its stable ID is unchanged.
    bool current() =>
        account.current?.offlineTasks.any(
          (live) =>
              identical(live, task) ||
              (live.id == task.id &&
                  identical(live.createdAt, task.createdAt) &&
                  live.isActive &&
                  task.isActive),
        ) ==
        true;

    Future<void> run(
      Future<void> Function(String) action, {
      Future<bool> Function()? confirm,
    }) async {
      if (!current()) return;
      if (confirm != null && (!await confirm() || !current())) return;
      try {
        await action(task.id);
      } catch (_) {
        if (context.mounted && account.current != null) {
          _showToast(context, '操作未完成，请检查下载状态后重试');
        }
      }
    }

    return Wrap(
      alignment: WrapAlignment.end,
      children: [
        if (task.hasLocalDownload) _DownloadPlayButton(task: task),
        if (task.isActive)
          IconButton(
            tooltip: '暂停',
            onPressed: () => run(controller.pauseDownload),
            icon: const Icon(Icons.pause_rounded),
          ),
        if (!task.isActive && task.status != MediaDownloadTaskStatus.completed)
          IconButton(
            tooltip: task.downloadedBytes > 0 ? '继续下载' : '重新下载',
            onPressed: () => run((id) async {
              final permit = await confirmDownloadNetwork(context, ref);
              if (permit == null || !context.mounted || !current()) return;
              await controller.resumeDownload(
                id,
                allowMobile: permit == DownloadPermit.mobileOnce,
              );
            }),
            icon: const Icon(Icons.refresh_rounded),
          ),
        if (task.isActive || task.status == MediaDownloadTaskStatus.paused)
          IconButton(
            tooltip: '取消下载',
            onPressed: () => run(controller.cancelDownload),
            icon: const Icon(Icons.close_rounded),
          ),
        IconButton(
          tooltip: task.hasLocalDownload ? '删除下载文件' : '移除任务',
          onPressed: () => run(
            controller.removeDownload,
            confirm: () => _confirmRemoveDownload(context, task),
          ),
          icon: const Icon(Icons.delete_outline_rounded),
        ),
      ],
    );
  }
}
