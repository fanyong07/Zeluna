part of '../player_page.dart';

class _WindowsPlayerCaption extends StatelessWidget {
  const _WindowsPlayerCaption({
    required this.title,
    required this.episode,
    required this.onBack,
    required this.dense,
    this.tools,
  });

  final String title;
  final String episode;
  final VoidCallback onBack;
  final bool dense;
  final Widget? tools;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final overVideo = tools != null;
    final name = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.titleMedium?.copyWith(
        fontSize: dense ? 14 : 15,
        color: AppColors.theaterInk,
        fontWeight: FontWeight.w700,
      ),
    );
    final subtitle = Text(
      episode,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.bodyMedium?.copyWith(color: AppColors.theaterMuted),
    );
    return WindowsCaptionBar(
      key: const ValueKey('windowsPlayerTitleBar'),
      height: overVideo ? 56 : (dense ? 36 : 44),
      leadingWidth: dense ? 44 : 56,
      leading: IconButton(
        tooltip: '返回',
        onPressed: onBack,
        icon: Icon(
          Icons.arrow_back_rounded,
          size: dense ? 19 : 21,
          color: AppColors.theaterInk,
        ),
        padding: EdgeInsets.zero,
      ),
      title: overVideo
          ? _PlayerVideoTitle(title: title, episode: episode)
          : dense
          ? name
          : Row(
              children: [
                Flexible(child: name),
                const SizedBox(width: 12),
                Flexible(child: subtitle),
              ],
            ),
      trailing: tools ?? WindowsCaptionButtons(width: dense ? 36 : 46),
    );
  }
}

class _PlayerVideoTitle extends StatelessWidget {
  const _PlayerVideoTitle({required this.title, required this.episode});

  final String title;
  final String episode;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (label, primary) in [(title, true), (episode, false)])
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: primary ? 15 : 12,
                height: 1.35,
                fontWeight: primary ? FontWeight.w700 : FontWeight.w500,
                color: primary ? Colors.white : const Color(0xFFDADCE1),
                shadows: const [Shadow(color: Colors.black54, blurRadius: 4)],
              ),
            ),
          ),
      ],
    ),
  );
}

class _PlayerHeader extends StatelessWidget {
  const _PlayerHeader(this.view);

