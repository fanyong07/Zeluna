import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, listEquals, mapEquals;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../accounts/local_account_repository.dart' show AccountException;
import '../app/async_anime_gate.dart';
import '../catalog/catalog_page.dart';
import '../data/anime_controller.dart';
import '../data/download_locations.dart';
import '../downloads/download_network_guard.dart';
import '../data/media_download_task.dart';
import '../domain/anime_models.dart';
import '../downloads/download_controller.dart';
import '../library/following_update_tracker.dart';
import '../settings/settings_page.dart' show SettingsLinks;
import '../shared_ui/app_chrome.dart';
import '../shared_ui/page_account.dart';
import '../shared_ui/app_interactions.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/settings_navigation.dart';
import '../shared_ui/poster_card.dart';
import '../shared_ui/poster_image_provider.dart'
    show animeCoverUsage, clearAnimeCovers;
import '../shared_ui/settings_ui.dart';
import '../shared_ui/danmaku_display_controls.dart';
import '../sync/sync_controller.dart';
import '../theme/accent_color_picker.dart';
import '../theme/theme_ripple_transition.dart';
import '../updates/app_update_card.dart';

part 'profile_downloads.dart';
part 'download_location_panel.dart';
part 'windows_profile.dart';

class ProfilePage extends ConsumerStatefulWidget {
  const ProfilePage({super.key});

