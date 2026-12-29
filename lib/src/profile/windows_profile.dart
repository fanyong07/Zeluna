part of 'profile_page.dart';

({int columns, double width, double height}) _previewLayout(
  BuildContext context,
  double available,
) {
  final scale = MediaQuery.textScalerOf(context).scale(14);
  final min = 172 + (scale - 14).clamp(0.0, 22.0) * 5;
  final columns = ((available + AppSpacing.md) / (min + AppSpacing.md))
      .floor()
      .clamp(1, 6);
  final width = (available - (columns - 1) * AppSpacing.md) / columns;
  final height = (width * 0.56).clamp(
    98.0 + (scale - 14).clamp(0.0, 22.0) * 3,
    184.0,
  );
  return (columns: columns, width: width, height: height);
}

class _WindowsPreviewRow extends StatelessWidget {
  const _WindowsPreviewRow({
    required this.count,
    required this.builder,
    this.following = false,
  });
  final int count;
  final IndexedWidgetBuilder builder;
  final bool following;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final layout = _previewLayout(context, box.maxWidth);
      final scale = MediaQuery.textScalerOf(context).scale(14);
      return SizedBox(
        height: following
            ? layout.height.clamp(
                126.0 + (scale - 14).clamp(0.0, 22.0) * 5,
                260.0,
              )
            : layout.height,
        child: HorizontalScrollStrip(
          builder: (context, controller) => ListView.separated(
            controller: controller,
            scrollDirection: Axis.horizontal,
            itemCount: count,
            separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.md),
            itemBuilder: (context, i) =>
                SizedBox(width: layout.width, child: builder(context, i)),
          ),
        ),
      );
    },
  );
}

// On Windows the library is a single row of destinations below the account.
// Use the space left by the navigation pane, including when it is collapsed.
class _WindowsProfileHeader extends ConsumerWidget {
  const _WindowsProfileHeader();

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
                  final title = Text(
                    user.nickname,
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
                  final action = signedIn ? '账号管理' : '登录 / 注册';
                  void manage() => context.push('/profile/account');
                  return Padding(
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
                        if (small)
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
                },
              ),
            ],
          ),
          const _WindowsLibraryLinks(),
        ],
      ),
    );
  }
}

class _WindowsLibraryLinks extends ConsumerWidget {
  const _WindowsLibraryLinks();
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final counts = ref.watch(
      animeControllerProvider.select(
        (s) => s.value == null ? null : _profileCounts(s.value!),
      ),
    );
    final finished = ref.watch(
      _historySummary.select((summary) => summary.finished),
    );
    final works = ref.watch(_downloadWorks.select((items) => items.length));
    if (counts == null) return const SizedBox.shrink();
    final links = SettingsLinks.profile(context);
    final items = [
      links.tile(
        Icons.history_rounded,
        '观看记录',
        '${counts.history} 条 · 已看完 $finished 条',
        '/history',
      ),
      links.tile(
        Icons.bookmark_outline_rounded,
        '追番列表',
        '${counts.following} 部',
        '/profile/following',
      ),
      links.tile(
        Icons.favorite_border_rounded,
        '全部收藏',
        '${counts.favorites} 部',
        '/profile/favorites',
      ),
      links.tile(
        Icons.download_outlined,
        '下载管理',
        '$works 部作品',
        '/profile/offline',
      ),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final min =
            216 +
            (MediaQuery.textScalerOf(context).scale(14) - 14).clamp(0.0, 20.0) *
                7;
        final columns = box.maxWidth >= min * 4
            ? 4
            : box.maxWidth >= min * 2
            ? 2
            : 1;
        return Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            children: [
              for (var start = 0; start < items.length; start += columns)
                Row(
                  children: [
                    for (final tile in items.skip(start).take(columns))
                      Expanded(child: tile),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }
}

class _WindowsProfileTools extends StatelessWidget {
  const _WindowsProfileTools({
    required this.sources,
    required this.preferences,
    required this.system,
  });
  final List<SettingsShortcut> sources;
  final List<SettingsShortcut> preferences;
  final List<SettingsShortcut> system;

  @override
  Widget build(BuildContext context) {
    Widget section(String name, List<SettingsShortcut> tiles) => AppPanel(
      padding: const EdgeInsets.fromLTRB(8, 16, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: SectionTitle(title: name),
          ),
          for (final tile in tiles) tile,
        ],
      ),
    );
    final sections = [
      section('片源与媒体库', sources),
      section('播放与外观', preferences),
      section('系统与支持', system),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final scale = MediaQuery.textScalerOf(context).scale(14);
        final min = 246 + (scale - 14).clamp(0.0, 18.0) * 11;
        if (box.maxWidth < min * 3 + 32) {
          return Column(spacing: 14, children: sections);
        }
        return Row(
          spacing: 16,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [for (final section in sections) Expanded(child: section)],
        );
      },
    );
  }
}