  final ({
    bool integrated,
    bool windowsSplit,
    bool dense,
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine? line,
    bool theaterMode,
    bool miniWindowActive,
    SleepTimerController sleepTimer,
    VoidCallback? onPip,
    Future<void> Function() onBack,
    Future<void> Function() onReload,
    Future<void> Function() onScreenshot,
    VoidCallback onTheaterMode,
    Future<void> Function() onCast,
    VoidCallback onSubtitlePanel,
    VoidCallback onSettingsPanel,
  })
  view;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final dense = view.dense;
    final compact =
        !view.integrated &&
        usesCompactPlayerBottomControlsForSize(size, defaultTargetPlatform);
    final sleepBadge = ListenableBuilder(
      listenable: view.sleepTimer,
      builder: (context, _) => view.sleepTimer.isActive
          ? Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Material(
                key: const ValueKey('playerSleepTimerBadge'),
                color: AppColors.primary.withValues(alpha: 0.16),
                shape: StadiumBorder(
                  side: BorderSide(
                    color: AppColors.primary2.withValues(alpha: 0.36),
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: view.onSettingsPanel,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.bedtime_rounded,
                          size: 13,
                          color: AppColors.primary2,
                        ),
                        if (!dense) ...[
                          const SizedBox(width: 4),
                          Text(
                            view.sleepTimer.badgeLabel,
                            style: const TextStyle(
                              color: AppColors.theaterInk,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            )
          : const SizedBox.shrink(),
    );
    Widget pipButton([ButtonStyle? style]) => IconButton(
      key: const ValueKey('playerPipButton'),
      tooltip: defaultTargetPlatform == TargetPlatform.windows
          ? (view.miniWindowActive ? '退出置顶小窗' : '置顶小窗')
          : '画中画',
      onPressed: view.onPip,
      style: view.miniWindowActive
          ? (style ?? const ButtonStyle()).copyWith(
              backgroundColor: WidgetStatePropertyAll(
                AppColors.primary.withValues(alpha: 0.18),
              ),
            )
          : style,
      icon: Icon(
        Icons.picture_in_picture_alt_rounded,
        size: 22,
        color: view.miniWindowActive
            ? AppColors.primary2
            : AppColors.theaterInk,
      ),
    );
    final portrait = compact && size.height > size.width;
    final iconStyle = portrait || dense
        ? IconButton.styleFrom(
            minimumSize: const Size(34, 34),
            fixedSize: const Size(34, 34),
            padding: EdgeInsets.zero,
            tapTargetSize: dense ? MaterialTapTargetSize.shrinkWrap : null,
            visualDensity: VisualDensity.compact,
          )
        : null;
    Widget button(
      IconData icon,
      String? tooltip,
      VoidCallback action, {
      Key? key,
      double compactSize = 23,
    }) => IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: action,
      style: iconStyle,
      icon: Icon(
        icon,
        color: AppColors.theaterInk,
        size: view.integrated
            ? (dense ? 19 : 21)
            : compact
            ? compactSize
            : null,
      ),
    );
    final actions = <Widget>[
      sleepBadge,
      if (view.onPip != null) pipButton(iconStyle),
      if (compact) ...[
        button(Icons.refresh_rounded, '刷新线路', view.onReload),
        button(Icons.camera_alt_outlined, '截图', view.onScreenshot),
      ] else if (!view.windowsSplit)
        button(
          view.theaterMode ? Icons.close_fullscreen : Icons.crop_16_9_rounded,
          view.theaterMode ? '退出影院模式' : '影院模式',
          view.onTheaterMode,
        ),
      button(
        Icons.subtitles_outlined,
        '字幕',
        view.onSubtitlePanel,
        key: const ValueKey('playerSubtitles'),
      ),
      button(
        compact ? Icons.more_vert_rounded : Icons.tune_rounded,
        '播放设置',
        view.onSettingsPanel,
      ),
      if (!compact)
        PopupMenuButton<String>(
          tooltip: '更多播放操作',
          style: dense ? iconStyle : null,
          iconSize: dense ? 20 : null,
          icon: const Icon(
            Icons.more_horiz_rounded,
            color: AppColors.theaterInk,
          ),
          color: AppColors.theaterPanel,
          onSelected: (value) async {
            switch (value) {
              case 'reload':
                await view.onReload();
              case 'screenshot':
                await view.onScreenshot();
              case 'cast':
                await view.onCast();
            }
          },
          itemBuilder: (context) => [
            for (final item in [
              ('reload', Icons.refresh, '刷新'),
              ('screenshot', Icons.camera_alt_outlined, '保存截图'),
              ('cast', Icons.cast, '投屏 / 外部播放'),
            ])
              PopupMenuItem(
                value: item.$1,
                child: Row(
                  children: [
                    Icon(item.$2, size: 20, color: AppColors.theaterInk),
                    const SizedBox(width: 12),
                    Text(
                      item.$3,
                      style: const TextStyle(color: AppColors.theaterInk),
                    ),
                  ],
                ),
              ),
          ],
        ),
    ];
    if (view.windowsSplit) {
      return _WindowsPlayerCaption(
        title: view.subject.title,
        episode: view.episode.displayTitle,
        onBack: view.onBack,
        dense: false,
        tools: Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Row(
            key: const ValueKey('windowsPlayerTools'),
            mainAxisSize: MainAxisSize.min,
            children: actions,
          ),
        ),
      );
    }
    if (view.integrated) {
      // Small and snapped windows use the right end of the time row.
      return Row(
        key: const ValueKey('windowsPlayerTools'),
        mainAxisSize: MainAxisSize.min,
        children: actions,
      );
    }
    if (AppLayout.isWindows(context)) {
      return SizedBox(
        height: 56,
        child: Row(
          children: [
            button(Icons.arrow_back_rounded, '返回', view.onBack),
            const SizedBox(width: 8),
            Expanded(
              child: _PlayerVideoTitle(
                title: view.subject.title,
                episode: view.episode.displayTitle,
              ),
            ),
            ...actions,
          ],
        ),
      );
    }
    final text = Theme.of(context).textTheme;
    final title = Text(
      view.subject.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.titleMedium?.copyWith(
        color: AppColors.theaterInk,
        fontWeight: compact ? FontWeight.w700 : FontWeight.w900,
        fontSize: portrait ? 14 : null,
      ),
    );
    final episode = Text(
      compact
          ? [
              view.episode.displayTitle,
              ?PlaybackMetricScope.qualityChip(context, view.line),
            ].join(' · ')
          : view.episode.displayTitle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: (compact ? text.bodySmall : text.bodyMedium)?.copyWith(
        color: AppColors.theaterMuted,
        fontSize: portrait ? 11 : null,
      ),
    );
    final back = button(
      Icons.arrow_back_rounded,
      compact ? '返回' : null,
      view.onBack,
      compactSize: 26,
    );
    final label = compact
        ? Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [title, const SizedBox(height: 1), episode],
          )
        : Row(
            children: [
              Flexible(child: title),
              const SizedBox(width: 12),
              Flexible(child: episode),
            ],
          );
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: compact ? (portrait ? 46 : 58) : 52,
      ),
      child: Row(
        children: [
          back,
          if (compact) SizedBox(width: portrait ? 2 : 6),
          Expanded(child: label),
          ...actions,
        ],
      ),
    );
  }
}

