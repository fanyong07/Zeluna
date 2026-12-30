part of 'catalog_page.dart';

// The sidebar, home queue and history page share the same navigation intent.
// Each tap has its own token, including an A → B → A sequence.
final _resumeGate = NotifierProvider<_ResumeGate, _ResumeIntent?>(
  _ResumeGate.new,
);
typedef _ResumeIntent = ({int account, LibraryEntry? entry, Object token});

class _ResumeGate extends Notifier<_ResumeIntent?> {
  @override
  _ResumeIntent? build() => null;

  Object? begin(int account, [LibraryEntry? entry]) {
    // A newer position in the same episode replaces the displayed record.
    // Only deduplicate a second tap on the still-pending record.
    if (entry != null &&
        state?.account == account &&
        identical(state?.entry, entry)) {
      return null;
    }
    final token = Object();
    state = (account: account, entry: entry, token: token);
    return token;
  }

  bool finish(Object token) {
    if (!ref.mounted || state?.token != token) return false;
    cancel();
    return true;
  }

  void cancel() => state = null;
}

Map<AnimeEpisode, MediaDownloadTask> _downloadedEpisodes(
  AnimeSubject subject,
  List<MediaDownloadTask>? tasks,
) => {
  for (final task in tasks ?? const <MediaDownloadTask>[])
    if (task.isPlayable && sameSubjectIdentity(task.subject, subject))
      task.episode: task,
};

AnimeEpisode? _savedOfflineEpisode(
  LibraryEntry? entry,
  Map<AnimeEpisode, MediaDownloadTask> downloads,
) {
  if (entry == null || entry.episode == null) return null;
  final file = downloads.keys.where(entry.matchesEpisode).singleOrNull;
  if (file != null) return file;
  final saved = entry.episode!;
  final subject = entry.subject;
  if (saved.id < 0 && subject.source == 'bangumi') return null;
  // Some earlier builds saved the bare offline index on first frame. A real
  // provider can reuse the same integer, so require the entire placeholder
  // shape, including the default number-derived identity after a restart.
  if (saved.subjectId == subject.id &&
      saved.id == subject.id * 1000 + saved.number &&
      saved.seasonNumber == null &&
      saved.seasonEpisodeNumber == null &&
      saved.title.isEmpty &&
      saved.duration.isEmpty &&
      saved.description.isEmpty &&
      saved.airdate == null &&
      saved.thumbnailUrl == null &&
      saved.legacyId == null &&
      saved.identityKey(subjectKey: subject.identityKey) ==
          stableEpisodeKey(
            subjectKey: subject.identityKey,
            normalizedNumber: saved.number,
          )) {
    return null;
  }
  return saved;
}

// Being visible at completion is not enough: an indexed shell can leave and
// revisit this same page without disposing it. Stop waiting on first departure.
Future<AnimeDetailBundle?> _whileOnPage(
  BuildContext context,
  Future<AnimeDetailBundle> request,
) async {
  final routes = GoRouter.maybeOf(context)?.routeInformationProvider;
  final cover = ModalRoute.of(context)?.secondaryAnimation;
  final left = Completer<AnimeDetailBundle?>();
  void cancel() {
    if (!left.isCompleted) left.complete();
  }

  void covered(AnimationStatus status) {
    if (status == AnimationStatus.forward) cancel();
  }

  routes?.addListener(cancel);
  cover?.addStatusListener(covered);
  try {
    return await Future.any([request, left.future]);
  } finally {
    routes?.removeListener(cancel);
    cover?.removeStatusListener(covered);
  }
}

// Bind both the gesture recognizer and the callback to the row that was
// displayed. A recycled list slot must not adopt a press from its predecessor.
({Key key, VoidCallback play, VoidCallback details}) historyPlaybackAction(
  BuildContext context,
  LibraryEntry entry,
) {
  final ref = ProviderScope.containerOf(context, listen: false);
  final owner = ref.read(animeControllerProvider.notifier);
  final account = owner.accountContextVersion;
  bool current() =>
      context.mounted &&
      owner.isAccountViewCurrent &&
      owner.isAccountContextCurrent(account) &&
      owner.canAccessSubject(entry.subject) &&
      identical(ref.read(animeControllerProvider.notifier), owner) &&
      (ref.read(animeControllerProvider).value?.history.contains(entry) ??
          false);
  return (
    key: ValueKey((owner, account, entry)),
    play: () => _playHistoryEntry(context, entry, owner, current),
    details: () {
      if (current()) context.openDetail(entry.subject);
    },
  );
}

