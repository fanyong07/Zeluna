import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import '../data/episode_schedule_provider.dart';
import '../data/media_download_task.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import 'download_network_guard.dart';

Future<void> showBatchDownloadSheet(
  BuildContext context,
  WidgetRef ref, {
  required AnimeDetailBundle bundle,
  LibraryEntry? historyEntry,
}) async {
  final account = ref
      .read(animeControllerProvider.notifier)
      .accountContextVersion;
  final count = await showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) =>
        _BatchSheet(bundle: bundle, history: historyEntry, account: account),
  );
  if (count != null && context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已加入 $count 集到下载队列')));
  }
}

class _BatchSheet extends ConsumerStatefulWidget {
  const _BatchSheet({
    required this.bundle,
    required this.history,
    required this.account,
  });
  final AnimeDetailBundle bundle;
  final LibraryEntry? history;
  final int account;
  @override
  ConsumerState<_BatchSheet> createState() => _BatchSheetState();
}

class _BatchSheetState extends ConsumerState<_BatchSheet> {
  late final episodes = widget.bundle.episodes.where(isMainEpisode).toList();
  final selected = <String>{};
  bool busy = false;

  String episodeKey(AnimeEpisode episode) =>
      episode.scopedKey(subjectKey: widget.bundle.subject.identityKey);

  Map<String, String> blocked(List<MediaDownloadTask> tasks) => {
    for (final task in tasks)
      if (sameSubjectIdentity(task.subject, widget.bundle.subject) &&
          (task.isActive || task.hasLocalDownload))
        episodeKey(task.episode): task.isActive
            ? '下载中'
            : task.verificationPending
            ? '待校验'
            : '已缓存',
  };

  Future<void> submit(List<AnimeEpisode> picked) async {
    final controller = ref.read(animeControllerProvider.notifier);
    setState(() => busy = true);
    var count = 0;
    try {
      final permit = await confirmDownloadNetwork(context, ref);
      if (permit == null || !mounted) return;
      if (!controller.isAccountContextCurrent(widget.account)) return;
      count = await controller.queueOfflineBatch(
        widget.bundle.subject,
        picked,
        expectedAccountContextVersion: widget.account,
        allowMobile: permit == DownloadPermit.mobileOnce,
      );
      if (!controller.isAccountContextCurrent(widget.account)) return;
      if (mounted) Navigator.pop(context, count);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已加入 $count 集，未完成的集数可重试')));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(
      animeControllerProvider.select(
        (state) => state.requireValue.offlineTasks,
      ),
    );
    final labels = blocked(tasks);
    final schedule = ref.watch(
      episodeScheduleProvider((widget.bundle.subject, widget.bundle.episodes)),
    );
    final available = episodes.where((e) => !labels.containsKey(episodeKey(e)));
    final picked = available
        .where((e) => selected.contains(episodeKey(e)))
        .toList();
    void select(Iterable<AnimeEpisode> items) => setState(() {
      selected
        ..clear()
        ..addAll(items.map(episodeKey));
    });
    final scheme = Theme.of(context).colorScheme;
    return FractionallySizedBox(
      heightFactor: .82,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '批量缓存',
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ),
                      Text(
                        '共 ${episodes.length} 集正片',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    widget.bundle.subject.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      FilledButton.tonal(
                        key: const ValueKey('batchDownloadRemainingUnwatched'),
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                        ),
                        onPressed: busy
                            ? null
                            : () => select(
                                available.where(
                                  (e) =>
                                      widget.history?.hasWatchedEpisode(e) !=
                                      true,
                                ),
                              ),
                        child: const Text('缓存剩余未看'),
                      ),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                        ),
                        onPressed: busy ? null : () => select(available),
                        child: const Text('全选未缓存'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                        ),
                        onPressed: busy ? null : () => select(const []),
                        child: const Text('清空选择'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                itemCount: episodes.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (_, index) {
                  final e = episodes[index];
                  final key = episodeKey(e);
                  final label = labels[key];
                  final release = schedule[e];
                  final watched = widget.history?.hasWatchedEpisode(e) == true;
                  final statusText = label ?? (watched ? '已看' : '未缓存');
                  final isSelected = label == null && selected.contains(key);
                  final statusColor = switch (label) {
                    '已缓存' => const Color(0xFF2E9B63),
                    '下载中' => scheme.primary,
                    _ => scheme.onSurfaceVariant,
                  };
                  return Material(
                    color: isSelected
                        ? scheme.primaryContainer.withValues(alpha: 0.42)
                        : scheme.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(
                        color: isSelected
                            ? scheme.primary.withValues(alpha: 0.55)
                            : scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: CheckboxListTile(
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      subtitle: release == null ? null : Text(release.label),
                      title: Text(
                        e.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: label != null
                              ? scheme.onSurfaceVariant
                              : scheme.onSurface,
                        ),
                      ),
                      secondary: DecoratedBox(
                        decoration: BoxDecoration(
                          color: statusColor.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          child: Text(
                            statusText,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: statusColor,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                      ),
                      value: isSelected,
                      onChanged: busy || label != null
                          ? null
                          : (value) => setState(() {
                              if (value!) {
                                selected.add(key);
                              } else {
                                selected.remove(key);
                              }
                            }),
                    ),
                  );
                },
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 14),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '已选 ${picked.length} 集',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  FilledButton(
                    key: const ValueKey('batchDownloadConfirm'),
                    onPressed: busy || picked.isEmpty
                        ? null
                        : () => submit(picked),
                    child: Text(busy ? '加入中…' : '开始缓存'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