/// Only the clock and seek track listen for ticks. The transport buttons
/// keep their focus and open menus until a page-level setting changes.
typedef PlayerTimeline = ({
  Listenable changes,
  Duration Function() position,
  Duration Function() buffer,
  List<SkipSegment> Function() segments,
});

class PlayerBottomBar extends StatelessWidget {
  const PlayerBottomBar({
    super.key,
    this.liveTimeline,
    this.timeActions,
    this.seekGeneration,
    List<SkipSegment> skipSegments = const [],
    required this.line,
    required this.settings,
    required this.services,
    required this.danmaku,
    required Duration position,
    required this.duration,
    required Duration buffer,
    required this.volume,
    required this.playing,
    required this.buffering,
    required this.loadingLine,
    required this.fullscreen,
    required this.muted,
    required this.onPlayPause,
    required this.onPreviousEpisode,
    required this.onNextEpisode,
    required this.onSeek,
    required this.onMute,
    required this.onVolumeChanged,
    required this.onSpeedSelected,
    this.onControlMenuChanged,
    required this.onFullscreen,
    required this.onDanmakuPanel,
    this.onDanmakuEnabledChanged,
    required this.danmakuInput,
    this.danmakuInputFocus,
    required this.onSendDanmaku,
    required this.onEpisodePanel,
    required this.onLinePanel,
  }) : _skipSegments = skipSegments,
       _position = position,
       _buffer = buffer;

  final PlayerTimeline? liveTimeline;
  final Widget? timeActions;
  final int? seekGeneration;
  final List<SkipSegment> _skipSegments;
  List<SkipSegment> get skipSegments =>
      liveTimeline?.segments() ?? _skipSegments;
  final PlaybackLine? line;
  final PlaybackSettings settings;
  final ExternalServiceSettings services;
  final DanmakuSettings danmaku;
  final Duration _position;
  Duration get position => liveTimeline?.position() ?? _position;
  final Duration duration;
  final Duration _buffer;
  Duration get buffer => liveTimeline?.buffer() ?? _buffer;
  final double volume;
  final bool playing;
  final bool buffering;
  final bool loadingLine;
  final bool fullscreen;
  final bool muted;
  final Future<void> Function() onPlayPause;
  final Future<void> Function()? onPreviousEpisode;
  final Future<void> Function()? onNextEpisode;
  final Future<void> Function(Duration) onSeek;
  final Future<void> Function() onMute;
  final ValueChanged<double> onVolumeChanged;
  final ValueChanged<double> onSpeedSelected;
  final ValueChanged<bool>? onControlMenuChanged;
  final Future<void> Function() onFullscreen;
  final VoidCallback onDanmakuPanel;
  final ValueChanged<bool>? onDanmakuEnabledChanged;
  final TextEditingController danmakuInput;
  final FocusNode? danmakuInputFocus;
  final ValueChanged<String> onSendDanmaku;
  final VoidCallback onEpisodePanel;
  final VoidCallback onLinePanel;