  @override
  ConsumerState<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends ConsumerState<ProfilePage> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    TabReselectBus.register('/profile', _scrollToTop);
  }

  @override
  void dispose() {
    TabReselectBus.unregister('/profile', _scrollToTop);
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToTop() {
    if (!mounted) return;
    scrollControllerToTop(
      _scrollController,
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AsyncAnimeGate(
      select: (state) => state.accountSession,
      builder: (context, state) {
        final compact = MediaQuery.sizeOf(context).width < 760;
        final windows = AppLayout.isWindows(context);
        final spacing = compact ? 14.0 : 18.0;
        final settings = AppIconButton(
          icon: Icons.settings_outlined,
          tooltip: '系统设置',
          onPressed: () => context.push('/settings'),
        );
        final history = _HistoryStrip(
          key: ValueKey(state.accountSession.current?.id),
        );
        return AppChrome(
          active: ChromeDestination.favorite,
          showSearch: false,
          title: '个人中心',
          onBack: () => safeNavigateBack(context),
          compactAction: settings,
          // In landscape the bottom bar can outlast the compact top bar.
          trailing: !windows && !AppBreakpoints.isDesktop(context)
              ? settings
              : null,
          rightRail: windows ? null : const _ProfileRightRail(profile: true),
          child: CustomScrollView(
            controller: _scrollController,
            slivers: [
              SliverPadding(
                padding: windows
                    ? context.pagePadding
                    : EdgeInsets.fromLTRB(
                        compact ? 14 : 24,
                        compact ? 4 : 8,
                        compact ? 14 : 20,
                        24,
                      ),
                sliver: SliverMainAxisGroup(
                  slivers: [
                    const SliverToBoxAdapter(child: _ProfileHeader()),
                    if (!windows)
                      SliverToBoxAdapter(child: SizedBox(height: spacing)),
                    history,
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.only(top: windows ? 0 : spacing),
                        child: const _ProfileLibrarySection.following(),
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: _SavedMedia(
                        spacing: windows ? AppSpacing.lg : spacing,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

String _profileSyncStatus(SyncStatus status) => switch (status.phase) {
  SyncPhase.localOnly => '仅本机',
  SyncPhase.checking => '检查中',
  SyncPhase.pending => '待同步',
  SyncPhase.synced => '已同步',
  SyncPhase.offline => '离线缓存',
  SyncPhase.expired => '登录失效',
  SyncPhase.error => '需重试',
};

({int following, int favorites, int history}) _profileCounts(
  AnimeState state,
) => (
  following: state.following.length,
  favorites: state.favorites.length,
  history: state.history.length,
);

class _ProfileHeader extends ConsumerWidget {
  const _ProfileHeader();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(
      animeControllerProvider.select((v) {
        final s = v.value;
        if (s == null) return null;
        return (
          user: s.profile,
          account: s.accountSession.current,
          sync: s.syncStatus,
          hero: s.homeFeed.hero,
        );
      }),
    );
    if (state == null) return const SizedBox.shrink();
    final (:user, :account, :sync, :hero) = state;
    final theme = Theme.of(context);
    final signedIn = account != null;
    final windows = AppLayout.isWindows(context);
    final accountStatus = signedIn
        ? '${account.cloudAuthenticated ? '云端账号' : '本地账号'} · ${_profileSyncStatus(sync)}'
        : '游客';
    return AppPanel(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          Stack(
            children: [
              Positioned.fill(
                child: PosterArt(
                  coverUrl: hero.bannerUrl,
                  fallbackCoverUrl: hero.coverUrl,
                  title: '',
                ),
              ),
              const Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        Color(0xE00A0B10),
                        Color(0xB0101116),
                        Color(0x480F1015),
                        Color(0x990A0B10),
                      ],
                      stops: [0, .36, .70, 1],
                    ),
                  ),
                ),
              ),
              LayoutBuilder(
                builder: (context, box) {
                  final small =
                      box.maxWidth < 600 ||
                      MediaQuery.textScalerOf(context).scale(14) > 20;
                  final action = signedIn ? '账号管理' : '登录 / 注册';
                  final title = Text(
                    !windows && small && !signedIn ? action : user.nickname,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        (small
                                ? theme.textTheme.titleLarge
                                : theme.textTheme.headlineSmall)
                            ?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w800,
                            ),
                  );
                  final details = Text(
                    signedIn
                        ? 'UID ${user.uid} · ${account.email}'
                        : '登录后可同步收藏与观看进度',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: Colors.white.withValues(alpha: .86),
                    ),
                  );
                  void manage() => context.push('/profile/account');
                  final compactLink = !windows && small;
                  final content = Padding(
                    padding: EdgeInsets.all(small ? 14 : 22),
                    child: Row(
                      children: [
                        CircleAvatar(
                          backgroundColor: const Color(0xD524262E),
                          foregroundColor: Colors.white,
                          radius: small ? 24 : 34,
                          child: FittedBox(
                            child: Text(
                              user.avatarText,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                        SizedBox(width: small ? 12 : 18),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(child: title),
                                  if (!small && signedIn) ...[
                                    const SizedBox(width: 12),
                                    Tooltip(
                                      message:
                                          '收藏、追番和观看进度可同步到账号。下载文件和自建来源的账号信息仅保存在本机。',
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.cloud_outlined,
                                            size: 16,
                                            color: Colors.white,
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            accountStatus,
                                            style: theme.textTheme.labelMedium
                                                ?.copyWith(color: Colors.white),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 6),
                              details,
                              if (small && signedIn)
                                Text(
                                  accountStatus,
                                  style: theme.textTheme.labelMedium?.copyWith(
                                    color: Colors.white,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        if (compactLink)
                          const Icon(
                            Icons.chevron_right_rounded,
                            color: Colors.white,
                          )
                        else if (small)
                          IconButton(
                            onPressed: manage,
                            tooltip: action,
                            icon: const Icon(
                              Icons.manage_accounts_outlined,
                              color: Colors.white,
                            ),
                          )
                        else
                          OutlinedButton.icon(
                            onPressed: manage,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              backgroundColor: Colors.black.withValues(
                                alpha: .36,
                              ),
                              side: BorderSide(
                                color: Colors.white.withValues(alpha: .4),
                              ),
                              minimumSize: const Size(112, 42),
                            ),
                            icon: const Icon(
                              Icons.manage_accounts_outlined,
                              size: 19,
                            ),
                            label: Text(action),
                          ),
                      ],
                    ),
                  );
                  if (!compactLink) return content;
                  return Material(
                    color: Colors.transparent,
                    child: Semantics(
                      button: true,
                      label: signedIn ? action : null,
                      child: InkWell(onTap: manage, child: content),
                    ),
                  );
                },
              ),
            ],
          ),
          if (windows)
            const _WindowsLibraryLinks()
          else
            const _LibraryCounters(),
        ],
      ),
    );
  }
}

class _LibraryCounters extends ConsumerWidget {
  const _LibraryCounters();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final counts = ref.watch(
      animeControllerProvider.select(
        (v) => v.value == null ? null : _profileCounts(v.value!),
      ),
    );
    if (counts == null) return const SizedBox.shrink();
    final downloads = ref.watch(_downloadWorks.select((items) => items.length));
    final text = Theme.of(context).textTheme;
    final short = MediaQuery.sizeOf(context).width < AppBreakpoints.mobile;
    Widget link(String label, int count, VoidCallback onTap) => Expanded(
      child: Semantics(
        button: true,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
            child: Column(
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    '$count',
                    style: text.titleMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(color: context.inkMuted),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return Material(
      color: Colors.transparent,
      child: Row(
        children: [
          link(
            short ? '历史' : '观看记录',
            counts.history,
            () => _scrollToHistory(context),
          ),
          link(
            short ? '追番' : '追番列表',
            counts.following,
            () => context.push('/profile/following'),
          ),
          link(
            short ? '收藏' : '全部收藏',
            counts.favorites,
            () => context.push('/profile/favorites'),
          ),
          link(
            short ? '下载' : '下载管理',
            downloads,
            () => context.push('/profile/offline'),
          ),
        ],
      ),
    );
  }
}

// Keep list cells subscribed to the current slot, including reorder and removal.
Widget _watchField<T extends Object>(
  T? Function(AnimeState) select,
  Widget Function(T) build,
) => Consumer(
  builder: (context, ref, _) {
    final value = ref.watch(
      animeControllerProvider.select(
        (v) => v.value == null ? null : select(v.value!),
      ),
    );
    return value == null ? const SizedBox.shrink() : build(value);
  },
);

// The index yields candidates. An earlier valid alias wins over a later key.
Iterable<Object> _historyKeys(AnimeSubject subject) sync* {
  yield subject.identityKey;
  final source = subject.source.trim().toLowerCase();
  yield (source, subject.id);
  if (subject.legacyId case final id?) yield (source, id);
  for (final id in subject.legacyIds) {
    yield (source, id);
  }
}

final _historyRows = animeControllerProvider.select(
  (v) => v.value?.history ?? const <LibraryEntry>[],
);
final _historyLookup = Provider.autoDispose((ref) {
  final history = ref.watch(_historyRows);
  final first = <Object, int>{};
  for (final (i, entry) in history.indexed) {
    for (final key in _historyKeys(entry.subject)) {
      first[key] ??= i;
    }
  }
  return (AnimeSubject subject) {
    var earliest = history.length;
    for (final key in _historyKeys(subject)) {
      final index = first[key];
      if (index != null && index < earliest) earliest = index;
    }
    if (earliest == history.length) return null;
    // A recycled number can shadow the actual match. Only that uncommon
    // collision needs to scan past the first indexed candidate.
    for (var i = earliest; i < history.length; i++) {
      if (sameSubjectIdentity(history[i].subject, subject)) return history[i];
    }
    return null;
  };
});

class _ProfileLibrarySection extends ConsumerWidget {
  const _ProfileLibrarySection.following() : favorites = false;
  const _ProfileLibrarySection.favorites() : favorites = true;

  final bool favorites;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entries =
        ref.watch(
          animeControllerProvider.select(
            (v) => favorites ? v.value?.favorites : v.value?.following,
          ),
        ) ??
        const <LibraryEntry>[];
    final title = favorites ? '我的收藏' : '我的追番';
    void openAll() =>
        context.push(favorites ? '/profile/favorites' : '/profile/following');
    final compact = MediaQuery.sizeOf(context).width < 760;
    Widget preview(BuildContext context, int index) => Consumer(
      builder: (context, ref, _) {
        final entry = entries[index];
        if (favorites) return _ProfilePreview.favorite(entry);
        final tracker = ref.watch(followingUpdateTrackerProvider);
        final status = ref.watch(
          _historyLookup.select(
            (get) => tracker.statusForEntry(entry, get(entry.subject)),
          ),
        );
        return _ProfilePreview.following(entry, status);
      },
    );
    if (AppLayout.isWindows(context)) {
      if (entries.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: EdgeInsets.only(top: favorites ? 0 : AppSpacing.lg),
        child: Column(
          children: [
            SectionTitle(
              title: title,
              action: TextButton.icon(
                iconAlignment: IconAlignment.end,
                icon: const Icon(Icons.chevron_right_rounded, size: 18),
                onPressed: openAll,
                label: Text(favorites ? '查看收藏' : '全部追番'),
              ),
            ),
            const SizedBox(height: 10),
            _WindowsPreviewRow(
              count: entries.length.clamp(0, 8),
              builder: preview,
              showBadge: !favorites,
            ),
          ],
        ),
      );
    }
    if (entries.isEmpty) {
      return const _EmptyLibraryLink(
        title: '我的追番',
        hint: '在详情页点「追番」，方便查看更新',
        icon: Icons.bookmark_outline_rounded,
        path: '/profile/following',
      );
    }
    return AppPanel(
      child: Column(
        children: [
          SectionTitle(
            inlineActionMinWidth: 248,
            title: title,
            action: TextButton(
              onPressed: openAll,
              child: Text('全部 ${entries.length} ›'),
            ),
          ),
          SizedBox(height: compact ? 6 : 14),
          SizedBox(
            height:
                (compact ? 124.0 : 150.0) +
                (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(
                      0.0,
                      22.0,
                    ) *
                    4,
            child: HorizontalScrollStrip(
              builder: (context, controller) => ListView.separated(
                controller: controller,
                scrollDirection: Axis.horizontal,
                itemBuilder: preview,
                separatorBuilder: (context, index) => const SizedBox(width: 12),
                itemCount: entries.length.clamp(0, 8),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProfilePreview extends StatelessWidget {
  const _ProfilePreview.following(this.entry, FollowingUpdateStatus status)
    : following = status,
      inHistory = false;
  const _ProfilePreview.favorite(this.entry)
    : following = null,
      inHistory = false;
  const _ProfilePreview.history(this.entry)
    : following = null,
      inHistory = true;

  final LibraryEntry entry;
  final FollowingUpdateStatus? following;
  final bool inHistory;

  @override
  Widget build(BuildContext context) {
    final status = following;
    final resume = inHistory ? historyPlaybackAction(context, entry) : null;
    final progress = inHistory ? _entryProgress(entry) : null;
    final theme = Theme.of(context);
    final heading = inHistory
        ? theme.textTheme.labelLarge
        : theme.textTheme.titleSmall;
    final inset = inHistory ? 10.0 : 12.0;
    final subject = entry.subject;
    final caption = switch ((inHistory, status)) {
      (true, _) =>
        entry.episode?.displayTitle ??
            (entry.note.isEmpty ? '详情页' : entry.note),
      (_, != null) => '已加入追番 · 打开详情',
      _ => subject.subtitle.isEmpty ? '已收藏' : subject.subtitle,
    };
    final radius = BorderRadius.circular(8);
    return SizedBox(
      width: inHistory
          ? 190
          : (MediaQuery.sizeOf(context).width < 760 ? 150 : 170),
      child: InkWell(
        key: resume?.key ?? ObjectKey(entry),
        onTap: resume?.play ?? () => _openDetail(context, subject),
        borderRadius: radius,
        child: AppPanel(
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: radius,
            child: Stack(
              fit: StackFit.expand,
              children: [
                PosterArt(
                  coverUrl: subject.bannerUrl,
                  fallbackCoverUrl: subject.coverUrl,
                  // The caption below already identifies the media.
                  title: '',
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(gradient: AppOverlays.mediaCaption),
                ),
                if (status?.shortBadge case final label?)
                  Positioned(
                    left: 8,
                    top: 8,
                    child: SmallBadge(
                      label: label,
                      compact: true,
                      active: status!.hasUpdates,
                    ),
                  ),
                Positioned(
                  left: inset,
                  right: inset,
                  bottom: inset,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        subject.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: heading?.copyWith(
                          color: AppColors.theaterInk,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        caption,
                        maxLines: inHistory || AppLayout.isWindows(context)
                            ? 1
                            : 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: AppColors.theaterMuted,
                          fontWeight: inHistory ? FontWeight.w700 : null,
                        ),
                      ),
                      if (progress != null) ...[
                        const SizedBox(height: 5),
                        LinearProgressIndicator(
                          value: progress,
                          minHeight: 3,
                          borderRadius: BorderRadius.circular(3),
                          backgroundColor: AppColors.theaterFaint,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ],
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

class _SavedMedia extends ConsumerWidget {
  const _SavedMedia({required this.spacing});
  final double spacing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasFavorites = ref.watch(
      animeControllerProvider.select(
        (v) => v.value?.favorites.isNotEmpty ?? false,
      ),
    );
    final hasDownloads = ref.watch(
      _downloadWorks.select((works) => works.isNotEmpty),
    );
    final favorites = hasFavorites
        ? const _ProfileLibrarySection.favorites()
        : const _EmptyLibraryLink(
            title: '我的收藏',
            hint: '在详情页点「收藏」，作品会显示在这里',
            icon: Icons.favorite_border_rounded,
            path: '/profile/favorites',
          );
    final downloads = hasDownloads
        ? const RepaintBoundary(child: _DownloadStrip())
        : const _EmptyLibraryLink(
            title: '本地下载',
            hint: '在详情页选择分集下载，离线也能看',
            icon: Icons.download_outlined,
            path: '/profile/offline',
          );
    return Padding(
      padding: EdgeInsets.only(top: spacing),
      child: LayoutBuilder(
        builder: (context, box) {
          final sideBySide =
              !hasFavorites &&
              !hasDownloads &&
              box.maxWidth >= 740 &&
              MediaQuery.textScalerOf(context).scale(14) <= 16;
          if (sideBySide) {
            return Row(
              spacing: AppSpacing.md,
              children: [
                Expanded(child: favorites),
                Expanded(child: downloads),
              ],
            );
          }
          return Column(spacing: spacing, children: [favorites, downloads]);
        },
      ),
    );
  }
}

class _EmptyLibraryLink extends StatelessWidget {
  const _EmptyLibraryLink({
    required this.title,
    required this.hint,
    required this.icon,
    required this.path,
  });

  final String title;
  final String hint;
  final IconData icon;
  final String path;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppPanel(
      onTap: () => context.push(path),
      child: Row(
        spacing: AppSpacing.md,
        children: [
          Icon(icon, color: theme.colorScheme.primary),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(
                  hint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: context.inkMuted,
                  ),
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 20, color: context.inkMuted),
        ],
      ),
    );
  }
}

// DecoratedSliver paints the border but does not clip. Match AppPanel's
// rounded clip across the entire vertical grid, even when partially scrolled.
class _PanelClip extends SingleChildRenderObjectWidget {
  const _PanelClip({required super.child});
  @override
  RenderObject createRenderObject(BuildContext context) => _PanelClipLayer();
}

class _PanelClipLayer extends RenderProxySliver {
  @override
  void paint(PaintingContext context, Offset offset) {
    final rect = Rect.fromLTWH(
      0,
      -constraints.scrollOffset,
      constraints.crossAxisExtent,
      geometry!.scrollExtent,
    );
    final clip = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(AppRadius.lg),
    );
    layer = context.pushClipRRect(
      needsCompositing,
      offset,
      rect,
      clip,
      super.paint,
      oldLayer: layer as ClipRRectLayer?,
    );
  }
}

class _HistoryStrip extends ConsumerStatefulWidget {
  const _HistoryStrip({super.key});
  @override
  ConsumerState<_HistoryStrip> createState() => _HistoryStripState();
}

class _HistoryStripState extends ConsumerState<_HistoryStrip> {
  bool _expanded = false;
  @override
  Widget build(BuildContext context) {
    final count = ref.watch(_historyRows.select((rows) => rows.length));
    final windows = AppLayout.isWindows(context);
    if (count == 0) {
      if (windows) return const SliverToBoxAdapter();
      return SliverToBoxAdapter(
        child: KeyedSubtree(
          key: AppChrome.profileHistorySectionKey,
          child: const _EmptyLibraryLink(
            title: '历史记录',
            hint: '观看后可在这里继续播放',
            icon: Icons.history_rounded,
            path: '/history',
          ),
        ),
      );
    }
    Widget preview(BuildContext context, int index) => _watchField(
      (s) => s.history.elementAtOrNull(index),
      _ProfilePreview.history,
    );
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          inlineActionMinWidth: 248,
          title: windows ? (_expanded && count > 6 ? '历史记录' : '最近观看') : '历史记录',
          action: count <= 6
              ? null
              : windows
              ? TextButton.icon(
                  onPressed: () => setState(() => _expanded = !_expanded),
                  iconAlignment: IconAlignment.end,
                  icon: Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                  ),
                  label: Text(_expanded ? '收起历史' : '全部历史'),
                )
              : TextButton(
                  onPressed: () => setState(() => _expanded = !_expanded),
                  child: Text(_expanded ? '收起历史' : '全部历史 ›'),
                ),
        ),
        SizedBox(
          height: windows
              ? 10
              : count > 6
              ? 6
              : 14,
        ),
      ],
    );
    if (windows) {
      final expanded = _expanded && count > 6;
      return SliverPadding(
        padding: const EdgeInsets.only(top: AppSpacing.lg),
        sliver: SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(
              child: KeyedSubtree(
                key: AppChrome.profileHistorySectionKey,
                child: Column(
                  children: [
                    heading,
                    if (!expanded)
                      _WindowsPreviewRow(
                        count: count.clamp(0, 6),
                        builder: preview,
                      ),
                  ],
                ),
              ),
            ),
            if (expanded)
              SliverLayoutBuilder(
                builder: (context, box) {
                  final layout = _previewLayout(context, box.crossAxisExtent);
                  return SliverGrid.builder(
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: layout.columns,
                      mainAxisExtent: layout.height,
                      crossAxisSpacing: AppSpacing.md,
                      mainAxisSpacing: AppSpacing.md,
                    ),
                    itemCount: count,
                    itemBuilder: preview,
                  );
                },
              ),
          ],
        ),
      );
    }
    final previewHeight =
        98.0 +
        (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(0.0, 22.0) * 3;
    if (_expanded && count > 6) {
      // Keep the panel style while allowing the page viewport to recycle grid cells.
      final scheme = Theme.of(context).colorScheme;
      return DecoratedSliver(
        decoration: BoxDecoration(
          color: scheme.surfaceContainer,
          borderRadius: BorderRadius.circular(AppRadius.lg),
          border: Border.all(
            color: scheme.outlineVariant.withValues(
              alpha: context.isDarkMode ? .55 : .8,
            ),
            width: .75,
          ),
        ),
        sliver: _PanelClip(
          child: SliverPadding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            sliver: SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(
                  child: KeyedSubtree(
                    key: AppChrome.profileHistorySectionKey,
                    child: heading,
                  ),
                ),
                SliverLayoutBuilder(
                  builder: (context, constraints) => SliverGrid.builder(
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: (constraints.crossAxisExtent / 214)
                          .floor()
                          .clamp(2, 6),
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      mainAxisExtent: previewHeight,
                    ),
                    itemCount: count,
                    itemBuilder: preview,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return SliverToBoxAdapter(
      child: AppPanel(
        key: AppChrome.profileHistorySectionKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            heading,
            SizedBox(
              height: previewHeight,
              child: HorizontalScrollStrip(
                builder: (context, controller) => ListView.separated(
                  controller: controller,
                  scrollDirection: Axis.horizontal,
                  itemCount: count.clamp(0, 6),
                  separatorBuilder: (context, index) =>
                      const SizedBox(width: 12),
                  itemBuilder: preview,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _historyProgressRow(
  BuildContext context, {
  required AnimeSubject subject,
  required String title,
  required String caption,
  required double? progress,
  required Color color,
  required Widget trailing,
  String? posterTitle,
}) {
  final theme = Theme.of(context);
  final label = Text(
    title,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: theme.textTheme.titleMedium?.copyWith(
      color: context.ink,
      fontWeight: FontWeight.w900,
    ),
  );
  return Row(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: SizedBox(
          width: 116,
          height: 68,
          child: PosterArt(
            coverUrl: subject.bannerUrl,
            fallbackCoverUrl: subject.coverUrl,
            title: posterTitle ?? title,
          ),
        ),
      ),
      const SizedBox(width: 14),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            label,
            const SizedBox(height: 5),
            Text(
              caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: context.inkMuted,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (progress != null) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(
                value: progress,
                minHeight: 4,
                borderRadius: BorderRadius.circular(4),
                backgroundColor: theme.colorScheme.outlineVariant,
                color: color,
              ),
            ],
          ],
        ),
      ),
      const SizedBox(width: 12),
      trailing,
    ],
  );
}

class DownloadManagementPage extends ConsumerWidget {
  const DownloadManagementPage({super.key, this.initialWorkKey});
  final String? initialWorkKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.misc.wifiOnlyCache),
      builder: (context, state) {
        final account = PageAccount(ref);
        final compact = MediaQuery.sizeOf(context).width < 760;
        return AppChrome(
          active: ChromeDestination.download,
          showSearch: false,
          title: '下载管理',
          onBack: () => safeNavigateBack(context, fallbackRoute: '/profile'),
          child: Padding(
            padding: AppLayout.isWindows(context)
                ? context.pagePadding
                : EdgeInsets.fromLTRB(
                    compact ? 14 : 24,
                    compact ? 0 : 6,
                    compact ? 14 : 24,
                    14,
                  ),
            child: _DownloadLibrary(
              key: account.key,
              initialWorkKey: initialWorkKey,
              networkSwitch:
                  !kIsWeb &&
                      Theme.of(context).platform == TargetPlatform.android
                  ? SwitchListTile(
                      key: const ValueKey('wifiOnlyDownloadSwitch'),
                      title: const Text('仅使用 Wi-Fi 或有线网络下载'),
                      subtitle: const Text('切换到流量或无法确认网络时暂停，可单次允许使用流量'),
                      value: state.misc.wifiOnlyCache,
                      onChanged: (value) {
                        final live = account.current?.misc;
                        if (live != null) {
                          account.controller.updateMisc(
                            live.copyWith(wifiOnlyCache: value),
                          );
                        }
                      },
                    )
                  : null,
            ),
          ),
        );
      },
    );
  }
}

class _DownloadStoragePanel extends ConsumerStatefulWidget {
  const _DownloadStoragePanel();
  @override
  ConsumerState<_DownloadStoragePanel> createState() => _DownloadStorageState();
}

class _DownloadStorageState extends ConsumerState<_DownloadStoragePanel> {
  late final controller = ref.read(animeControllerProvider.notifier);
  late final version = controller.accountContextVersion;
  DownloadStorageSnapshot? _usage;
  bool _scanning = false;
  bool _pending = false;

  bool get _current =>
      mounted &&
      controller.isAccountContextCurrent(version) &&
      identical(controller, ref.read(animeControllerProvider.notifier));

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  // Directory walks are expensive. Keep one in flight and one trailing read.
  Future<void> _refresh() async {
    if (!_current || !controller.isDownloadDomainReady) return;
    if (_scanning) {
      _pending = true;
      return;
    }
    _scanning = true;
    do {
      _pending = false;
      DownloadStorageSnapshot? snapshot;
      try {
        snapshot = await controller.downloadStorageSnapshot();
      } catch (_) {
        // As before, a failed scan cannot offer any cleanup action.
      }
      if (!_current) return;
      setState(() => _usage = snapshot);
    } while (_pending);
    _scanning = false;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      animeControllerProvider.select((s) => s.value?.offlineTasks),
      (_, _) => unawaited(_refresh()),
    );
    final usage = _usage;
    if (usage == null) return const SizedBox.shrink();
    return AppPanel(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Row(
        children: [
          Icon(Icons.storage_outlined, color: context.inkMuted),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '当前账号 ${_downloadBytesLabel(usage.accountBytes)} · 本机总占用 ${_downloadBytesLabel(usage.totalBytes)}'
              '${usage.orphanedPaths.isEmpty ? '' : ' · 可清理 ${usage.orphanedPaths.length} 个残留文件'}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: context.inkMuted,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (usage.orphanedPaths.isNotEmpty)
            TextButton(
              onPressed: () => _confirmCleanup(usage.orphanedPaths),
              child: const Text('清理残留文件'),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmCleanup(List<String> paths) async {
    final confirmed = await confirmAction(
      context,
      title: '清理残留的下载文件？',
      message: '将删除 ${paths.length} 个不属于任何下载任务的视频文件，其中可能包含旧版本留下的文件。',
      confirm: '确认清理',
      cancel: '保留',
    );
    if (confirmed && _current) {
      await controller.deleteConfirmedDownloadStorageEntries(paths);
      if (mounted) await _refresh();
    }
  }
}

final _historySummary = Provider.autoDispose((ref) {
  final history = ref.watch(_historyRows);
  return (
    count: history.length,
    finished: history.where(_isFinishedEntry).length,
    latest: history.firstOrNull?.subject.title ?? '暂无',
  );
});

class _ProfileRightRail extends ConsumerWidget {
  const _ProfileRightRail({this.profile = false});
  final bool profile;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:count, :finished, :latest) = ref.watch(_historySummary);
    if (profile) {
      ref.watch(
        animeControllerProvider.select((v) {
          final s = v.value;
          return (s?.accountSession, s?.following.length, s?.favorites.length);
        }),
      );
    }
    final state = ref.read(animeControllerProvider).value;
    final text = Theme.of(context).textTheme;
    Widget metric(String label, String value) => Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        spacing: 12,
        children: [
          Text(
            label,
            style: text.bodyMedium?.copyWith(color: context.inkMuted),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: text.labelLarge?.copyWith(
                color: context.ink,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        ],
      ),
    );
    Widget link(IconData icon, String title, int count, String page) =>
        SettingsRailRow(
          icon: icon,
          title: title,
          value: '$count',
          onTap: () => context.push('/profile/$page'),
        );
    return settingsRail([
      settingsPanel(profile ? '观看概览' : '历史概览', [
        metric(profile ? '观看记录' : '总记录', '$count'),
        metric('已看完', '$finished'),
        metric('最近观看', latest),
      ], gap: 14),
      if (profile && state != null) ...[
        const SizedBox(height: 14),
        settingsPanel('快捷操作', [
          SettingsRailRow(
            icon: Icons.schedule,
            title: '观看记录',
            value: '$count',
            onTap: AppLayout.isWindows(context)
                ? () => context.push('/history')
                : () => _scrollToHistory(context),
          ),
          link(
            Icons.bookmark_border,
            '追番列表',
            state.following.length,
            'following',
          ),
          link(
            Icons.favorite_border,
            '收藏列表',
            state.favorites.length,
            'favorites',
          ),
          link(
            Icons.download_outlined,
            '下载管理',
            ref.watch(_downloadWorks.select((works) => works.length)),
            'offline',
          ),
        ], center: true),
        const SizedBox(height: 14),
        settingsPanel('账号与数据', [
          _watchField(
            (s) => s.accountSession.isSignedIn
                ? _profileSyncStatus(s.syncStatus)
                : '游客空间',
            (value) => SettingsRailRow(
              icon: Icons.devices_rounded,
              title: '当前设备',
              value: value,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            state.accountSession.isSignedIn
                ? '收藏、追番、历史和播放进度会先保存在这台设备，再同步到你的账号；下载的视频和自建来源的账号信息只留在本机。'
                : '登录或创建云端账号后，可在安卓和 Windows 使用同一邮箱；本机资料会按账号隔离。',
            style: text.bodySmall?.copyWith(color: context.inkMuted),
          ),
        ]),
      ],
    ]);
  }
}

class LibraryPage extends ConsumerWidget {
  const LibraryPage({
    super.key,
    required this.title,
    required this.emptyTitle,
    required this.emptyMessage,
    required this.entriesOf,
    this.active = ChromeDestination.favorite,
    this.clearKey,
    this.playEntries = false,
    this.showFollowingUpdates = false,
  });

  final String title;
  final String emptyTitle;
  final String emptyMessage;
  final List<LibraryEntry> Function(AnimeState state) entriesOf;
  final ChromeDestination active;
  final String? clearKey;
  final bool playEntries;
  final bool showFollowingUpdates;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, entriesOf(state)),
      builder: (context, state) {
        final account = PageAccount(ref);
        final entries = entriesOf(state);
        final empty = EmptyState(
          icon: Icons.inbox_outlined,
          compact: true,
          title: emptyTitle,
          message: emptyMessage,
        );
        return AppChrome(
          title: title,
          active: active,
          showSearch: false,
          onBack: () => safeNavigateBack(context),
          trailing: clearKey == null || entries.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空',
                  onPressed: () {
                    if (account.current == null) return;
                    account.controller.clearLibrary(clearKey!);
                  },
                  icon: const Icon(Icons.delete_outline),
                ),
          child: showFollowingUpdates
              ? _FollowingLibrary(
                  entries: entries,
                  empty: empty,
                  playEntries: playEntries,
                )
              : entries.isEmpty
              ? empty
              : _LibraryGrid(entries: entries, playEntries: playEntries),
        );
      },
    );
  }
}

// Compare only the changed history slots. A seek inside an episode need not
// recompute badges for thousands of followed titles.
bool _sameBadgeProgress(List<LibraryEntry> a, List<LibraryEntry> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (identical(a[i], b[i])) continue;
    if (!identical(a[i].subject, b[i].subject) ||
        !identical(a[i].episode, b[i].episode) ||
        !identical(a[i].previousEpisodes, b[i].previousEpisodes) ||
        computeFollowingUpdateStatus(followingEntry: a[i]) !=
            computeFollowingUpdateStatus(followingEntry: b[i])) {
      return false;
    }
  }
  return true;
}

final _followingStatuses = Provider.autoDispose.family((
  ref,
  List<LibraryEntry> entries,
) {
  final tracker = ref.watch(followingUpdateTrackerProvider);
  final history = ref.read(_historyRows);
  final lookup = ref.read(_historyLookup);
  final cached = <String>[];
  final statuses = <String, FollowingUpdateStatus>{};
  for (final entry in entries) {
    final key = entry.subject.identityKey;
    final aired = tracker.latestAiredFor(key);
    if (aired != null) cached.add(key);
    statuses[key] = tracker.statusForEntry(entry, lookup(entry.subject));
  }
  // The tracker's cache can expire between refresh notifications.
  ref.watch(
    _historyRows.select(
      (next) =>
          identical(history, next) ||
          (_sameBadgeProgress(history, next) &&
              cached.every((key) => tracker.latestAiredFor(key) != null)),
    ),
  );
  return _FollowingStatuses(statuses);
});

class _FollowingStatuses {
  const _FollowingStatuses(this.values);
  final Map<String, FollowingUpdateStatus> values;

  @override
  bool operator ==(Object other) =>
      other is _FollowingStatuses && mapEquals(values, other.values);

  @override
  int get hashCode => Object.hashAllUnordered(
    values.entries.map((e) => Object.hash(e.key, e.value)),
  );
}

class _FollowingLibrary extends ConsumerStatefulWidget {
  const _FollowingLibrary({
    required this.entries,
    required this.empty,
    required this.playEntries,
  });

  final List<LibraryEntry> entries;
  final bool playEntries;
  final Widget empty;

  @override
  ConsumerState<_FollowingLibrary> createState() => _FollowingLibraryState();
}

class _FollowingLibraryState extends ConsumerState<_FollowingLibrary> {
  bool _onlyUpdates = false;

  @override
  void initState() {
    super.initState();
    _scheduleRefresh();
  }

  @override
  void didUpdateWidget(_FollowingLibrary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entries != oldWidget.entries) _scheduleRefresh();
  }

  void _scheduleRefresh() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) unawaited(_refresh());
  });

  Future<void> _refresh({bool force = false}) => ref
      .read(followingUpdateTrackerProvider)
      .refreshForSubjects(widget.entries.map((e) => e.subject), force: force);

  @override
  Widget build(BuildContext context) {
    final tracker = ref.watch(followingUpdateTrackerProvider);
    final statuses = ref.watch(_followingStatuses(widget.entries)).values;
    final updated = widget.entries
        .where((entry) => statuses[entry.subject.identityKey]!.hasUpdates)
        .toList();
    final visible = _onlyUpdates ? updated : widget.entries;
    final wide = MediaQuery.sizeOf(context).width >= 760;
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(wide ? 24 : 14, 10, wide ? 24 : 14, 4),
          child: Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('followingFilterAll'),
                      visualDensity: VisualDensity.compact,
                      label: Text('全部 (${widget.entries.length})'),
                      selected: !_onlyUpdates,
                      onSelected: (_) => setState(() => _onlyUpdates = false),
                    ),
                    ChoiceChip(
                      key: const ValueKey('followingFilterUpdated'),
                      visualDensity: VisualDensity.compact,
                      label: Text('有更新 (${updated.length})'),
                      selected: _onlyUpdates,
                      onSelected: (_) => setState(() => _onlyUpdates = true),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '刷新更新',
                onPressed: tracker.refreshing
                    ? null
                    : () => _refresh(force: true),
                icon: tracker.refreshing
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded),
              ),
              if (wide)
                OutlinedButton.icon(
                  onPressed: () => context.push('/settings/bangumi'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  icon: const Icon(Icons.sync_rounded, size: 17),
                  label: const Text('Bangumi 同步'),
                )
              else
                IconButton(
                  tooltip: 'Bangumi 同步',
                  onPressed: () => context.push('/settings/bangumi'),
                  icon: const Icon(Icons.sync_rounded),
                ),
            ],
          ),
        ),
        Expanded(
          child: visible.isNotEmpty
              ? _LibraryGrid(
                  entries: visible,
                  statuses: statuses,
                  playEntries: widget.playEntries,
                )
              : _onlyUpdates
              ? const EmptyState(
                  icon: Icons.done_all,
                  compact: true,
                  title: '当前追番均已追平',
                  message: '可以切回「全部」查看追番列表。',
                )
              : widget.empty,
        ),
      ],
    );
  }
}

class _LibraryGrid extends StatelessWidget {
  const _LibraryGrid({
    required this.entries,
    this.playEntries = false,
    this.statuses = const {},
  });

  final List<LibraryEntry> entries;
  final bool playEntries;
  final Map<String, FollowingUpdateStatus> statuses;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final windows = AppLayout.isWindows(context);
      final gutter = AppLayout.windowsGutter(context);
      final columns = windows
          ? ((constraints.maxWidth - 2 * gutter + 14) / 354).floor().clamp(
              1,
              12,
            )
          : (constraints.maxWidth / 360).floor().clamp(1, 4);
      final extra = (MediaQuery.textScalerOf(context).scale(1) - 1).clamp(
        0.0,
        2.0,
      );
      return CustomScrollView(
        slivers: [
          SliverPadding(
            padding: EdgeInsets.symmetric(
              horizontal: windows ? gutter : 24,
              vertical: 18,
            ),
            sliver: SliverToBoxAdapter(
              child: Text(
                '${entries.length} 部作品',
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
              ),
            ),
          ),
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              windows
                  ? gutter
                  : columns == 1
                  ? 14
                  : 24,
              0,
              windows
                  ? gutter
                  : columns == 1
                  ? 14
                  : 24,
              24,
            ),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                mainAxisExtent: 136 + extra * 60,
                mainAxisSpacing: 14,
                crossAxisSpacing: 14,
              ),
              delegate: SliverChildBuilderDelegate((context, index) {
                final entry = entries[index];
                final resume = playEntries
                    ? historyPlaybackAction(context, entry)
                    : null;
                return _LibraryTile(
                  key: resume?.key ?? ObjectKey(entry),
                  entry: entry,
                  status: statuses[entry.subject.identityKey],
                  onTap:
                      resume?.play ?? () => _openDetail(context, entry.subject),
                  trailingIcon: playEntries
                      ? Icons.play_arrow_rounded
                      : Icons.chevron_right_rounded,
                );
              }, childCount: entries.length),
            ),
          ),
        ],
      );
    },
  );
}

