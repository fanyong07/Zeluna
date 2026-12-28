import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb, mapEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../accounts/local_account_repository.dart';
import '../app/anime_app.dart';
import '../catalog/catalog_detail.dart';
import '../catalog/catalog_page.dart';
import '../data/anime_controller.dart';
import '../downloads/download_network_guard.dart';
import '../data/media_download_task.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/subject_content_type.dart';
import '../downloads/download_controller.dart';
import '../library/following_update_tracker.dart';
import '../rules/bundled_community_subscriptions.dart';
import '../settings/settings_page.dart' show SettingsLinks;
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_interactions.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/settings_navigation.dart';
import '../shared_ui/poster_card.dart';
import '../shared_ui/settings_ui.dart';
import '../shared_ui/danmaku_display_controls.dart';
import '../sync/sync_controller.dart';
import '../theme/accent_color_picker.dart';
import '../theme/theme_ripple_transition.dart';
import '../updates/app_update_card.dart';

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
        final gap = SizedBox(height: compact ? 14 : 18);
        return AppChrome(
          active: ChromeDestination.favorite,
          showSearch: false,
          title: '个人中心',
          onBack: () => safeNavigateBack(context),
          compactAction: AppIconButton(
            icon: Icons.settings_outlined,
            tooltip: '系统设置',
            onPressed: () => context.push('/settings'),
          ),
          rightRail: const _ProfileRightRail(profile: true),
          child: CustomScrollView(
            controller: _scrollController,
            slivers: [
              SliverPadding(
                padding: AppLayout.isWindows(context)
                    ? context.pagePadding
                    : EdgeInsets.fromLTRB(
                        compact ? 14 : 24,
                        compact ? 4 : 8,
                        compact ? 14 : 20,
                        120,
                      ),
                sliver: SliverMainAxisGroup(
                  slivers: [
                    SliverList.list(
                      children: [
                        const _ProfileBanner(),
                        gap,
                        const _ProfilePlaylistSection(),
                        gap,
                        const _ProfileShortcutSection(),
                        gap,
                      ],
                    ),
                    _HistoryStrip(
                      key: ValueKey(state.accountSession.current?.id),
                    ),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.only(top: compact ? 14 : 18),
                        child: const RepaintBoundary(child: _DownloadStrip()),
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

class _ProfileBanner extends ConsumerWidget {
  const _ProfileBanner();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final header = ref.watch(
      animeControllerProvider.select((value) {
        final state = value.value;
        if (state == null) return null;
        return (
          profile: state.profile,
          account: state.accountSession.current,
          hero: state.homeFeed.hero,
          counts: _profileCounts(state),
        );
      }),
    );
    if (header == null) return const SizedBox.shrink();
    final (:profile, :account, :hero, :counts) = header;
    final compact = MediaQuery.sizeOf(context).width < 760;
    final text = Theme.of(context).textTheme;
    TextStyle? primary(TextStyle? style) => style?.copyWith(
      color: AppColors.theaterInk,
      fontWeight: FontWeight.w900,
    );
    Widget metric(String label, int value) {
      final children = [
        Text(
          '$value',
          style: primary(compact ? text.titleMedium : text.headlineSmall),
        ),
        compact ? const SizedBox(width: 5) : const SizedBox(height: 4),
        Text(
          label,
          style: (compact ? text.labelSmall : text.bodySmall)?.copyWith(
            color: AppColors.theaterMuted,
          ),
        ),
      ];
      return compact
          ? Row(mainAxisSize: MainAxisSize.min, children: children)
          : Padding(
              padding: const EdgeInsets.only(left: 22),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: children,
              ),
            );
    }

    final metrics = [
      metric('追番', counts.following),
      metric('收藏', counts.favorites),
      metric('历史', counts.history),
    ];
    return AppPanel(
      padding: EdgeInsets.zero,
      radius: AppRadius.xl,
      borderColor: AppColors.primary.withValues(alpha: 0.28),
      elevated: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.xl),
        child: Stack(
          children: [
            Positioned.fill(
              child: PosterArt(
                coverUrl: hero.bannerUrl,
                fallbackCoverUrl: hero.coverUrl,
                title: profile.nickname,
              ),
            ),
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: AppOverlays.heroLeadingSoft,
                ),
              ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topRight,
                    end: Alignment.bottomLeft,
                    colors: [
                      AppColors.primary.withValues(alpha: 0.20),
                      Colors.transparent,
                      AppColors.cyan.withValues(alpha: 0.14),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(compact ? 18 : 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(2.5),
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: AppGradients.brand,
                          boxShadow: AppShadows.primaryGlow,
                        ),
                        child: CircleAvatar(
                          radius: compact ? 30 : 42,
                          backgroundColor: AppColors.panel,
                          child: Text(
                            profile.avatarText,
                            style: primary(
                              compact ? text.headlineSmall : text.displaySmall,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(width: compact ? 14 : 22),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              spacing: 8,
                              children: [
                                Flexible(
                                  child: Text(
                                    profile.nickname,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: primary(
                                      compact
                                          ? text.titleLarge
                                          : text.headlineMedium,
                                    ),
                                  ),
                                ),
                                _accountBadge(text, account != null),
                              ],
                            ),
                            SizedBox(height: compact ? 5 : 8),
                            Text(
                              account != null
                                  ? 'UID ${profile.uid} · ${account.email}'
                                  : '游客空间 · 登录后可使用云端同步收藏与历史',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: AppColors.theaterMuted,
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                          ],
                        ),
                      ),
                      if (!compact) ...metrics,
                    ],
                  ),
                  if (compact) ...[
                    const SizedBox(height: 14),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.44),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.12),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          children: metrics,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _accountBadge(TextTheme text, bool signedIn) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: signedIn
            ? AppColors.primary.withValues(alpha: 0.28)
            : Colors.white.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: signedIn
              ? AppColors.primary2.withValues(alpha: 0.55)
              : Colors.white.withValues(alpha: 0.22),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (signedIn) ...[
              const Icon(
                Icons.cloud_done_rounded,
                size: 12,
                color: Colors.white,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              signedIn ? '云端账号' : '游客',
              style: text.labelSmall?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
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

// sameSubjectIdentity accepts either the stable key or a source-scoped
// current/legacy ID. An earlier alias must win over a later exact key.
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
    return earliest < history.length ? history[earliest] : null;
  };
});

class _ProfilePlaylistSection extends ConsumerWidget {
  const _ProfilePlaylistSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entries =
        ref.watch(animeControllerProvider.select((v) => v.value?.following)) ??
        const <LibraryEntry>[];
    final compact = MediaQuery.sizeOf(context).width < 760;
    return AppPanel(
      child: Column(
        children: [
          SectionTitle(
            title: '我的追番',
            action: entries.isEmpty
                ? null
                : TextButton(
                    onPressed: () => context.push('/profile/following'),
                    child: Text('全部 ${entries.length} ›'),
                  ),
          ),
          SizedBox(height: compact ? 10 : 14),
          if (entries.isEmpty)
            const _InlineEmpty('还没有追番，在详情页点击“追番”后会显示在这里')
          else
            SizedBox(
              height: compact ? 124 : 150,
              child: HorizontalScrollStrip(
                builder: (context, controller) => ListView.separated(
                  controller: controller,
                  scrollDirection: Axis.horizontal,
                  itemBuilder: (context, index) => Consumer(
                    builder: (context, ref, _) {
                      final entry = entries[index];
                      final tracker = ref.watch(followingUpdateTrackerProvider);
                      final status = ref.watch(
                        _historyLookup.select(
                          (get) =>
                              tracker.statusForEntry(entry, get(entry.subject)),
                        ),
                      );
                      return _ProfilePreview.following(entry, status);
                    },
                  ),
                  separatorBuilder: (context, index) =>
                      const SizedBox(width: 12),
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
    : following = status;
  const _ProfilePreview.history(this.entry) : following = null;

  final LibraryEntry entry;
  final FollowingUpdateStatus? following;

  @override
  Widget build(BuildContext context) {
    final status = following;
    final inHistory = status == null;
    final progress = inHistory ? _entryProgress(entry) : null;
    final theme = Theme.of(context);
    final heading = inHistory
        ? theme.textTheme.labelLarge
        : theme.textTheme.titleSmall;
    final inset = inHistory ? 10.0 : 12.0;
    final subject = entry.subject;
    final caption = inHistory
        ? entry.episode?.displayTitle ??
              (entry.note.isEmpty ? '详情页' : entry.note)
        : '已加入追番 · 打开详情';
    final radius = BorderRadius.circular(8);
    return SizedBox(
      width: inHistory
          ? 190
          : (MediaQuery.sizeOf(context).width < 760 ? 150 : 170),
      child: InkWell(
        onTap: inHistory
            ? () => playHistoryEntry(context, entry)
            : () => _openDetail(context, subject),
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
                  title: AppLayout.isWindows(context)
                      ? ''
                      : inHistory
                      ? entry.title
                      : subject.title,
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
                        maxLines: inHistory ? 1 : null,
                        overflow: inHistory ? TextOverflow.ellipsis : null,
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

class _ProfileShortcutSection extends ConsumerWidget {
  const _ProfileShortcutSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final summary = ref.watch(
      animeControllerProvider.select((value) {
        final state = value.value;
        if (state == null) return null;
        return (
          account: state.accountSession,
          rules: state.rulePlugins,
          appearance: state.appearance,
          counts: _profileCounts(state),
          offlineCount: state.offlineTasks.length,
        );
      }),
    );
    if (summary == null) return const SizedBox.shrink();
    final (:account, :rules, :appearance, :counts, :offlineCount) = summary;
    final scheme = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 760;
    final visibleCustomRuleCount = visibleUserRules(
      rules.customRules,
      repositories: rules.repositories,
    ).length;
    final visibleRepoCount = visibleUserRuleRepositories(
      rules.repositories,
    ).length;
    final sourceSummary = visibleRepoCount > 0 || visibleCustomRuleCount > 0
        ? '$visibleRepoCount 个订阅 · $visibleCustomRuleCount 条自定义'
        : '管理自定义播放来源';
    final links = SettingsLinks.profile(context);
    final mediaSourceTiles = [
      links.rules(sourceSummary),
      if (!kIsWeb) links.media(),
      links.open(),
    ];
    final libraryTiles = [
      links.tile(
        account.isSignedIn ? Icons.account_circle_rounded : Icons.login_rounded,
        '账号管理',
        account.isSignedIn ? '已登录' : '登录 / 注册',
        '/profile/account',
      ),
      links.tile(
        Icons.bookmark_rounded,
        '追番列表',
        '${counts.following}',
        '/profile/following',
        context.sakura,
      ),
      links.tile(
        Icons.favorite_rounded,
        '全部收藏',
        '${counts.favorites}',
        '/profile/favorites',
        context.sakura,
      ),
      if (!AppLayout.isWindows(context))
        SettingsShortcut(
          icon: Icons.history_rounded,
          accent: AppColors.cyan,
          title: '观看记录',
          value: '${counts.history}',
          onTap: () => _scrollToHistory(context),
        ),
      links.downloads(offlineCount),
    ];
    final preferenceTiles = [
      links.appearance(appearance),
      links.playback(),
      links.danmaku('过滤'),
      links.tile(
        Icons.settings_outlined,
        '系统设置',
        '在线服务 / 弹幕来源 / 全部设置',
        '/settings',
        AppColors.cyan,
      ),
      links.tile(
        Icons.system_update_outlined,
        '版本信息',
        '应用更新',
        '/profile/version',
        context.gold,
      ),
    ];

    final groups = [
      ('片源与媒体库', Icons.auto_awesome_rounded, mediaSourceTiles),
      ('我的内容', Icons.collections_bookmark_outlined, libraryTiles),
      ('偏好与系统', Icons.tune_rounded, preferenceTiles),
    ];
    Widget compactGroup(
      String title,
      IconData icon,
      List<SettingsShortcut> tiles,
    ) {
      return AppPanel(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionTitle(title: title, icon: icon),
            const SizedBox(height: 10),
            for (final (index, tile) in tiles.indexed) ...[
              if (index > 0)
                Divider(
                  height: 1,
                  indent: 52,
                  color: scheme.outlineVariant.withValues(alpha: 0.5),
                ),
              tile,
            ],
          ],
        ),
      );
    }

    Widget desktopGroup(String label, List<SettingsShortcut> tiles) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 8),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
          ),
          settingsGrid(tiles),
        ],
      );
    }

    final content = Column(
      crossAxisAlignment: compact
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      spacing: 12,
      children: [
        for (final (title, icon, tiles) in groups)
          if (compact)
            compactGroup(title, icon, tiles)
          else
            desktopGroup(title, tiles),
      ],
    );
    return compact
        ? content
        : AppPanel(padding: const EdgeInsets.all(16), child: content);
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
    Widget preview(BuildContext context, int index) => _watchField(
      (s) => s.history.elementAtOrNull(index),
      _ProfilePreview.history,
    );
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          title: '历史记录',
          action: count <= 6
              ? null
              : TextButton(
                  onPressed: () => setState(() => _expanded = !_expanded),
                  child: Text(_expanded ? '收起历史' : '全部历史 ›'),
                ),
        ),
        const SizedBox(height: 14),
      ],
    );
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
                      childAspectRatio: 1.92,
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
            if (count == 0)
              const _InlineEmpty('暂无观看历史')
            else
              SizedBox(
                height: 98,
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

class _DownloadStrip extends ConsumerWidget {
  const _DownloadStrip();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(
      animeControllerProvider.select((s) => s.value?.offlineTasks.length ?? 0),
    );
    return AppPanel(
      child: Column(
        children: [
          SectionTitle(
            title: '下载管理',
            action: TextButton(
              onPressed: () => context.push('/profile/offline'),
              child: Text('全部下载 ($count) ›'),
            ),
          ),
          const SizedBox(height: 14),
          if (count == 0)
            const _InlineEmpty('还没有下载任务')
          else
            for (var i = 0; i < 2 && i < count; i++)
              _watchField(
                (s) => s.offlineTasks.elementAtOrNull(i),
                (entry) => _DownloadRow(entry: entry),
              ),
        ],
      ),
    );
  }
}

Widget _mediaProgressRow(
  BuildContext context, {
  required AnimeSubject subject,
  required String title,
  required String caption,
  required double? progress,
  required Color color,
  required Widget trailing,
  String? posterTitle,
  String? status,
  bool preview = false,
}) {
  final detailed = status != null;
  final theme = Theme.of(context);
  final label = Text(
    title,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: (preview ? theme.textTheme.labelLarge : theme.textTheme.titleMedium)
        ?.copyWith(color: context.ink, fontWeight: FontWeight.w900),
  );
  return Row(
    crossAxisAlignment: detailed
        ? CrossAxisAlignment.start
        : CrossAxisAlignment.center,
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(preview ? 6 : 7),
        child: SizedBox(
          width: preview ? 82 : 116,
          height: preview ? 48 : 68,
          child: PosterArt(
            coverUrl: subject.bannerUrl,
            fallbackCoverUrl: subject.coverUrl,
            title: posterTitle ?? title,
          ),
        ),
      ),
      SizedBox(width: preview ? 12 : 14),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (detailed)
              Row(
                spacing: 10,
                children: [
                  Expanded(child: label),
                  Text(
                    status,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: color,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              )
            else
              label,
            SizedBox(height: preview ? 3 : 5),
            Text(
              caption,
              maxLines: detailed ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: context.inkMuted,
                height: detailed ? 1.35 : null,
                fontWeight: FontWeight.w700,
              ),
            ),
            // A null download fraction means the total is still unknown.
            if (preview || detailed || progress != null) ...[
              SizedBox(height: preview ? 7 : 10),
              LinearProgressIndicator(
                value: progress,
                minHeight: detailed ? 5 : 4,
                borderRadius: BorderRadius.circular(4),
                backgroundColor: theme.colorScheme.outlineVariant,
                color: color,
              ),
            ],
          ],
        ),
      ),
      if (!preview) SizedBox(width: detailed ? 8 : 12),
      trailing,
    ],
  );
}

double? _downloadProgress(MediaDownloadTask task) =>
    task.status == MediaDownloadTaskStatus.completed ? 1 : task.progress;

class _DownloadRow extends StatelessWidget {
  const _DownloadRow({required this.entry});
  final MediaDownloadTask entry;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: _mediaProgressRow(
      context,
      preview: true,
      subject: entry.subject,
      title: entry.title,
      caption: '${entry.statusLabel} · ${_downloadSizeText(entry)}',
      progress: _downloadProgress(entry),
      color: AppColors.primary,
      trailing: entry.hasLocalDownload
          ? _DownloadPlayButton(task: entry)
          : IconButton(
              tooltip: '查看下载任务',
              onPressed: () => context.push('/profile/offline'),
              icon: const Icon(Icons.chevron_right_rounded),
            ),
    ),
  );
}