  List<Widget> _transport(double gap, {bool hideUnavailable = false}) => [
    if (!hideUnavailable || onPreviousEpisode != null) ...[
      _ControlIconButton(
        icon: Icons.skip_previous_rounded,
        tooltip: onPreviousEpisode == null ? '已经是第一集' : '上一集',
        onPressed: onPreviousEpisode,
      ),
      SizedBox(width: gap),
    ],
    _ControlIconButton(
      icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
      tooltip: playing ? '暂停' : '播放',
      onPressed: onPlayPause,
      size: 26,
      busy: loadingLine || buffering,
    ),
    if (!hideUnavailable || onNextEpisode != null) ...[
      SizedBox(width: gap),
      _ControlIconButton(
        icon: Icons.skip_next_rounded,
        tooltip: onNextEpisode == null ? '已经是最后一集' : '下一集',
        onPressed: onNextEpisode,
      ),
    ],
  ];

  Widget _fullscreenButton({double size = 20}) => _ControlIconButton(
    icon: fullscreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
    tooltip: fullscreen ? '退出全屏' : '全屏',
    onPressed: onFullscreen,
    size: size,
  );

  Widget get _danmakuSwitch => DanmakuQuickSwitch(
    enabled: danmaku.enabled,
    onChanged: onDanmakuEnabledChanged,
  );

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safePadding = MediaQuery.paddingOf(context);
    final compact = _isMobilePlayerLayout(context);
    final mobileLandscape = compact && size.width > size.height;
    final portraitMobile = usesCompactPlayerBottomControlsForSize(
      size,
      defaultTargetPlatform,
    );
    final buttons = portraitMobile
        ? _MobilePlayerControls(this)
        : _UnifiedPlayerControls(this);
    Widget timeline(BuildContext context, Widget? controls) {
      final position = this.position;
      final buffer = this.buffer;
      final progress = _progress(position, duration);
      final bufferProgress = _progress(
        buffer > position ? buffer : position,
        duration,
      );
      final canSeek = duration > Duration.zero;
      final timeLabel = Text(
        '${_durationLabel(position)} / ${_durationLabel(duration)}',
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
          color: AppColors.theaterInk,
          fontWeight: FontWeight.w700,
          fontSize: portraitMobile ? 12 : 11,
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (timeActions != null)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: FittedBox(fit: BoxFit.scaleDown, child: timeLabel),
                ),
                const SizedBox(width: 8),
                timeActions!,
              ],
            )
          else
            timeLabel,
          Padding(
            padding: EdgeInsets.symmetric(
              vertical: compact && !mobileLandscape ? 2 : 6,
            ),
            child: _BufferedSeekBar(
              key: ValueKey(seekGeneration),
              skipSegments: skipSegments,
              progress: progress,
              buffered: bufferProgress,
              enabled: canSeek,
              duration: duration,
              height: portraitMobile ? 20 : 28,
              onSeek: (value) => onSeek(
                Duration(
                  milliseconds: (duration.inMilliseconds * value).round(),
                ),
              ),
            ),
          ),
          controls!,
        ],
      );
    }

    final clock = liveTimeline;
    return Positioned(
      left: (compact ? 10 : (fullscreen ? 28 : 18)) + safePadding.left,
      right: (compact ? 10 : (fullscreen ? 28 : 18)) + safePadding.right,
      bottom: (compact ? 10 : (fullscreen ? 18 : 12)) + safePadding.bottom,
      child: clock == null
          ? timeline(context, buttons)
          : ListenableBuilder(
              listenable: clock.changes,
              builder: timeline,
              child: buttons,
            ),
    );
  }
}

class _UnifiedPlayerControls extends StatelessWidget {
  const _UnifiedPlayerControls(this.bar);

  final PlayerBottomBar bar;

