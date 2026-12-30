part of 'catalog_page.dart';

extension on _DetailHero {
  Widget _windowsBanner(
    BuildContext context,
    BoxConstraints constraints,
    AnimeSubject display,
    String playLabel,
    List<Widget> secondary,
  ) {
    final width = constraints.maxWidth;
    final narrow = width < 520;
    final gutter = AppLayout.windowsGutter(context);
    final inset = narrow ? 12.0 : gutter;
    final posterWidth = math.min(
      (width * 0.155).clamp(78.0, 172.0),
      (MediaQuery.sizeOf(context).height * 0.22).clamp(80.0, 172.0),
    );
    final theme = Theme.of(context).textTheme;
    final actions = Wrap(
      spacing: narrow ? 6 : 10,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        AccentButton(
          compact: width < 720,
          icon: Icons.play_arrow_rounded,
          label: playLabel,
          onTap: onPlay,
        ),
        ...secondary,
      ],
    );
    final details = subject.heroMetadata;
    final playback = subjectPlaybackLabel(subject);
    final metadata = [
      if (display.platform.isNotEmpty) display.platform,
      if (details.isNotEmpty) details,
      if (!details.contains(display.status)) display.status,
      if (playback.isNotEmpty) playback,
    ].join('  ·  ');
    final titleStyle = width < 720 ? theme.titleLarge : theme.headlineMedium;
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Tooltip(
          message: subject.title,
          child: Text(
            subject.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: titleStyle?.copyWith(
              color: AppColors.theaterInk,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          metadata,
          style: theme.bodyMedium?.copyWith(color: AppColors.theaterMuted),
        ),
        _scheduleHint(context),
        if (subject.ratingScore case final score?) ...[
          const SizedBox(height: 8),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            children: [
              Text(
                '★  ${score.toStringAsFixed(1)}',
                style: theme.titleMedium?.copyWith(
                  color: AppColors.gold,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (subject.ratingTotal case final count? when count > 0)
                Text(
                  '$count 人评分',
                  style: theme.bodySmall?.copyWith(
                    color: AppColors.theaterMuted,
                  ),
                ),
            ],
          ),
        ],
        if (!narrow) ...[SizedBox(height: width < 720 ? 12 : 20), actions],
      ],
    );
    final banner = subject.bannerUrl?.trim();
    // Keep the subject of the artwork visible beside the poster. Stretching a
    // portrait over the full window can leave only its dark top edge visible.
    final artStart = (0.17 + (width - 480) / 4400).clamp(0.17, 0.44);
    return Padding(
      padding: EdgeInsets.fromLTRB(gutter, gutter * 0.65, gutter, 4),
      child: ClipRRect(
        key: const ValueKey('detailSummaryHeader'),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        child: Stack(
          children: [
            Positioned.fill(
              child: ColoredBox(
                color: AppColors.panel,
                child: FractionallySizedBox(
                  alignment: Alignment.centerRight,
                  widthFactor: 1 - artStart,
                  child: PosterArt(
                    animeKey: animeArtworkKey(subject),
                    preview: preview,
                    coverUrl: banner == null || banner.isEmpty
                        ? subject.coverUrl
                        : banner,
                    fallbackCoverUrl: subject.coverUrl,
                    retainOnResize: true,
                    alignment: Alignment.center,
                    allowHtmlFallback: false,
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      AppColors.panel,
                      AppColors.panel,
                      AppColors.bg2.withValues(alpha: 0.76),
                      AppColors.bg2.withValues(alpha: narrow ? .43 : .14),
                      AppColors.bg2.withValues(alpha: .32),
                    ],
                    stops: [0, artStart, artStart + .16, .83, 1],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(inset),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      SizedBox(
                        width: posterWidth,
                        child: AspectRatio(
                          key: const ValueKey('windowsDetailPoster'),
                          aspectRatio: 2 / 3,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            child: PosterArt(
                              animeKey: animeArtworkKey(subject),
                              preview: preview,
                              coverUrl: subject.coverUrl,
                              title: subject.title,
                              retainOnResize: true,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(width: inset),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: (width * 0.62).clamp(560.0, 740.0),
                            ),
                            child: info,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (narrow) ...[const SizedBox(height: 12), actions],
                  if (!loading && (missingHistory || onPlay == null)) ...[
                    const SizedBox(height: 8),
                    Text(
                      missingHistory ? '上次观看的集数暂未找到，请手动选集' : '暂无可播放集数',
                      style: theme.bodySmall?.copyWith(
                        color: AppColors.theaterMuted,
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
}