class HistoryPage extends ConsumerWidget {
  const HistoryPage({super.key});

  Future<void> _confirmClear(BuildContext context, WidgetRef ref) async {
    final owner = ref.read(animeControllerProvider.notifier);
    final state = ref.read(animeControllerProvider).value;
    if (state == null ||
        state.history.isEmpty ||
        !owner.isAccountViewCurrent ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final version = owner.accountContextVersion;
    final account = state.accountSession.current;
    final scope = account == null ? '本机游客' : '当前账号';
    final sync = account?.cloudAuthenticated == true
        ? '其他设备上的对应记录也会在同步后删除。'
        : '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('清空观看历史？'),
        content: Text(
          '将清空$scope的观看记录和续播进度。本机显示 ${state.history.length} 条。$sync不会删除追番和收藏。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(dialog).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (!context.mounted || confirmed != true) return;
    final current = ref.read(animeControllerProvider).value;
    if (!identical(ref.read(animeControllerProvider.notifier), owner) ||
        !owner.isAccountViewCurrent ||
        !owner.isAccountContextCurrent(version) ||
        !identical(current?.history, state.history)) {
      _showToast(context, '账号或观看记录已变化，请重新确认');
      return;
    }
    try {
      await owner.clearLibrary('history');
    } catch (error) {
      if (context.mounted && owner.isAccountContextCurrent(version)) {
        _showToast(
          context,
          error is AccountException ? error.message : '未能完成清空，请刷新后重试',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.history.length),
      builder: (context, state) {
        final count = state.history.length;
        return AppChrome(
          active: ChromeDestination.history,
          showSearch: false,
          title: '历史记录',
          onBack: () => safeNavigateBack(context),
          trailing: count == 0
              ? null
              : IconButton(
                  tooltip: '清空历史',
                  onPressed: () => _confirmClear(context, ref),
                  icon: const Icon(Icons.delete_outline),
                ),
          rightRail: const _ProfileRightRail(),
          child: Padding(
            padding: AppLayout.isWindows(context)
                ? context.pagePadding
                : const EdgeInsets.fromLTRB(24, 6, 0, 120),
            child: count == 0
                ? const EmptyState(
                    icon: Icons.inbox_outlined,
                    compact: true,
                    title: '还没有观看记录',
                    message: '从详情页播放任意一集后，这里会记录番剧和集数。',
                  )
                : _entryList<LibraryEntry>(
                    count: count,
                    title: '全部历史',
                    subtitle: '$count 条观看记录，点击任意记录继续播放',
                    icon: Icons.history_rounded,
                    entries: (s) => s.history,
                    row: (entry) => _HistoryListTile(entry: entry),
                  ),
          ),
        );
      },
    );
  }
}

Widget _entryList<T extends Object>({
  required int count,
  required String title,
  required String subtitle,
  required IconData icon,
  required List<T> Function(AnimeState) entries,
  required Widget Function(T) row,
}) {
  final heading = AppPanel(
    child: SectionTitle(title: title, subtitle: subtitle, icon: icon),
  );
  return ListView.separated(
    itemCount: count + 1,
    separatorBuilder: (context, index) => const SizedBox(height: 10),
    itemBuilder: (context, index) {
      if (index == 0) return heading;
      return _watchField((s) => entries(s).elementAtOrNull(index - 1), row);
    },
  );
}

class _HistoryListTile extends StatelessWidget {
  const _HistoryListTile({required this.entry});
  final LibraryEntry entry;
  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final resume = historyPlaybackAction(context, entry);
    return InkWell(
      key: resume.key,
      onTap: resume.play,
      borderRadius: BorderRadius.circular(8),
      child: AppPanel(
        padding: const EdgeInsets.all(12),
        child: _historyProgressRow(
          context,
          subject: entry.subject,
          title: entry.subject.title,
          posterTitle: entry.title,
          caption: [
            entry.episode?.displayTitle ?? '详情页',
            if (entry.note.isNotEmpty) entry.note,
            _formatDateTime(entry.updatedAt),
          ].join(' · '),
          progress: entry.playbackProgress,
          color: primary,
          trailing: Icon(Icons.play_arrow_rounded, color: primary),
        ),
      ),
    );
  }
}

typedef ResetRecommendationPreferencesCallback = Future<void> Function();

Widget _preferences<T>(
  WidgetRef ref,
  String title,
  T Function(AnimeState) read,
  List<Widget> Function(PageAccount, T) children, {
  Widget? Function(PageAccount, T)? action,
}) => AsyncAnimeGate(
  select: (state) => (state.accountSession, read(state)),
  builder: (context, state) {
    final account = PageAccount(ref);
    final value = read(state);
    return _ProfileScaffold(
      title: title,
      action: action?.call(account, value),
      child: ListView(
        key: account.key,
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 120),
        children: children(account, value),
      ),
    );
  },
);

class HomeSettingsPage extends ConsumerWidget {
  const HomeSettingsPage({
    super.key,
    this.onResetRecommendationPreferences,
    this.readCoverUsage = animeCoverUsage,
    this.clearCovers = clearAnimeCovers,
  });

