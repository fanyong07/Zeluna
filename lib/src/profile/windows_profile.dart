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
    this.showBadge = false,
  });
  final int count;
  final IndexedWidgetBuilder builder;
  final bool showBadge;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final layout = _previewLayout(context, box.maxWidth);
      final scale = MediaQuery.textScalerOf(context).scale(14);
      return SizedBox(
        height: showBadge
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