  @override
  Widget build(BuildContext context) {
    final line = bar.line;
    final touch =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    return LayoutBuilder(
      builder: (context, constraints) {
        final windows = AppLayout.isWindows(context);
        final narrow = constraints.maxWidth < 600;
        final dense = constraints.maxWidth < 1000;
        final gap = narrow ? 2.0 : (dense ? 6.0 : 10.0);
        final groupGap = narrow ? 10.0 : (dense ? 18.0 : 24.0);
        final composerStyle = TextStyle(
          fontSize: dense ? 11 : 12,
          height: 1.2,
          color: AppColors.theaterInk,
        );

        Widget divider(double width) => SizedBox(
          width: width,
          child: !windows || narrow
              ? null
              : Center(
                  child: Container(width: 1, height: 16, color: Colors.white24),
                ),
        );

        Widget action(String label, VoidCallback onTap, {bool route = false}) {
          return MergeSemantics(
            child: Tooltip(
              key: route ? const ValueKey('playerLineControl') : null,
              message: route && !windows && line != null
                  ? playbackLineProviderLabel(line)
                  : label,
              child: SizedBox(
                width: route && windows
                    ? (narrow ? 44 : (dense ? 54 : 60))
                    : (narrow ? 40 : (dense ? 44 : 50)),
                height: 40,
                child: TextButton(
                  onPressed: onTap,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    foregroundColor: AppColors.theaterInk,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      semanticsLabel: route && label != '线路'
                          ? '切换线路，当前$label'
                          : null,
                      style: TextStyle(fontSize: dense ? 11 : 13),
                      maxLines: 1,
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        Widget composer() => Row(
          children: [
            bar._danmakuSwitch,
            SizedBox(width: narrow ? 0 : 2),
            IconButton(
              key: const ValueKey('playerDanmakuSettings'),
              tooltip: '弹幕设置',
              onPressed: bar.onDanmakuPanel,
              style: IconButton.styleFrom(
                visualDensity: VisualDensity.standard,
                minimumSize: const Size(40, 40),
                maximumSize: const Size(40, 40),
                padding: EdgeInsets.zero,
              ),
              icon: const DanmakuControlIcon(DanmakuIconKind.settings),
            ),
            SizedBox(width: gap),
            Expanded(
              child: SizedBox(
                height: 40,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: AppColors.theaterPanelHigh.withValues(
                            alpha: .84,
                          ),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.white12),
                        ),
                      ),
                    ),
                    TextField(
                      controller: bar.danmakuInput,
                      focusNode: bar.danmakuInputFocus,
                      enabled: bar.danmaku.enabled,
                      textAlignVertical: TextAlignVertical.center,
                      textInputAction: TextInputAction.send,
                      onSubmitted: bar.onSendDanmaku,
                      style: composerStyle,
                      decoration: InputDecoration(
                        isDense: true,
                        filled: false,
                        border: InputBorder.none,
                        disabledBorder: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        hintText: bar.danmaku.enabled
                            ? (windows && narrow ? '发弹幕' : '发条弹幕吧…')
                            : (windows && narrow ? '已关闭' : '弹幕已关闭'),
                        hintStyle: composerStyle.copyWith(
                          color: AppColors.theaterMuted,
                        ),
                        contentPadding: EdgeInsets.only(left: narrow ? 6 : 12),
                        // Use the same height to center the hint, cursor and send action.
                        suffixIconConstraints: const BoxConstraints.tightFor(
                          height: 40,
                        ),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const VerticalDivider(
                              width: 1,
                              thickness: 1,
                              indent: 13,
                              endIndent: 13,
                              color: Colors.white24,
                            ),
                            TextButton(
                              onPressed: bar.danmaku.enabled
                                  ? () =>
                                        bar.onSendDanmaku(bar.danmakuInput.text)
                                  : null,
                              style: TextButton.styleFrom(
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                minimumSize: Size(
                                  narrow ? 40 : (dense ? 48 : 56),
                                  40,
                                ),
                                visualDensity: VisualDensity.standard,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                                foregroundColor: AppColors.primary2,
                              ),
                              child: Text(
                                '发送',
                                style: TextStyle(fontSize: dense ? 11 : 13),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );

        final transport = Row(
          mainAxisSize: MainAxisSize.min,
          children: bar._transport(gap),
        );
        final actions = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            action('选集', bar.onEpisodePanel),
            SizedBox(width: gap),
            _SpeedMenuButton(
              current: bar.settings.speed,
              onSelected: bar.onSpeedSelected,
              onOpenChanged: bar.onControlMenuChanged,
            ),
            SizedBox(width: gap),
            action(
              windows && line != null ? playbackLineShortLabel(line) : '线路',
              bar.onLinePanel,
              route: true,
            ),
            divider(windows && !narrow ? groupGap : gap),
            _VolumeButton(
              volume: bar.volume,
              muted: bar.muted,
              onMute: bar.onMute,
              onVolumeChanged: bar.onVolumeChanged,
              compact: touch,
              onOpenChanged: bar.onControlMenuChanged,
            ),
            SizedBox(width: gap),
            bar._fullscreenButton(),
          ],
        );
        final controls = SizedBox(
          height: 44,
          child: Row(
            children: [
              transport,
              divider(groupGap),
              // Keep both action groups fixed as the window or line changes.
              // The input owns the remaining width, including in wide mode.
              Expanded(child: composer()),
              SizedBox(width: dense ? groupGap : 18),
              actions,
            ],
          ),
        );
        // Snapped and mini windows can be narrower than the smallest
        // landscape layout. Keep the inline input and every playback action.
        if (constraints.maxWidth < 548 && windows) {
          return FittedBox(
            fit: BoxFit.scaleDown,
            child: SizedBox(width: 548, child: controls),
          );
        }
        return controls;
      },
    );
  }
}

class _SpeedMenuButton extends StatelessWidget {
  const _SpeedMenuButton({
    required this.current,
    required this.onSelected,
    this.onOpenChanged,
  });

  static const _speeds = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  final double current;
  final ValueChanged<double> onSelected;
  final ValueChanged<bool>? onOpenChanged;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      onOpen: () => onOpenChanged?.call(true),
      onClose: () => onOpenChanged?.call(false),
      alignmentOffset: const Offset(0, -8),
      style: const MenuStyle(alignment: Alignment.topLeft),
      menuChildren: [
        for (final speed in _speeds.reversed)
          MenuItemButton(
            onPressed: () => onSelected(speed),
            trailingIcon: (speed - current).abs() < 0.001
                ? Icon(
                    Icons.check_rounded,
                    size: 16,
                    color: Theme.of(context).colorScheme.primary,
                  )
                : null,
            child: Text(_speedLabel(speed)),
          ),
      ],
      builder: (context, controller, child) {
        return Tooltip(
          message: '播放速度',
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () =>
                controller.isOpen ? controller.close() : controller.open(),
            child: SizedBox(
              width: 44,
              height: 40,
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: AppColors.theaterInk.withValues(alpha: .08),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 3,
                    ),
                    child: Text(
                      _speedLabel(current),
                      style: const TextStyle(
                        color: AppColors.theaterInk,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _VolumeButton extends StatefulWidget {
  const _VolumeButton({
    required this.volume,
    required this.muted,
    required this.onMute,
    required this.onVolumeChanged,
    this.compact = false,
    this.onOpenChanged,
  });

  final double volume;
  final bool muted;
  final Future<void> Function() onMute;
  final ValueChanged<double> onVolumeChanged;
  final bool compact;
  final ValueChanged<bool>? onOpenChanged;

  @override
  State<_VolumeButton> createState() => _VolumeButtonState();
}

class _VolumeButtonState extends State<_VolumeButton> {
  final MenuController _menu = MenuController();
  Timer? _closeTimer;

  void _scheduleClose() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 160), () {
      if (mounted && _menu.isOpen) _menu.close();
    });
  }

  void _cancelClose() => _closeTimer?.cancel();

  @override
  void dispose() {
    _closeTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final effective = widget.muted ? 0.0 : widget.volume;
    return MenuAnchor(
      onOpen: () => widget.onOpenChanged?.call(true),
      onClose: () => widget.onOpenChanged?.call(false),
      controller: _menu,
      alignmentOffset: const Offset(-6, -8),
      menuChildren: [
        MouseRegion(
          onEnter: (_) => _cancelClose(),
          onExit: (_) => _scheduleClose(),
          child: SizedBox(
            height: widget.compact ? 188 : 148,
            width: 44,
            child: Column(
              children: [
                const SizedBox(height: 6),
                Text(
                  '${effective.round()}',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                Expanded(
                  child: RotatedBox(
                    quarterTurns: -1,
                    child: Slider(
                      value: effective.clamp(0, 200),
                      max: 200,
                      onChanged: widget.onVolumeChanged,
                    ),
                  ),
                ),
                if (widget.compact)
                  IconButton(
                    tooltip: widget.muted ? '恢复声音' : '静音',
                    onPressed: widget.onMute,
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      widget.muted || widget.volume <= 0
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      color: AppColors.theaterInk,
                      size: 20,
                    ),
                  ),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
      ],
      builder: (context, controller, child) {
        final button = MergeSemantics(
          child: Tooltip(
            message: widget.compact
                ? widget.muted
                      ? '已静音，点击调节音量'
                      : '音量 ${widget.volume.round()}%，点击调节'
                : widget.muted
                ? '已静音，点击恢复'
                : '音量 ${widget.volume.round()}%，点击静音',
            child: IconButton(
              onPressed: widget.compact
                  ? () => controller.isOpen
                        ? controller.close()
                        : controller.open()
                  : widget.onMute,
              padding: EdgeInsets.zero,
              constraints: widget.compact
                  ? const BoxConstraints.tightFor(width: 40, height: 40)
                  : null,
              visualDensity: widget.compact ? VisualDensity.compact : null,
              icon: Icon(
                widget.muted || widget.volume <= 0
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_rounded,
                color: AppColors.theaterInk,
                size: 20,
              ),
            ),
          ),
        );
        if (widget.compact) return button;
        return MouseRegion(
          onEnter: (_) {
            _cancelClose();
            if (!controller.isOpen) controller.open();
          },
          onExit: (_) => _scheduleClose(),
          child: button,
        );
      },
    );
  }
}

class _MobilePlayerControls extends StatelessWidget {
  const _MobilePlayerControls(this.bar);

  final PlayerBottomBar bar;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          ...bar._transport(6, hideUnavailable: true),
          const Spacer(),
          bar._danmakuSwitch,
          const SizedBox(width: 12),
          bar._fullscreenButton(size: 22),
        ],
      ),
    );
  }
}

class _BufferedSeekBar extends StatefulWidget {
  const _BufferedSeekBar({
    super.key,
    required this.progress,
    required this.buffered,
    required this.enabled,
    required this.duration,
    required this.skipSegments,
    this.height = 28,
    required this.onSeek,
  });

  final double progress;
  final double buffered;
  final bool enabled;
  final Duration duration;
  final List<SkipSegment> skipSegments;
  final double height;
  final ValueChanged<double> onSeek;

  @override
  State<_BufferedSeekBar> createState() => _BufferedSeekBarState();
}

class _BufferedSeekBarState extends State<_BufferedSeekBar> {
  double? _hoverX;

  double get progress => widget.progress;
  double get buffered => widget.buffered;
  bool get enabled => widget.enabled;
  ValueChanged<double> get onSeek => widget.onSeek;

  void _updateHover(double dx, double width) {
    if (!enabled || widget.duration <= Duration.zero) return;
    setState(() => _hoverX = dx.clamp(0.0, width));
  }

  @override
  Widget build(BuildContext context) {
    final played = progress.clamp(0.0, 1.0);
    final cached = buffered.clamp(played, 1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final thumbX = width * played;
        final hoverX = _hoverX;
        final hoverTime = hoverX == null || width <= 0
            ? null
            : widget.duration * (hoverX / width);
        final segment = hoverTime == null
            ? null
            : widget.skipSegments
                  .where(
                    (s) =>
                        s.contains(hoverTime) ||
                        (s.start - hoverTime).abs() <=
                            const Duration(seconds: 2) ||
                        (s.end - hoverTime).abs() <= const Duration(seconds: 2),
                  )
                  .firstOrNull;
        final hoverLabel = hoverTime == null
            ? null
            : segment == null
            ? _durationLabel(hoverTime)
            : '${skipTimeLabel(hoverTime)} · ${segment.shortLabel}';
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled
              ? (details) => _seekFromDx(details.localPosition.dx, width)
              : null,
          onHorizontalDragUpdate: enabled
              ? (details) {
                  _updateHover(details.localPosition.dx, width);
                  _seekFromDx(details.localPosition.dx, width);
                }
              : null,
          onHorizontalDragEnd: (_) => setState(() => _hoverX = null),
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onHover: (event) => _updateHover(event.localPosition.dx, width),
            onExit: (_) => setState(() => _hoverX = null),
            child: SizedBox(
              height: widget.height,
              child: Stack(
                alignment: Alignment.centerLeft,
                clipBehavior: Clip.none,
                children: [
                  if (hoverLabel != null)
                    Positioned(
                      left: (hoverX! - 44).clamp(
                        0.0,
                        math.max(0.0, width - 90),
                      ),
                      top: -26,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: AppColors.theaterBg.withValues(alpha: 0.92),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: AppColors.theaterBorder),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            child: Text(
                              hoverLabel,
                              style: const TextStyle(
                                color: AppColors.theaterInk,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  Positioned.fill(
                    child: CustomPaint(
                      key: const ValueKey('playerSeekTrack'),
                      painter: _BufferedSeekBarPainter(
                        duration: widget.duration,
                        skipSegments: widget.skipSegments,
                        played: played,
                        buffered: cached,
                        enabled: enabled,
                      ),
                    ),
                  ),
                  Positioned(
                    left: (thumbX - 4.5).clamp(0.0, width - 9),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 120),
                      width: enabled ? 9 : 0,
                      height: enabled ? 9 : 0,
                      decoration: BoxDecoration(
                        // High-contrast scrubber knob on the video frame.
                        color: AppColors.theaterInk,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.theaterBg.withValues(alpha: 0.55),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  void _seekFromDx(double dx, double width) {
    if (width <= 0) return;
    onSeek((dx / width).clamp(0.0, 1.0));
  }
}

class _BufferedSeekBarPainter extends CustomPainter {
  const _BufferedSeekBarPainter({
    required this.duration,
    required this.skipSegments,
    required this.played,
    required this.buffered,
    required this.enabled,
  });

  final Duration duration;
  final List<SkipSegment> skipSegments;
  final double played;
  final double buffered;
  final bool enabled;

  @override
  void paint(Canvas canvas, Size size) {
    final centerY = size.height / 2;
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, centerY - 1.5, size.width, 3),
      const Radius.circular(999),
    );
    // High-contrast track on video is intentional (theater chrome on pixels).
    final background = Paint()
      ..color = AppColors.theaterInk.withValues(alpha: enabled ? 0.24 : 0.12);
    final cache = Paint()
      ..color = AppColors.theaterInk.withValues(alpha: enabled ? 0.48 : 0.22);
    final active = Paint()..color = AppColors.theaterInk;

    canvas.drawRRect(trackRect, background);
    if (buffered > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(0, centerY - 1.5, size.width * buffered, 3),
          const Radius.circular(999),
        ),
        cache,
      );
    }
    if (played > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(0, centerY - 1.5, size.width * played, 3),
          const Radius.circular(999),
        ),
        active,
      );
    }
    if (duration > Duration.zero && skipSegments.isNotEmpty) {
      final highlight = Paint()
        ..color = Colors.white.withValues(alpha: .42)
        ..strokeWidth = 4.5
        ..strokeCap = StrokeCap.round;
      final outline = Paint()..color = Colors.black87;
      final dot = Paint()..color = Colors.white;
      double clampDotX(double raw) =>
          size.width > 8 ? raw.clamp(3.8, size.width - 3.8) : raw;
      for (final s in skipSegments) {
        final start = Offset(
          clampDotX(size.width * _progress(s.start, duration)),
          centerY,
        );
        final end = Offset(
          clampDotX(size.width * _progress(s.end, duration)),
          centerY,
        );
        canvas.drawLine(start, end, highlight);
        for (final point in [start, end]) {
          canvas.drawCircle(point, 3.8, outline);
          canvas.drawCircle(point, 2.7, dot);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _BufferedSeekBarPainter oldDelegate) {
    return oldDelegate.duration != duration ||
        oldDelegate.skipSegments != skipSegments ||
        oldDelegate.played != played ||
        oldDelegate.buffered != buffered ||
        oldDelegate.enabled != enabled;
  }
}

class _ControlIconButton extends StatelessWidget {
  const _ControlIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 20,
    this.busy = false,
  });

  final IconData icon;
  final String tooltip;
  final Future<void> Function()? onPressed;
  final double size;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Tooltip(
        message: tooltip,
        child: IconButton(
          onPressed: onPressed,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 40, height: 40),
          visualDensity: AppLayout.isWindows(context)
              ? VisualDensity.standard
              : VisualDensity.compact,
          icon: busy
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  icon,
                  color: onPressed == null
                      ? AppColors.theaterFaint
                      : AppColors.theaterInk,
                  size: size,
                ),
        ),
      ),
    );
  }
}

String _speedLabel(double value) {
  if (value == 1) return '1.0x';
  var text = value.toStringAsFixed(2);
  text = text.replaceFirst(RegExp(r'0$'), '');
  text = text.replaceFirst(RegExp(r'\.0$'), '');
  return '${text}x';
}

double _progress(Duration value, Duration total) {
  if (total <= Duration.zero) return 0;
  return (value.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
}

String _durationLabel(Duration duration) {
  final totalSeconds = duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final secondText = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:$secondText';
  }
  return '$minutes:$secondText';
}