class DownloadManagementPage extends ConsumerWidget {
  const DownloadManagementPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) =>
          (state.accountSession, state.misc, state.offlineTasks.length),
      builder: (context, state) {
        final count = state.offlineTasks.length;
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
                    120,
                  ),
            child: Column(
              children: [
                SwitchListTile(
                  key: const ValueKey('wifiOnlyDownloadSwitch'),
                  title: const Text('仅在 Wi-Fi 下缓存'),
                  value: state.misc.wifiOnlyCache,
                  onChanged: (value) => ref
                      .read(animeControllerProvider.notifier)
                      .updateMisc(state.misc.copyWith(wifiOnlyCache: value)),
                ),
                Expanded(
                  child: count == 0
                      ? const EmptyState(
                          icon: Icons.inbox_outlined,
                          compact: true,
                          title: '还没有下载任务',
                          message: '在详情页点击下载后，任务会显示在这里。',
                        )
                      : _entryList<MediaDownloadTask>(
                          count: count,
                          title: '全部下载',
                          subtitle: '$count 个下载任务，可在这里暂停、继续或删除',
                          icon: Icons.download_for_offline_outlined,
                          extra: _DownloadStoragePanel(
                            key: ValueKey((
                              state.accountSession.current?.id,
                              ref
                                  .read(animeControllerProvider.notifier)
                                  .accountContextVersion,
                            )),
                          ),
                          entries: (s) => s.offlineTasks,
                          row: (task) => _DownloadTaskCard(task: task),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _DownloadStoragePanel extends ConsumerStatefulWidget {
  const _DownloadStoragePanel({required super.key});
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

class _DownloadTaskCard extends StatelessWidget {
  const _DownloadTaskCard({required this.task});
  final MediaDownloadTask task;
  @override
  Widget build(BuildContext context) {
    final statusColor = switch (task.status) {
      MediaDownloadTaskStatus.completed when task.verificationPending =>
        AppStatusColors.probing,
      MediaDownloadTaskStatus.completed => AppStatusColors.available,
      MediaDownloadTaskStatus.failed => AppStatusColors.failed,
      MediaDownloadTaskStatus.corrupt => AppStatusColors.failed,
      MediaDownloadTaskStatus.missing => AppStatusColors.failed,
      MediaDownloadTaskStatus.cancelled => context.inkMuted,
      MediaDownloadTaskStatus.paused => AppStatusColors.probing,
      _ => AppColors.primary,
    };
    return AppPanel(
      padding: const EdgeInsets.all(14),
      child: _mediaProgressRow(
        context,
        subject: task.subject,
        title: task.title,
        status: task.statusLabel,
        caption: [
          if (task.providerName?.trim().isNotEmpty == true) task.providerName!,
          _downloadSizeText(task),
          if (task.verificationPending && task.hasLocalDownload)
            '点击播放可优先校验'
          else if (task.message.trim().isNotEmpty)
            task.message.trim(),
        ].join(' · '),
        progress: _downloadProgress(task),
        color: statusColor,
        trailing: _DownloadTaskActions(task: task),
      ),
    );
  }
}

class _DownloadTaskActions extends ConsumerWidget {
  const _DownloadTaskActions({required this.task});

  final MediaDownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(animeControllerProvider.notifier);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (task.hasLocalDownload) _DownloadPlayButton(task: task),
        if (task.isActive)
          IconButton(
            tooltip: '暂停',
            onPressed: () => controller.pauseDownload(task.id),
            icon: const Icon(Icons.pause_rounded),
          ),
        if (task.status == MediaDownloadTaskStatus.paused ||
            task.status == MediaDownloadTaskStatus.failed ||
            task.status == MediaDownloadTaskStatus.cancelled ||
            task.status == MediaDownloadTaskStatus.missing ||
            task.status == MediaDownloadTaskStatus.corrupt)
          IconButton(
            tooltip: task.downloadedBytes > 0 ? '继续下载' : '重新下载',
            onPressed: () async {
              final account = controller.accountContextVersion;
              if (await confirmDownloadNetwork(context, ref) &&
                  context.mounted &&
                  controller.isAccountContextCurrent(account)) {
                await controller.resumeDownload(task.id);
              }
            },
            icon: const Icon(Icons.refresh_rounded),
          ),
        if (task.isActive || task.status == MediaDownloadTaskStatus.paused)
          IconButton(
            tooltip: '取消下载',
            onPressed: () => controller.cancelDownload(task.id),
            icon: const Icon(Icons.close_rounded),
          ),
        IconButton(
          tooltip: task.hasLocalDownload ? '删除下载文件' : '移除任务',
          onPressed: () async {
            final account = controller.accountContextVersion;
            final confirmed = await _confirmRemoveDownload(context, task);
            if (!confirmed ||
                !context.mounted ||
                !controller.isAccountContextCurrent(account)) {
              return;
            }
            await controller.removeDownload(task.id);
          },
          icon: const Icon(Icons.delete_outline_rounded),
        ),
      ],
    );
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
          return (
            s?.accountSession,
            s?.following.length,
            s?.favorites.length,
            s?.feedbacks.length,
          );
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
            Icons.feedback_outlined,
            '反馈记录',
            state.feedbacks.length,
            'feedback',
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

class _InlineEmpty extends StatelessWidget {
  const _InlineEmpty(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 72,
      child: Center(
        child: Text(
          text,
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
        ),
      ),
    );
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
                  onPressed: () => ref
                      .read(animeControllerProvider.notifier)
                      .clearLibrary(clearKey!),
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
              delegate: SliverChildBuilderDelegate(
                (context, index) => _LibraryTile(
                  entry: entries[index],
                  status: statuses[entries[index].subject.identityKey],
                  onTap: playEntries
                      ? () => playHistoryEntry(context, entries[index])
                      : () => _openDetail(context, entries[index].subject),
                  trailingIcon: playEntries
                      ? Icons.play_arrow_rounded
                      : Icons.chevron_right_rounded,
                ),
                childCount: entries.length,
              ),
            ),
          ),
        ],
      );
    },
  );
}