  final Future<({int count, int bytes})> Function() readCoverUsage;
  final Future<void> Function() clearCovers;

  final ResetRecommendationPreferencesCallback?
  onResetRecommendationPreferences;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _preferences(
    ref,
    '主页设置',
    (state) => state.homePreferences,
    (account, prefs) => [
      SettingsCard(
        children: [
          SettingsSwitchRow(
            title: '个性化推荐',
            subtitle: '结合观看、追番和收藏习惯调整首页与分类排序',
            value: prefs.personalizedRecommendations,
            onChanged: (value) {
              final live = account.current?.homePreferences;
              if (live != null) {
                account.controller.updateHomePreferences(
                  live.copyWith(personalizedRecommendations: value),
                );
              }
            },
          ),
          SettingsActionRow(
            key: const ValueKey('reset_recommendation_preferences'),
            icon: Icons.restart_alt_rounded,
            title: '重置推荐偏好',
            subtitle: onResetRecommendationPreferences == null
                ? '暂不可用'
                : '清除已学习的兴趣与展示记录，不会删除观看历史、收藏或追番',
            onTap: onResetRecommendationPreferences == null
                ? null
                : () =>
                      _confirmResetRecommendationPreferences(context, account),
          ),
        ],
      ),
      if (!kIsWeb) ...[
        const SizedBox(height: 12),
        SettingsCard(
          children: [
            SettingsSwitchRow(
              title: '预加载番剧封面',
              subtitle: '停下滚动后，提前加载下一屏。关闭可节省流量。',
              value: prefs.preloadAnimeCovers,
              onChanged: (value) {
                final live = account.current?.homePreferences;
                if (live != null) {
                  account.controller.updateHomePreferences(
                    live.copyWith(preloadAnimeCovers: value),
                  );
                }
              },
            ),
            _AnimeCoverStorage(
              key: account.key,
              account: account,
              read: readCoverUsage,
              clear: clearCovers,
            ),
          ],
        ),
      ],
    ],
  );