Future<void> _playHistoryEntry(
  BuildContext context,
  LibraryEntry entry,
  AnimeController owner,
  bool Function() current,
) async {
  if (!current()) return;
  final ref = ProviderScope.containerOf(context, listen: false);
  final gate = ref.read(_resumeGate.notifier);
  final token = gate.begin(owner.accountContextVersion, entry);
  if (token == null) return;
  final bool latest;
  var subject = entry.subject;
  var episode = entry.episode;
  var episodes = <AnimeEpisode>[];
  var confirmed = false;
  try {
    final detail = await _whileOnPage(context, owner.detail(subject));
    if (detail == null) return;
    if (!sameSubjectIdentity(detail.subject, subject)) {
      throw const CatalogDetailFormatException();
    }
    subject = detail.subject.copyWith(
      animation: mergedAnimation(detail.subject, subject),
    );
    // An offline index cannot supersede an exact, saved episode.
    if (detail is! CatalogOfflineDetail) {
      episodes = detail.episodes;
      episode = episodeToStart(episodes, entry);
      confirmed = detail is! ProvisionalCatalogDetail;
    }
  } on AccountException {
    return;
  } on RestrictedContentException {
    return;
  } on FormatException {
    episode = null;
  } on Exception {
    // An offline saved identity can still be played by itself.
  } finally {
    latest = gate.finish(token);
  }
  if (!context.mounted ||
      !latest ||
      !current() ||
      !owner.canAccessSubject(subject) ||
      ModalRoute.isCurrentOf(context) == false ||
      !TickerMode.valuesOf(context).enabled) {
    return;
  }
  final downloads = !confirmed && episode != null
      ? _downloadedEpisodes(
          subject,
          ref.read(animeControllerProvider).value?.offlineTasks,
        )
      : const <AnimeEpisode, MediaDownloadTask>{};
  if (!confirmed && episode != null) {
    episode = _savedOfflineEpisode(entry, downloads);
  }
  if (episode == null || (episode.id < 0 && subject.source == 'bangumi')) {
    _showToast(context, '上次观看的集数暂未找到，请手动选集');
    context.openDetail(subject);
    return;
  }
  final local = downloads[episode];
  if (local != null && !owner.canAccessSubject(local.subject)) return;
  context.push(
    '/player',
    extra: PlaySessionRequest(
      subject: local?.subject ?? subject,
      episodes: episodes.isEmpty ? [episode] : episodes,
      episode: episode,
      inventoryScope: owner.playbackInventoryScope,
      offlineOnly: local != null,
      initialLine: confirmed
          ? owner.prefetchedLineForHistory(subject, episode)
          : local?.localPlaybackLine,
      resumePosition: entry.resumePositionFor(episode),
    ),
  );
}

String _resumeCaption(
  LibraryEntry entry, {
  bool compact = false,
  bool sidebar = false,
}) {
  final episode = entry.episode;
  final season = episode?.seasonNumber;
  final title = episode == null
      ? entry.note.trim()
      : '${season != null && season > 0 ? "第$season季" : ""}第${episode.displayNumber}集';
  return [
    if (title.isNotEmpty && title != entry.subject.title) title,
    if (!sidebar &&
        entry.positionSeconds > 0 &&
        !title.contains(entry.positionLabel))
      entry.positionLabel,
    if (!compact && episode != null && episode.title.trim().isNotEmpty)
      episode.title,
  ].join(' · ');
}

class _ResumeIcon extends ConsumerWidget {
  const _ResumeIcon(this.entry, {this.overlay = false});
  final LibraryEntry entry;
  final bool overlay;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy = ref.watch(
      _resumeGate.select((pending) => identical(pending?.entry, entry)),
    );
    if (busy) {
      return const SizedBox.square(
        dimension: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    if (!overlay) {
      return Icon(
        Icons.play_circle_fill_rounded,
        color: Theme.of(context).colorScheme.primary,
        size: 21,
      );
    }
    return const DecoratedBox(
      decoration: BoxDecoration(shape: BoxShape.circle, color: Colors.black54),
      child: Padding(
        padding: EdgeInsets.all(3),
        child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 18),
      ),
    );
  }
}

class _HistoryDetailButton extends StatelessWidget {
  const _HistoryDetailButton({required this.onPressed});
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '作品详情与选集',
    visualDensity: VisualDensity.compact,
    icon: const Icon(Icons.info_outline_rounded, size: 18),
    onPressed: onPressed,
  );
}

class _ResumeTile extends StatelessWidget {
  const _ResumeTile({required this.entry, this.showDetail = false});
  final bool showDetail;
  final LibraryEntry entry;

  @override
  Widget build(BuildContext context) {
    final subject = entry.subject;
    final scheme = Theme.of(context).colorScheme;
    final progress = entry.playbackProgress;
    final action = historyPlaybackAction(context, entry);
    return Tooltip(
      message: '继续播放 ${subject.title}',
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(11),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: action.key,
          onTap: action.play,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(5),
                  child: SizedBox(
                    width: 32,
                    height: 48,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        PosterArt(
                          animeKey: animeArtworkKey(subject),
                          coverUrl: subject.coverUrl,
                          fallbackCoverUrl: subject.bannerUrl,
                          title: subject.title,
                        ),
                        if (showDetail)
                          Center(child: _ResumeIcon(entry, overlay: true)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        subject.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        _resumeCaption(
                          entry,
                          compact: true,
                          sidebar: !showDetail,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      if (progress != null) ...[
                        const SizedBox(height: 4),
                        LinearProgressIndicator(value: progress, minHeight: 3),
                      ] else if (!showDetail)
                        Text(
                          '继续播放',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(color: scheme.primary),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                if (showDetail)
                  _HistoryDetailButton(onPressed: action.details)
                else
                  _ResumeIcon(entry),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