class HistoryPage extends ConsumerWidget {
  const HistoryPage({super.key});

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
                  onPressed: () => ref
                      .read(animeControllerProvider.notifier)
                      .clearLibrary('history'),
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
  Widget? extra,
}) {
  final heading = AppPanel(
    child: SectionTitle(title: title, subtitle: subtitle, icon: icon),
  );
  return ListView.separated(
    itemCount: count + 1,
    separatorBuilder: (context, index) => const SizedBox(height: 10),
    itemBuilder: (context, index) {
      if (index == 0) {
        return extra == null
            ? heading
            : Column(spacing: 10, children: [heading, extra]);
      }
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
    return InkWell(
      onTap: () => playHistoryEntry(context, entry),
      borderRadius: BorderRadius.circular(8),
      child: AppPanel(
        padding: const EdgeInsets.all(12),
        child: _mediaProgressRow(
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
  const HomeSettingsPage({super.key, this.onResetRecommendationPreferences});

  final ResetRecommendationPreferencesCallback?
  onResetRecommendationPreferences;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _preferences(
    ref,
    '主页设置',
    (state) => state.homePreferences,
    (account, prefs) {
      void save({AnimeHomeTab? defaultTab, bool? personalized}) {
        final live = account.current?.homePreferences;
        if (live == null) return;
        account.controller.updateHomePreferences(
          live.copyWith(
            defaultTab: defaultTab,
            personalizedRecommendations: personalized,
          ),
        );
      }

      return [
        SettingsCard(
          children: [
            SettingsSwitchRow(
              title: '个性化推荐',
              subtitle: '结合观看、追番和收藏习惯调整首页与分类排序',
              value: prefs.personalizedRecommendations,
              onChanged: (value) => save(personalized: value),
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
                  : () => _confirmResetRecommendationPreferences(
                      context,
                      account,
                    ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        RadioGroup<AnimeHomeTab>(
          groupValue: prefs.defaultTab,
          onChanged: (tab) {
            if (tab != null) save(defaultTab: tab);
          },
          child: SettingsCard(
            children: [
              for (final tab in AnimeHomeTab.values)
                InkWell(
                  onTap: () => save(defaultTab: tab),
                  child: SizedBox(
                    height: 62,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            tab.label,
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(
                                  color: context.ink,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                        ),
                        Radio<AnimeHomeTab>(value: tab),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ];
    },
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

class VersionInfoPage extends StatelessWidget {
  const VersionInfoPage({super.key});

  @override
  Widget build(BuildContext context) {
    return _ProfileScaffold(
      title: '版本信息',
      child: FutureBuilder<PackageInfo>(
        future: PackageInfo.fromPlatform(),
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
                  SettingsReadonlyRow(
                    title: '版本',
                    value: info == null ? '读取中…' : 'v${info.version}',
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
    this.action,
  });

  final String title;
  final Widget child;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    void back() => safeNavigateBack(context, fallbackRoute: '/profile');
    if (AppLayout.isWindows(context)) {
      return AppChrome(
        title: title,
        active: ChromeDestination.favorite,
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
    final header = SizedBox(
      height: 48,
      child: Row(
        children: [
          IconButton(onPressed: back, icon: const Icon(Icons.arrow_back)),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                color: context.ink,
                fontWeight: FontWeight.w700,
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
                  color: item == ChromeDestination.favorite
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
  Widget build(BuildContext context) => IconButton(
    tooltip: widget.task.verificationPending ? '校验并播放' : '播放本地文件',
    onPressed: _checking ? null : _play,
    icon: _checking
        ? const SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.play_arrow_rounded),
  );

  Future<void> _play() async {
    if (_checking) return;
    var task = widget.task;
    final controller = ref.read(animeControllerProvider.notifier);
    final account = controller.accountContextVersion;
    if (task.verificationPending) {
      setState(() => _checking = true);
      final checked = await controller.verifyForPlayback(task);
      if (!mounted) return;
      setState(() => _checking = false);
      if (task.id != widget.task.id ||
          !controller.isAccountContextCurrent(account) ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      if (checked == null) {
        _showToast(context, '暂时无法校验本地文件，请稍后重试');
        return;
      }
      task = checked;
    }
    final line = task.localPlaybackLine;
    if (line == null) {
      _showToast(context, task.message.isEmpty ? '本地文件尚不可播放' : task.message);
      return;
    }
    final historyEntry = ref
        .read(animeControllerProvider)
        .value
        ?.history
        .where((entry) => sameSubjectIdentity(entry.subject, task.subject))
        .firstOrNull;
    if (!mounted || !controller.isAccountContextCurrent(account)) {
      return;
    }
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
        ? '将删除“${task.title}”的本地视频文件，此操作无法撤销。'
        : '将移除“${task.title}”并清理未完成的临时文件。',
    confirm: '确认删除',
    cancel: '保留',
  );
}

String _downloadSizeText(MediaDownloadTask task) {
  final downloaded = _downloadBytesLabel(task.downloadedBytes);
  final percent = task.totalUnits > 0
      ? '${(task.completedUnits / task.totalUnits * 100).round()}%'
      : null;
  if (task.totalBytes <= 0) {
    return percent == null ? downloaded : '$percent · $downloaded';
  }
  final bytes = '$downloaded / ${_downloadBytesLabel(task.totalBytes)}';
  if (percent != null && task.status != MediaDownloadTaskStatus.completed) {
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

Future<void> playHistoryEntry(BuildContext context, LibraryEntry entry) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final controller = ref.read(animeControllerProvider.notifier);
  final accountContextVersion = controller.accountContextVersion;
  var subject = entry.subject;
  var episode = entry.episode;
  var episodes = <AnimeEpisode>[];
  var confirmedByCatalog = false;
  try {
    final detail = await controller.detail(subject);
    if (!sameSubjectIdentity(detail.subject, subject)) {
      throw const CatalogDetailFormatException();
    }
    subject = detail.subject.copyWith(
      animation: mergedAnimation(detail.subject, subject),
    );
    // A synthesized offline index cannot supersede an exact saved episode.
    if (detail is! CatalogOfflineDetail || episode == null) {
      episodes = detail.episodes;
      episode = episodeToStart(episodes, entry);
      confirmedByCatalog = detail is! ProvisionalCatalogDetail;
    }
  } on AccountException {
    return;
  } on FormatException {
    episode = null;
  } on Exception {
    // No connection. A known saved identity can still be played by itself.
  }
  if (!context.mounted ||
      !controller.isAccountContextCurrent(accountContextVersion)) {
    return;
  }
  if (episode == null || (episode.id < 0 && subject.source == 'bangumi')) {
    _showToast(context, '这条记录没有可继续播放的集数');
    _openDetail(context, subject);
    return;
  }
  context.push(
    '/player',
    extra: PlaySessionRequest(
      subject: subject,
      episodes: episodes.isEmpty ? [episode] : episodes,
      episode: episode,
      inventoryScope: controller.playbackInventoryScope,
      initialLine: confirmedByCatalog
          ? controller.prefetchedLineForHistory(subject, episode)
          : null,
      resumePosition: entry.resumePositionFor(episode),
    ),
  );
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