  Future<void> _confirmResetRecommendationPreferences(
    BuildContext context,
    PageAccount account,
  ) async {
    final confirmed = await confirmAction(
      context,
      title: '重置推荐偏好？',
      message: '将清除推荐系统已学习的兴趣和展示记录，不会删除观看历史、收藏或追番。',
      confirm: '确认重置',
      confirmKey: const ValueKey('confirm_reset_recommendation_preferences'),
    );
    if (!confirmed || account.current == null) return;
    await onResetRecommendationPreferences!();
    if (context.mounted && account.current != null) {
      _showToast(context, '推荐偏好已重置');
    }
  }
}

class _AnimeCoverStorage extends StatefulWidget {
  const _AnimeCoverStorage({
    super.key,
    required this.account,
    required this.read,
    required this.clear,
  });
  final PageAccount account;
  final Future<({int count, int bytes})> Function() read;
  final Future<void> Function() clear;

  @override
  State<_AnimeCoverStorage> createState() => _AnimeCoverStorageState();
}

class _AnimeCoverStorageState extends State<_AnimeCoverStorage> {
  late var _usage = widget.read();
  bool _busy = false;

  Future<void> _confirm() async {
    if (_busy) return;
    final owner = widget.account;
    setState(() => _busy = true);
    try {
      final confirmed = await confirmAction(
        context,
        title: '清理番剧封面缓存？',
        message: '本机各账号共用的番剧封面将按需重新下载。观看记录、追番、下载的视频和其他图片都会保留。',
        confirm: '清理封面',
        confirmKey: const ValueKey('confirm-clear-anime-covers'),
      );
      if (!mounted || !confirmed || owner.current == null) return;
      await widget.clear();
      if (mounted && owner.current != null) {
        _usage = widget.read();
        _showToast(context, '已清理番剧封面缓存');
      }
    } on Exception {
      if (mounted && owner.current != null) {
        _usage = widget.read();
        _showToast(context, '未能清理全部封面，请稍后重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _usage,
    builder: (context, result) {
      final usage = result.data;
      final ready = result.connectionState == ConnectionState.done;
      final size = usage == null || usage.bytes == 0
          ? ''
          : usage.bytes < 10000
          ? '不到 0.01 MB'
          : '${(usage.bytes / 1000000).toStringAsFixed(2)} MB';
      return SettingsActionRow(
        icon: Icons.image_outlined,
        title: '番剧封面缓存',
        subtitle: result.hasError
            ? '暂时无法读取，点击重试'
            : !ready || usage == null
            ? '正在统计…'
            : usage.count == 0
            ? '暂无缓存'
            : '${usage.count} 张 · $size · 点击清理',
        onTap: _busy || !ready
            ? null
            : result.hasError
            ? () => setState(() => _usage = widget.read())
            : usage != null && usage.count > 0
            ? _confirm
            : null,
      );
    },
  );
}

class AppearanceSettingsPage extends ConsumerWidget {
  const AppearanceSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.appearance),
      builder: (context, state) {
        final settings = state.appearance;
        final account = PageAccount(ref);
        final scheme = Theme.of(context).colorScheme;
        final dark = Theme.of(context).brightness == Brightness.dark;

        Future<void> save(
          AppearanceSettings Function(AppearanceSettings) edit,
        ) async {
          final current = account.current?.appearance;
          if (current != null) {
            await account.controller.updateAppearance(edit(current));
          }
        }

        Widget toggle(
          String title,
          String subtitle,
          bool enabled,
          AppearanceSettings Function(AppearanceSettings, bool) edit, {
          bool? ripple,
        }) => Builder(
          builder: (row) => SettingsSwitchRow(
            title: title,
            subtitle: subtitle,
            value: enabled,
            onChanged: (value) {
              AppearanceSettings change(AppearanceSettings s) => edit(s, value);
              final next = change(settings);
              final target = ripple == null
                  ? next.followSystem
                        ? MediaQuery.platformBrightnessOf(row) ==
                              Brightness.dark
                        : next.darkMode
                  : dark;
              if (ripple ?? target != dark) {
                ThemeRippleHost.runIfAvailable(
                  row,
                  origin: ThemeRippleHost.switchCenterOf(row),
                  accentColor: ThemeRippleHost.accentColorFor(
                    next,
                    dark: target,
                  ),
                  nextIsDark: target,
                  applyChange: () => save(change),
                );
              } else {
                save(change);
              }
            },
          ),
        );

        Widget heading(String text) => Text(
          text,
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        );

        return AppChrome(
          active: ChromeDestination.settings,
          title: '外观与主题',
          showSearch: false,
          onBack: () => safeNavigateBack(context, fallbackRoute: '/settings'),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                key: account.key,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
                children: [
                  ZelunaAccentColorPicker(
                    settings: settings,
                    onChanged: (value) => save(
                      (s) => s.copyWith(
                        accentMode: value.accentMode,
                        accentColorValue: value.accentColorValue,
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  Divider(
                    height: 1,
                    color: scheme.outlineVariant.withValues(alpha: 0.7),
                  ),
                  const SizedBox(height: 18),
                  heading('明暗与画布'),
                  const SizedBox(height: 10),
                  SettingsCard(
                    children: [
                      toggle(
                        '跟随系统',
                        '自动跟随系统的深色或浅色模式',
                        settings.followSystem,
                        (s, v) => s.copyWith(followSystem: v),
                      ),
                      toggle(
                        '深色模式',
                        '深色界面更适合长时间追番观影',
                        settings.darkMode,
                        (s, v) => s.copyWith(followSystem: false, darkMode: v),
                      ),
                      toggle(
                        '纯黑 OLED 深色',
                        '深色画布使用纯黑 #000000，更省电、对比更纯粹',
                        settings.pureBlackOled,
                        (s, v) => s.copyWith(pureBlackOled: v),
                        ripple: dark,
                      ),
                      if (!settings.isMonochrome)
                        toggle(
                          '表面微染主题色',
                          '给页面卡片轻微混入当前强调色，关闭则保持纯黑白中性底色',
                          settings.tintedSurfaces,
                          (s, v) => s.copyWith(tintedSurfaces: v),
                          ripple: true,
                        ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  heading('布局与动效'),
                  const SizedBox(height: 10),
                  SettingsCard(
                    children: [
                      toggle(
                        '紧凑列表',
                        '缩小行距与卡片间距，一屏显示更多内容',
                        settings.compactMode,
                        (s, v) => s.copyWith(compactMode: v),
                        ripple: false,
                      ),
                      toggle(
                        '减少动效',
                        '降低页面切换与缩放动画强度',
                        settings.reduceMotion,
                        (s, v) => s.copyWith(reduceMotion: v),
                        ripple: false,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class DanmakuSettingsPage extends ConsumerWidget {
  const DanmakuSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => _preferences(
    ref,
    '弹幕设置',
    (state) => state.danmaku,
    (account, settings) => [
      DanmakuDisplayControls(
        settings: settings,
        onChanged: (next) async {
          if (account.current != null) {
            await account.controller.updateDanmaku(next);
          }
        },
      ),
      const SizedBox(height: 12),
      Form(
        child: SettingsCard(
          children: [
            SizedBox(
              height: 78,
              child: TextFormField(
                initialValue: settings.blockKeywords.join('，'),
                decoration: const InputDecoration(labelText: '屏蔽词，用逗号分隔'),
                onSaved: (text) {
                  final live = account.current?.danmaku;
                  if (live == null) return;
                  final keywords = (text ?? '')
                      .split(RegExp(r'[,，\n]'))
                      .map((item) => item.trim())
                      .where((item) => item.isNotEmpty)
                      .toList();
                  account.controller.updateDanmaku(
                    live.copyWith(blockKeywords: keywords),
                  );
                  _showToast(context, '屏蔽词已保存');
                },
              ),
            ),
            Builder(
              builder: (context) => SettingsActionRow(
                icon: Icons.save_outlined,
                title: '保存屏蔽词',
                onTap: Form.of(context).save,
              ),
            ),
          ],
        ),
      ),
    ],
  );
}

class MiscSettingsPage extends ConsumerWidget {
  const MiscSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => _preferences(
    ref,
    '其他设置',
    (state) => state.misc,
    (account, settings) => [
      SettingsCard(
        children: [
          SettingsSwitchRow(
            title: '播放时保持屏幕常亮',
            subtitle: '播放期间屏幕不会自动息屏',
            value: settings.keepScreenOn,
            onChanged: (value) {
              final live = account.current?.misc;
              if (live != null) {
                account.controller.updateMisc(
                  live.copyWith(keepScreenOn: value),
                );
              }
            },
          ),
          const SettingsReadonlyRow(title: '视频下载', value: '支持常见格式的视频下载'),
          SettingsActionRow(
            title: '应用更新',
            subtitle: '检查版本、下载安装包与更新设置',
            icon: Icons.system_update,
            onTap: () => context.push('/profile/version'),
          ),
          const SettingsReadonlyRow(title: '崩溃报告', value: '当前不上传隐私日志'),
        ],
      ),
    ],
  );
}

class VersionInfoPage extends ConsumerStatefulWidget {
  const VersionInfoPage({super.key});

  @override
  ConsumerState<VersionInfoPage> createState() => _VersionInfoPageState();
}

class _VersionInfoPageState extends ConsumerState<VersionInfoPage> {
  final _info = PackageInfo.fromPlatform();
  Timer? _tapTimeout;
  int _taps = 0;

  void _reset() {
    _tapTimeout?.cancel();
    _tapTimeout = null;
    _taps = 0;
  }

  void _tapVersion() {
    if (ModalRoute.isCurrentOf(context) == false) return;
    if (++_taps < 5) {
      _tapTimeout?.cancel();
      _tapTimeout = Timer(const Duration(milliseconds: 1200), _reset);
      return;
    }
    _reset();
    final account = PageAccount(ref);
    if (account.current == null) return;
    showDialog<void>(
      context: context,
      builder: (_) => _CatalogOptionsDialog(account: account),
    );
  }

  @override
  void dispose() {
    _reset();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      animeControllerProvider.select(
        (v) => v.value?.accountSession.current?.id,
      ),
      (_, _) => _reset(),
    );
    return _ProfileScaffold(
      title: '版本信息',
      onTitleTap: _tapVersion,
      child: FutureBuilder<PackageInfo>(
        future: _info,
        builder: (context, snapshot) {
          final info = snapshot.data;
          return ListView(
            padding: const EdgeInsets.fromLTRB(8, 12, 8, 120),
            children: [
              SettingsCard(
                children: [
                  SettingsReadonlyRow(
                    title: '应用',
                    value: info?.appName ?? 'Zeluna',
                  ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    excludeFromSemantics: true,
                    onTap: _tapVersion,
                    child: SettingsReadonlyRow(
                      title: '版本',
                      value: info == null ? '读取中…' : 'v${info.version}',
                    ),
                  ),
                  const SettingsReadonlyRow(
                    title: '内容资料',
                    value: '番剧 / 剧集 / 电影',
                  ),
                  const SettingsReadonlyRow(
                    title: '播放能力',
                    value: '在线播放 / 网络视频 / 本地文件',
                  ),
                  const SettingsReadonlyRow(
                    title: '播放器',
                    value: '进度条、倍速、弹幕与全屏控制',
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const AppUpdateCard(),
            ],
          );
        },
      ),
    );
  }
}

class _CatalogOptionsDialog extends ConsumerStatefulWidget {
  const _CatalogOptionsDialog({required this.account});
  final PageAccount account;

  @override
  ConsumerState<_CatalogOptionsDialog> createState() =>
      _CatalogOptionsDialogState();
}

class _CatalogOptionsDialogState extends ConsumerState<_CatalogOptionsDialog> {
  bool _saving = false;

  Future<void> _toggle(bool enabled) async {
    final account = widget.account;
    if (_saving || account.current == null) return;
    setState(() => _saving = true);
    try {
      if (enabled) {
        final accepted = await confirmAction(
          context,
          title: '开启扩展索引？',
          message: '扩展范围包含仅限成年人观看的动画、电影和剧集。开启后，可在搜索、推荐和历史记录中查看并播放这些作品。',
          confirm: '我已满 18 岁，确认开启',
        );
        if (!accepted || !mounted || account.current == null) return;
      }
      await account.controller.setShowRestrictedContent(enabled);
    } catch (_) {
      if (mounted && account.current != null) {
        _showToast(context, enabled ? '开启失败，请重试' : '本次已关闭，设置保存失败，请重试');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(
      animeControllerProvider.select(
        (v) => v.value?.showRestrictedContent == true,
      ),
    );
    return AlertDialog(
      scrollable: true,
      title: const Text('资料选项'),
      contentPadding: const EdgeInsets.fromLTRB(14, 12, 14, 0),
      content: SizedBox(
        width: 320,
        child: SettingsSwitchRow(
          title: '扩展索引',
          subtitle: '仅对本机当前账号生效',
          value: enabled,
          onChanged: _saving || widget.account.current == null ? null : _toggle,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    );
  }
}

class FeedbackPage extends ConsumerWidget {
  const FeedbackPage({super.key, this.subject});
  final AnimeSubject? subject;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _preferences(
    ref,
    '问题反馈',
    (state) => state.feedbacks,
    (account, feedbacks) => [
      _FeedbackEditor(account: account, subject: subject),
      const SizedBox(height: 14),
      if (feedbacks.isEmpty)
        const EmptyState(
          icon: Icons.inbox_outlined,
          compact: true,
          title: '还没有反馈记录',
          message: '提交后会保存在本地，方便你后续整理问题。',
        )
      else
        for (final item in feedbacks) _FeedbackTile(item: item),
    ],
    action: (account, feedbacks) => feedbacks.isEmpty
        ? null
        : IconButton(
            tooltip: '清空',
            onPressed: () {
              if (account.current != null) {
                account.controller.clearLibrary('feedbacks');
              }
            },
            icon: const Icon(Icons.delete_outline),
          ),
  );
}

class _FeedbackEditor extends StatefulWidget {
  const _FeedbackEditor({required this.account, required this.subject});
  final PageAccount account;
  final AnimeSubject? subject;

  @override
  State<_FeedbackEditor> createState() => _FeedbackEditorState();
}

class _FeedbackEditorState extends State<_FeedbackEditor> {
  bool _saving = false;
  final _title = TextEditingController();
  final _content = TextEditingController();

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SettingsCard(
    children: [
      SizedBox(
        height: 74,
        child: TextField(
          controller: _title,
          decoration: const InputDecoration(labelText: '标题'),
        ),
      ),
      SizedBox(
        height: 112,
        child: TextField(
          controller: _content,
          maxLines: 3,
          decoration: const InputDecoration(labelText: '反馈内容'),
        ),
      ),
      SettingsActionRow(
        icon: Icons.archive_outlined,
        title: '保存到本地反馈箱',
        subtitle: widget.subject == null
            ? '不会联网发送'
            : '关联：${widget.subject!.title}',
        onTap: _saving ? null : _submit,
      ),
    ],
  );

  Future<void> _submit() async {
    final account = widget.account;
    if (_saving || account.current == null) return;
    final title = _title.text;
    final content = _content.text;
    if (content.trim().isEmpty) {
      _showToast(context, '先写一点反馈内容');
      return;
    }
    setState(() => _saving = true);
    try {
      await account.controller.submitFeedback(
        title: title,
        content: content,
        subject: widget.subject,
      );
      if (!mounted || account.current == null) return;
      if (title == _title.text && content == _content.text) {
        _title.clear();
        _content.clear();
      }
      _showToast(context, '已保存到本地反馈箱');
    } catch (_) {
      if (mounted && account.current != null) _showToast(context, '保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

class _ProfileScaffold extends StatelessWidget {
  const _ProfileScaffold({
    required this.title,
    required this.child,
    this.onTitleTap,
    this.action,
  });

  final String title;
  final Widget child;
  final VoidCallback? onTitleTap;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    void back() => safeNavigateBack(context, fallbackRoute: '/settings');
    if (AppLayout.isWindows(context)) {
      return AppChrome(
        title: title,
        onWindowsTitleTap: onTitleTap,
        active: ChromeDestination.settings,
        showSearch: false,
        onBack: back,
        trailing: action,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: AppLayout.windowsGutter(context) - 8,
          ),
          child: child,
        ),
      );
    }
    final label = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.titleLarge?.copyWith(
        color: context.ink,
        fontWeight: FontWeight.w700,
      ),
    );
    final header = SizedBox(
      height: 48,
      child: Row(
        children: [
          IconButton(onPressed: back, icon: const Icon(Icons.arrow_back)),
          Expanded(
            child: onTitleTap == null
                ? label
                : Align(
                    alignment: Alignment.centerLeft,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      excludeFromSemantics: true,
                      onTap: onTitleTap,
                      child: Align(
                        widthFactor: 1,
                        alignment: Alignment.centerLeft,
                        child: label,
                      ),
                    ),
                  ),
          ),
          ?action,
          const SizedBox(width: 8),
        ],
      ),
    );
    final body = Stack(
      children: [
        Column(
          children: [
            header,
            Expanded(child: child),
          ],
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 28,
          child: Center(child: BackPill(onBack: back)),
        ),
      ],
    );
    return Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            if (MediaQuery.sizeOf(context).width >= 980)
              const _ProfileMiniRail(),
            Expanded(child: body),
          ],
        ),
      ),
    );
  }
}

class _ProfileMiniRail extends StatelessWidget {
  const _ProfileMiniRail();
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 72,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(right: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Column(
        children: [
          const SizedBox(height: 12),
          for (final item in const [
            ChromeDestination.home,
            ChromeDestination.anime,
            ChromeDestination.favorite,
            ChromeDestination.settings,
          ])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: IconButton(
                tooltip: item.label,
                onPressed: () => context.go(item.route),
                icon: Icon(
                  item.icon,
                  color: item == ChromeDestination.settings
                      ? scheme.primary
                      : context.inkMuted,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _LibraryTile extends StatelessWidget {
  const _LibraryTile({
    super.key,
    required this.entry,
    required this.onTap,
    required this.trailingIcon,
    this.status,
  });

  final LibraryEntry entry;
  final VoidCallback onTap;
  final IconData trailingIcon;
  final FollowingUpdateStatus? status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(
          color: status?.hasUpdates == true
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              SizedBox(
                width: 70,
                height: 106,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      PosterArt(
                        coverUrl: entry.subject.coverUrl,
                        title: entry.subject.title,
                        fit: BoxFit.cover,
                      ),
                      if (status?.shortBadge case final label?)
                        Positioned(
                          bottom: 4,
                          left: 4,
                          right: 4,
                          child: SmallBadge(
                            label: label,
                            compact: true,
                            active: status!.hasUpdates,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      status?.detailLabel.isNotEmpty == true
                          ? status!.detailLabel
                          : entry.note.isEmpty
                          ? entry.subject.year
                          : entry.note,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: status?.hasUpdates == true
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                        fontWeight: status?.hasUpdates == true
                            ? FontWeight.w700
                            : null,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _formatDateTime(entry.updatedAt).split(' ').first,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Icon(trailingIcon, color: scheme.onSurfaceVariant, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeedbackTile extends StatelessWidget {
  const _FeedbackTile({required this.item});

  final LocalFeedback item;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(7),
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.title,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: context.ink,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                item.content,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.inkMuted),
              ),
              const SizedBox(height: 6),
              Text(
                [
                  if (item.subject != null) item.subject!.title,
                  _formatDateTime(item.createdAt),
                ].join(' · '),
                style: TextStyle(color: context.inkMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _formatDateTime(DateTime date) {
  if (date.millisecondsSinceEpoch <= 0) return '未知时间';
  String two(int value) => value.toString().padLeft(2, '0');
  return '${date.year}-${two(date.month)}-${two(date.day)} ${two(date.hour)}:${two(date.minute)}';
}

class _DownloadPlayButton extends ConsumerStatefulWidget {
  const _DownloadPlayButton({required this.task});

  final MediaDownloadTask task;

  @override
  ConsumerState<_DownloadPlayButton> createState() =>
      _DownloadPlayButtonState();
}

class _DownloadPlayButtonState extends ConsumerState<_DownloadPlayButton> {
  bool _checking = false;

  @override
  Widget build(BuildContext context) {
    final account = PageAccount(ref);
    final task = widget.task;
    return IconButton(
      tooltip: task.verificationPending ? '校验并播放' : '播放本地文件',
      onPressed: _checking ? null : () => _play(account, task),
      icon: _checking
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.play_arrow_rounded),
    );
  }

  Future<void> _play(PageAccount account, MediaDownloadTask original) async {
    if (_checking || account.current == null) return;
    var task = original;
    final controller = account.controller;
    if (task.verificationPending) {
      setState(() => _checking = true);
      final checked = await controller.verifyForPlayback(task);
      if (!mounted) return;
      setState(() => _checking = false);
      if (task.id != widget.task.id || account.current == null) return;
      if (checked == null) {
        _showToast(context, '暂时无法校验本地文件，请稍后重试');
        return;
      }
      task = checked;
    }
    final state = account.current;
    if (state == null ||
        !state.offlineTasks.any(
          (t) => identical(t, task) || identical(t, original),
        ) ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final line = task.localPlaybackLine;
    if (line == null) {
      _showToast(context, task.message.isEmpty ? '本地文件尚不可播放' : task.message);
      return;
    }
    final historyEntry = state.history
        .where((entry) => sameSubjectIdentity(entry.subject, task.subject))
        .firstOrNull;
    context.push(
      '/player',
      extra: PlaySessionRequest(
        subject: task.subject,
        episodes: [task.episode],
        episode: task.episode,
        initialLine: line,
        inventoryScope: controller.playbackInventoryScope,
        offlineOnly: true,
        resumePosition:
            historyEntry?.resumePositionFor(task.episode) ?? Duration.zero,
      ),
    );
  }
}

Future<bool> _confirmRemoveDownload(
  BuildContext context,
  MediaDownloadTask task,
) async {
  return confirmAction(
    context,
    title: task.hasLocalDownload ? '删除本地文件？' : '移除下载任务？',
    message: task.hasLocalDownload
        ? '将删除“${task.subject.title} · ${_episodeLabel(task.episode)}”的本地视频文件，此操作无法撤销。'
        : '将移除“${task.subject.title} · ${_episodeLabel(task.episode)}”并清理未完成的临时文件。',
    confirm: '确认删除',
    cancel: '保留',
  );
}

String _downloadSizeText(MediaDownloadTask task) {
  if (task.status == MediaDownloadTaskStatus.completed) {
    return _downloadBytesLabel(
      task.downloadedBytes > 0 ? task.downloadedBytes : task.totalBytes,
    );
  }
  final downloaded = _downloadBytesLabel(task.downloadedBytes);
  final percent = task.totalUnits > 0
      ? '${(task.completedUnits / task.totalUnits * 100).round()}%'
      : null;
  if (task.totalBytes <= 0) {
    return percent == null ? downloaded : '$percent · $downloaded';
  }
  final bytes = '$downloaded / ${_downloadBytesLabel(task.totalBytes)}';
  if (percent != null) {
    return '$percent · $bytes';
  }
  return bytes;
}

String _downloadBytesLabel(int bytes) {
  if (bytes <= 0) return '0 KB';
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024).toStringAsFixed(1)} KB';
}

void _openDetail(BuildContext context, AnimeSubject subject) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute(builder: (context) => DetailPage(subject: subject)));
}

void _scrollToHistory(BuildContext context) {
  final target = AppChrome.profileHistorySectionKey.currentContext;
  if (target == null) {
    context.go('/profile');
    return;
  }
  Scrollable.ensureVisible(
    target,
    duration: const Duration(milliseconds: 280),
    curve: Curves.easeOutCubic,
    alignment: 0.08,
  );
}

double? _entryProgress(LibraryEntry entry) => entry.playbackProgress;

bool _isFinishedEntry(LibraryEntry entry) {
  final total = entry.subject.totalEpisodes;
  final number = entry.episode?.number ?? 0;
  return total > 0 && number >= total;
}

void _showToast(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}
