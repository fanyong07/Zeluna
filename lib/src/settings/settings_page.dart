import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/async_anime_gate.dart';
import '../data/anime_controller.dart' show AnimeState;
import '../data/playback_backend_endpoint.dart';
import '../domain/anime_models.dart';
import '../player/skip/skip_segment.dart';
import '../player/anime4k_shader_manager.dart';
import '../player/playback_line_display.dart';
import '../player/sleep_timer_controller.dart';
import '../rules/bundled_community_subscriptions.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/page_account.dart';
import '../shared_ui/settings_ui.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/settings_navigation.dart';
import 'anime_playback_settings.dart';

final _dandanplayWebsiteUri = Uri.https('www.dandanplay.com', '/');

/// Use standalone tiles in a wide settings grid, grouped rows elsewhere.
final class SettingsLinks {
  SettingsLinks.hub(this.context, {required bool compact})
    : _standalone = !compact;
  SettingsLinks.profile(this.context) : _standalone = false;

  final BuildContext context;
  final bool _standalone;

  SettingsShortcut tile(
    IconData icon,
    String title,
    String value,
    String route, [
    Color? color,
  ]) {
    return SettingsShortcut(
      hub: _standalone,
      icon: icon,
      title: title,
      value: value,
      accent: color ?? Theme.of(context).colorScheme.primary,
      onTap: () => context.push(route),
    );
  }

  SettingsShortcut appearance(AppearanceSettings settings) {
    final value = settings.isMonochrome
        ? (settings.pureBlackOled ? '黑白 · OLED' : '黑白极简')
        : '自定义主题色';
    return tile(Icons.palette_outlined, '外观与主题', value, '/profile/appearance');
  }

  SettingsShortcut rules(String value) =>
      tile(Icons.rss_feed_rounded, '扩展来源', value, '/profile/rules');
  SettingsShortcut playback() => tile(
    Icons.play_circle_outline_rounded,
    '播放设置',
    '画面、连播与片头片尾',
    '/settings/playback',
  );
  SettingsShortcut media() => tile(
    Icons.video_library_outlined,
    '私有媒体库',
    'Emby、Jellyfin 与网盘',
    '/settings/media-sources',
    AppColors.cyan,
  );
  SettingsShortcut open() => tile(
    Icons.video_file_outlined,
    '打开媒体',
    '本地视频 / 播放直链',
    '/player/open',
    context.gold,
  );
  SettingsShortcut danmaku(String value) => tile(
    Icons.comment_outlined,
    '弹幕显示',
    value,
    '/profile/danmaku',
    AppColors.violet,
  );
}

class SettingsHubPage extends ConsumerWidget {
  const SettingsHubPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (
        state.accountSession,
        state.appearance.isMonochrome,
        state.appearance.pureBlackOled,
        state.homePreferences.personalizedRecommendations,
        state.danmaku.enabled,
        state.services.playbackBackendEnabled,
        state.services.playbackBackendEndpoint,
        state.services.playbackBackendSelfHosted,
        state.services.allowInsecurePlaybackBackend,
        _danmakuSourceSummary(state.services),
        state.misc.bangumiAutoSyncProgress,
        state.rulePlugins,
        state.feedbacks.length,
      ),
      builder: (context, state) => AppChrome(
        active: ChromeDestination.settings,
        showSearch: false,
        title: '设置',
        onBack: Navigator.canPop(context)
            ? () => safeNavigateBack(context, fallbackRoute: '/profile')
            : null,
        child: LayoutBuilder(
          builder: (context, box) => _sections(context, state, box.maxWidth),
        ),
      ),
    );
  }

  Widget _sections(BuildContext context, AnimeState state, double width) {
    final scale = MediaQuery.textScalerOf(context).scale(14);
    // Account for the navigation pane and larger system fonts.
    final compact = width < 732 + (scale - 14).clamp(0.0, 24.0) * 32;
    final links = SettingsLinks.hub(context, compact: compact);
    final rules = state.rulePlugins;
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
    final groups = [
      (
        '常用设置',
        [
          links.playback(),
          links.appearance(state.appearance),
          links.tile(
            Icons.home_outlined,
            '主页设置',
            state.homePreferences.personalizedRecommendations
                ? '已开启个性化推荐'
                : '已关闭个性化推荐',
            '/profile/home-settings',
            AppColors.cyan,
          ),
        ],
      ),
      (
        '片源与媒体库',
        [links.rules(sourceSummary), if (!kIsWeb) links.media(), links.open()],
      ),
      (
        '弹幕与进度',
        [
          links.danmaku(state.danmaku.enabled ? '开启' : '关闭'),
          links.tile(
            Icons.hub_outlined,
            '弹幕来源',
            _danmakuSourceSummary(state.services),
            '/settings/services/danmaku',
            AppColors.violet,
          ),
          links.tile(
            Icons.sync_rounded,
            'Bangumi 同步',
            state.misc.bangumiAutoSyncProgress ? '自动同步进度' : '令牌与追番进度',
            '/settings/bangumi',
            AppColors.cyan,
          ),
        ],
      ),
      (
        '服务与支持',
        [
          links.tile(
            Icons.dns_outlined,
            '在线服务',
            state.services.activeBackendUri != null ? '已启用' : '未启用',
            '/settings/services/playback',
            AppColors.success,
          ),
          links.tile(
            Icons.feedback_outlined,
            '反馈记录',
            state.feedbacks.isEmpty
                ? '查看与记录使用问题'
                : '${state.feedbacks.length} 条反馈',
            '/profile/feedback',
          ),
          links.tile(
            Icons.system_update_outlined,
            '版本信息',
            '应用更新',
            '/profile/version',
            AppColors.success,
          ),
        ],
      ),
    ];
    return ListView(
      padding: AppLayout.isWindows(context)
          ? context.pagePadding
          : EdgeInsets.symmetric(
              horizontal: compact ? 14 : 24,
              vertical: compact ? 8 : 16,
            ),
      children: [
        for (final (title, tiles) in groups) ...[
          Padding(
            padding: EdgeInsets.only(left: 2, bottom: compact ? 8 : 12),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(title, style: Theme.of(context).textTheme.titleSmall),
                if (!kIsWeb && title == '片源与媒体库')
                  TextButton.icon(
                    onPressed: () => context.push('/profile/offline'),
                    icon: const Icon(Icons.folder_outlined, size: 18),
                    label: const Text('下载位置'),
                  ),
              ],
            ),
          ),
          if (compact)
            AppPanel(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Column(
                children: [
                  for (final (index, tile) in tiles.indexed) ...[
                    if (index > 0)
                      Divider(
                        height: 1,
                        indent: 54,
                        color: Theme.of(
                          context,
                        ).colorScheme.outlineVariant.withValues(alpha: 0.5),
                      ),
                    tile,
                  ],
                ],
              ),
            )
          else
            Row(
              spacing: 12,
              children: [for (final tile in tiles) Expanded(child: tile)],
            ),
          SizedBox(height: compact ? 18 : 24),
        ],
      ],
    );
  }
}

String _danmakuSourceSummary(ExternalServiceSettings settings) {
  final enabled = <bool>[
    settings.dandanplayDanmakuEnabled,
    settings.bilibiliDanmakuEnabled,
    settings.customDanmakuEnabled,
  ].where((value) => value).length;
  return enabled == 0 ? 'Zeluna' : 'Zeluna + $enabled 个';
}

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.settings),
      builder: (context, state) {
        final windows = AppLayout.isWindows(context);
        void back() => safeNavigateBack(
          context,
          fallbackRoute: windows ? '/settings' : '/profile',
        );
        final account = PageAccount(ref);
        Future<void> openAnimePreferences() async {
          if (account.current == null ||
              !account.controller.hasAnimeRouting ||
              ModalRoute.isCurrentOf(context) != true) {
            return;
          }
          final expired = await Navigator.of(context).push<bool>(
            MaterialPageRoute(
              builder: (_) => AnimePlaybackSettingsPage(account: account),
            ),
          );
          if (expired == true && context.mounted) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                const SnackBar(content: Text('账号已切换，已退出原账号的番剧偏好')),
              );
          }
        }

        final view = PlaybackSettingsView(
          key: account.key,
          settings: state.settings,
          onAnimePreferences: account.controller.hasAnimeRouting
              ? openAnimePreferences
              : null,
          onChanged: (settings) {
            if (account.current != null) {
              account.controller.updateSettings(settings);
            }
          },
          onBack: back,
          showHeader: !windows,
        );
        if (!windows) return view;
        return AppChrome(
          active: ChromeDestination.settings,
          title: '播放设置',
          showSearch: false,
          onBack: back,
          child: view,
        );
      },
    );
  }
}

class PlaybackSettingsView extends StatefulWidget {
  const PlaybackSettingsView({
    super.key,
    required this.settings,
    required this.onChanged,
    required this.onBack,
    this.onAnimePreferences,
    this.compact = false,
    this.showHeader = true,
    this.subject,
    this.episode,
    this.line,
    this.playbackMessage,
    this.superResolutionStatus,
    this.currentPosition,
    this.totalDuration,
    this.readPosition,
    this.detectedSkipSegments = const [],
    this.sleepTimer,
  });

  final PlaybackSettings settings;
  final ValueChanged<PlaybackSettings> onChanged;
  final VoidCallback onBack;
  final VoidCallback? onAnimePreferences;
  final bool compact;
  final bool showHeader;
  final AnimeSubject? subject;
  final AnimeEpisode? episode;
  final PlaybackLine? line;
  final String? playbackMessage;
  final Widget? superResolutionStatus;
  final Duration? currentPosition;
  final Duration? totalDuration;
  final ValueGetter<Duration>? readPosition;
  final List<SkipSegment> detectedSkipSegments;
  final SleepTimerController? sleepTimer;

  @override
  State<PlaybackSettingsView> createState() => _PlaybackSettingsViewState();
}

// Volume changes can arrive every frame. Only replace sections whose
// visible inputs changed. Callbacks always read the latest settings.
class _PlaybackSettingsViewState extends State<PlaybackSettingsView> {
  final _title = _SectionContent();
  final _keys = _SectionContent();
  final _picture = _SectionContent();
  final _jump = _SectionContent();
  final _skip = _SectionContent();
  final _behavior = _SectionContent();

  bool get compact => widget.compact;
  PlaybackSettings get settings => widget.settings;
  void onChanged(PlaybackSettings next) => widget.onChanged(next);
  @override
  Widget build(BuildContext context) {
    final narrow = compact || MediaQuery.sizeOf(context).width < 620;
    final subject = widget.subject;
    final content = <Widget>[
      if (widget.showHeader)
        _title(
          (compact,),
          () => _SettingsTitle(onBack: () => widget.onBack(), compact: compact),
        ),
      if (compact) ...[
        SettingsDisclosure(
          icon: Icons.info_outline_rounded,
          title: '播放信息',
          subtitle: '查看当前内容与播放状态',
          child: _PlaybackInfoContent(
            subject: subject,
            episode: widget.episode,
            line: widget.line,
            playbackMessage: widget.playbackMessage,
          ),
        ),
        const SizedBox(height: 8),
      ],
      _keys(
        (
          settings.keyboardShortcutsEnabled,
          settings.shortcutPlayPause,
          settings.shortcutSeek,
          settings.shortcutVolume,
          settings.shortcutFullscreen,
          settings.shortcutMute,
          settings.shortcutReload,
          settings.rewindSeconds,
          settings.forwardSeconds,
        ),
        () => SettingsDisclosure(
          icon: Icons.keyboard_alt_outlined,
          title: '按键说明',
          subtitle: '查看并管理播放器键盘操作',
          child: _ShortcutHelpContent(read: () => widget),
        ),
      ),
      SizedBox(height: compact ? 16 : 22),
      _section(
        Icons.volume_up_outlined,
        '声音',
        '放大播放器的最大音量',
        _VolumeCard(settings: settings, onChanged: onChanged),
      ),
      _pictureSettings(),
      _jump(
        (compact, settings.rewindSeconds, settings.forwardSeconds),
        () => _section(
          Icons.fast_forward_rounded,
          '进度跳转',
          '设置播放器每次快退和快进的时长',
          SettingsCard(
            children: [
              for (final backwards in const [true, false])
                choice<int>(
                  backwards ? '快退时间' : '快进时间',
                  backwards ? '每次快退操作跳过的时长' : '每次快进操作跳过的时长',
                  backwards ? settings.rewindSeconds : settings.forwardSeconds,
                  const [5, 10, 15, 30, 60, 90],
                  (value) => '$value 秒',
                  (value) => backwards
                      ? settings.copyWith(rewindSeconds: value)
                      : settings.copyWith(forwardSeconds: value),
                ),
            ],
          ),
        ),
      ),
      _skip(
        (
          compact,
          subject?.identityKey,
          widget.currentPosition != null,
          widget.detectedSkipSegments,
          settings.skipIntroStartSeconds,
          settings.skipIntroSeconds,
          settings.skipOutroStartSeconds,
          settings.skipOutroEndSeconds,
          settings.skipOutroSeconds,
          settings.autoSkipOp,
          settings.autoSkipEd,
          settings.subjectSkipTimings,
        ),
        () => _section(
          Icons.skip_next_rounded,
          '片头片尾跳过',
          '识别到区间时提示跳过，手动设置优先',
          _SkipTimingControls(
            key: ValueKey(subject?.identityKey),
            read: () => widget,
          ),
        ),
      ),
      if (widget.sleepTimer case final timer?)
        _section(Icons.bedtime_outlined, '睡眠定时', '定时结束后暂停播放', _timer(timer)),
      _behavior(
        (
          compact,
          settings.autoNext,
          settings.autoSwitchLine,
          settings.rememberLine,
          widget.onAnimePreferences != null,
          settings.autoFullscreen,
        ),
        () => _section(
          Icons.playlist_play_rounded,
          '播放行为',
          '管理连续播放、失败恢复和全屏行为',
          SettingsCard(
            children: [
              SettingsSwitchRow(
                title: '自动续播',
                subtitle: '当前内容结束后自动播放下一集',
                value: settings.autoNext,
                onChanged: (value) =>
                    onChanged(settings.copyWith(autoNext: value)),
              ),
              SettingsSwitchRow(
                title: '失败时自动换线',
                subtitle: '起播失败或播放中断时换线。动画长时间卡住时，会优先尝试已验证的备线',
                value: settings.autoSwitchLine,
                onChanged: (value) =>
                    onChanged(settings.copyWith(autoSwitchLine: value)),
              ),
              SettingsSwitchRow(
                title: '线路记忆',
                subtitle: '记住每部作品的成功线路，并提前准备下一集线路',
                value: settings.rememberLine,
                onChanged: (value) =>
                    onChanged(settings.copyWith(rememberLine: value)),
              ),
              if (widget.onAnimePreferences != null)
                SettingsActionRow(
                  title: '番剧播放偏好',
                  subtitle: '来源顺序、画质、字幕与自动学习',
                  onTap: () => widget.onAnimePreferences?.call(),
                ),
              SettingsSwitchRow(
                title: '自动全屏',
                subtitle: '首次进入播放页面时自动切换全屏',
                value: settings.autoFullscreen,
                onChanged: (value) =>
                    onChanged(settings.copyWith(autoFullscreen: value)),
              ),
            ],
          ),
        ),
      ),
    ];
    return Scaffold(
      backgroundColor: compact ? Colors.transparent : null,
      body: SafeArea(
        left: !compact,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            narrow ? 14 : 28,
            compact ? 4 : 0,
            narrow ? 14 : 28,
            compact ? 24 : 48,
          ),
          children: [
            Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 780),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: content,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget choice<T>(
    String title,
    String subtitle,
    T value,
    List<T> options,
    String Function(T) label,
    PlaybackSettings Function(T) apply, {
    String Function(T)? describe,
  }) => SettingsChoiceRow<T>(
    title: title,
    subtitle: subtitle,
    value: value,
    options: options,
    labelOf: label,
    descriptionOf: describe,
    presentation: compact
        ? SettingsChoicePresentation.inline
        : SettingsChoicePresentation.sheet,
    onChanged: (next) => onChanged(apply(next)),
  );

  Widget _pictureSettings() {
    final support = Anime4KShaderManager.currentPlatformSupport;
    final enhancing = support.supported && settings.superResolution;
    return _picture(
      (
        compact,
        support.supported,
        support.reason,
        enhancing ? widget.superResolutionStatus : null,
        settings.superResolution,
        settings.superResolutionTier,
        settings.superResolutionMode,
        settings.superResolutionCustomShaders,
        settings.videoScale,
        settings.speed,
      ),
      () => _section(
        Icons.tune_rounded,
        '画面与速度',
        '实时调整画质、显示比例和播放速度',
        SettingsCard(
          children: [
            SettingsSwitchRow(
              title: '超分辨率',
              subtitle: support.supported
                  ? '使用 Anime4K 实时增强画面清晰度'
                  : (support.reason ?? '当前设备不支持实时超分'),
              value: settings.superResolution,
              onChanged: support.supported
                  ? (value) =>
                        onChanged(settings.copyWith(superResolution: value))
                  : null,
            ),
            if (enhancing) ...[
              ?widget.superResolutionStatus,
              choice(
                '画质档位',
                Anime4KTier.fromSetting(
                  settings.superResolutionTier,
                ).description,
                settings.superResolutionTier,
                const ['quality', 'balance', 'efficiency', 'custom'],
                (value) => Anime4KTier.fromSetting(value).label,
                (value) => settings.copyWith(superResolutionTier: value),
                describe: (value) => Anime4KTier.fromSetting(value).description,
              ),
              // Custom chains have no predefined mode.
              if (settings.superResolutionTier == 'custom')
                _Anime4KShaderPicker(
                  selected: settings.superResolutionCustomShaders,
                  onChanged: (value) => onChanged(
                    settings.copyWith(superResolutionCustomShaders: value),
                  ),
                )
              else
                choice(
                  '超分模式',
                  Anime4KMode.fromSetting(
                    settings.superResolutionMode,
                  ).description,
                  settings.superResolutionMode,
                  const ['a', 'b', 'c', 'aa', 'bb', 'ca'],
                  (value) => Anime4KMode.fromSetting(value).label,
                  (value) => settings.copyWith(superResolutionMode: value),
                  describe: (value) =>
                      Anime4KMode.fromSetting(value).detailedDescription,
                ),
            ],
            choice(
              '画面尺寸',
              '选择视频在播放器中的显示方式',
              settings.videoScale,
              const ['适应', '铺满', '拉伸', '16:9', '4:3', '原始'],
              (value) => value,
              (value) => settings.copyWith(videoScale: value),
            ),
            choice<double>(
              '播放速度',
              '立即应用到当前播放内容',
              settings.speed,
              const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0],
              _speedLabel,
              (value) => settings.copyWith(speed: value),
            ),
          ],
        ),
      ),
    );
  }

  Widget _timer(SleepTimerController timer) => ListenableBuilder(
    listenable: timer,
    builder: (context, _) {
      final primary = Theme.of(context).colorScheme.primary;
      Widget option(String title, bool selected, VoidCallback activate) =>
          ChoiceChip(
            visualDensity: VisualDensity.compact,
            label: Text(title),
            selected: selected,
            onSelected: (_) => activate(),
          );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              option('关闭', !timer.isActive, timer.setOff),
              option(
                '播完本集',
                timer.mode == SleepTimerMode.endOfEpisode,
                timer.setEndOfEpisode,
              ),
              for (final m in const [15, 30, 60])
                option(
                  '$m分钟',
                  timer.countdownDuration == Duration(minutes: m),
                  () => timer.startCountdown(Duration(minutes: m)),
                ),
            ],
          ),
          if (timer.isActive) ...[
            const SizedBox(height: 10),
            Row(
              spacing: 6,
              children: [
                Icon(Icons.bedtime_rounded, size: 14, color: primary),
                Text(
                  timer.mode == SleepTimerMode.endOfEpisode
                      ? '本集播完后自动暂停播放'
                      : '将在 ${timer.badgeLabel} 后自动暂停播放',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: primary,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ],
        ],
      );
    },
  );

  Widget _section(IconData icon, String title, String subtitle, Widget child) =>
      Builder(
        builder: (context) {
          final scheme = Theme.of(context).colorScheme;
          return Padding(
            padding: EdgeInsets.only(bottom: compact ? 16 : 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
                  child: Row(
                    children: [
                      Icon(icon, size: 15, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Text(
                        title,
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                      ),
                      if (!compact) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                child,
              ],
            ),
          );
        },
      );
}

class _SectionContent {
  Record? _inputs;
  Widget? _content;
  Widget call(Record inputs, Widget Function() build) {
    if (_inputs != inputs) {
      _content = build();
      _inputs = inputs;
    }
    return _content!;
  }
}

class _SkipTimingControls extends StatefulWidget {
  const _SkipTimingControls({super.key, required this.read});
  final PlaybackSettingsView Function() read;
  @override
  State<_SkipTimingControls> createState() => _SkipTimingControlsState();
}

class _SkipTimingControlsState extends State<_SkipTimingControls> {
  PlaybackSettingsView get view => widget.read();
  PlaybackSettings get settings => view.settings;
  // A zero/zero override is not persisted; keep the editor open while entering it.
  late bool editingOverride = settings.subjectSkipTimings.containsKey(
    view.subject?.identityKey,
  );

  @override
  Widget build(BuildContext context) {
    final key = view.subject?.identityKey;
    final individual =
        key != null &&
        (editingOverride || settings.subjectSkipTimings.containsKey(key));
    final timing = individual
        ? settings.subjectSkipTimings[key] ?? const SkipTiming()
        : settings.globalSkipTiming;
    void save({
      int? introStart,
      int? intro,
      int? outroStart,
      int? outroEnd,
      int? outro,
    }) {
      final value = SkipTiming(
        introStartSeconds: introStart ?? timing.introStartSeconds,
        introSeconds: intro ?? timing.introSeconds,
        outroStartSeconds: outroStart ?? timing.outroStartSeconds,
        outroEndSeconds: outroEnd ?? timing.outroEndSeconds,
        outroSeconds: outro ?? timing.outroSeconds,
      );
      view.onChanged(
        individual
            ? settings.withSubjectSkip(key, value)
            : settings.copyWith(
                skipIntroStartSeconds: value.introStartSeconds,
                skipOutroStartSeconds: value.outroStartSeconds,
                skipOutroEndSeconds: value.outroEndSeconds,
                skipIntroSeconds: value.introSeconds,
                skipOutroSeconds: value.outroSeconds,
              ),
      );
    }

    Widget step(
      String label,
      int seconds,
      ValueChanged<int> change, {
      bool legacy = false,
    }) {
      final colors = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: colors.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 1,
                    children: [
                      Text(
                        label,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        skipTimeLabel(Duration(seconds: seconds)),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: seconds > 0
                              ? colors.primary
                              : colors.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                if (view.currentPosition != null && !legacy)
                  IconButton(
                    tooltip: '以当前进度设为$label',
                    icon: const Icon(Icons.flag_outlined, size: 17),
                    onPressed: () => change(
                      (view.readPosition?.call() ?? view.currentPosition!)
                          .inSeconds,
                    ),
                  ),
                IconButton.filledTonal(
                  tooltip: '$label减 5 秒',
                  onPressed: seconds > 0
                      ? () => change(seconds < 5 ? 0 : seconds - 5)
                      : null,
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: const Icon(Icons.remove_rounded),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  tooltip: '$label加 5 秒',
                  onPressed: legacy && seconds >= 300
                      ? null
                      : () => change(
                          legacy ? (seconds + 5).clamp(0, 300) : seconds + 5,
                        ),
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: const Icon(Icons.add_rounded),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SettingsSwitchRow(
          title: '自动跳过识别到的片头',
          value: settings.autoSkipOp,
          onChanged: (v) => view.onChanged(settings.copyWith(autoSkipOp: v)),
        ),
        SettingsSwitchRow(
          title: '自动跳过识别到的片尾',
          value: settings.autoSkipEd,
          onChanged: (v) => view.onChanged(settings.copyWith(autoSkipEd: v)),
        ),
        if (key != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Theme.of(
                  context,
                ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.42),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: Theme.of(
                    context,
                  ).colorScheme.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8,
                  children: [
                    Icon(
                      view.detectedSkipSegments.isEmpty
                          ? Icons.info_outline_rounded
                          : Icons.auto_awesome_rounded,
                      size: 16,
                      color: view.detectedSkipSegments.isEmpty
                          ? Theme.of(context).colorScheme.onSurfaceVariant
                          : Theme.of(context).colorScheme.primary,
                    ),
                    Expanded(
                      child: Text(
                        view.detectedSkipSegments.isEmpty
                            ? '暂未识别到本集片头片尾，可手动标记'
                            : view.detectedSkipSegments
                                  .map(
                                    (s) =>
                                        '${s.shortLabel} ${skipTimeLabel(s.start)} - ${skipTimeLabel(s.end)} · ${s.source.label}',
                                  )
                                  .join('\n'),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          height: 1.45,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (key != null)
          SettingsSwitchRow(
            title: '当前番剧单独设置',
            subtitle: individual ? '只影响这部番剧' : '使用全局默认，以下调整对所有番剧生效',
            value: individual,
            onChanged: (enabled) {
              setState(() => editingOverride = enabled);
              view.onChanged(
                settings.withSubjectSkip(key, enabled ? timing : null),
              );
            },
          ),
        step('片头起点', timing.introStartSeconds, (v) => save(introStart: v)),
        step('片头终点', timing.introSeconds, (v) => save(intro: v)),
        step('片尾起点', timing.outroStartSeconds, (v) => save(outroStart: v)),
        step('片尾终点', timing.outroEndSeconds, (v) => save(outroEnd: v)),
        if (timing.outroSeconds > 0)
          step(
            '旧版片尾倒数',
            timing.outroSeconds,
            (v) => save(outro: v),
            legacy: true,
          ),
      ],
    );
  }
}

class _SettingsTitle extends StatelessWidget {
  const _SettingsTitle({
    required this.onBack,
    required this.compact,
    this.title = '播放设置',
    this.subtitle = '调整画面、声音和播放器行为',
  });

  final VoidCallback onBack;
  final bool compact;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(0, compact ? 4 : 14, 0, compact ? 12 : 20),
      child: Column(
        children: [
          Row(
            children: [
              if (!compact) ...[
                IconButton.filledTonal(
                  key: const ValueKey('playback_settings_back'),
                  tooltip: '返回',
                  onPressed: onBack,
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style:
                          (compact
                                  ? Theme.of(context).textTheme.titleMedium
                                  : Theme.of(context).textTheme.headlineSmall)
                              ?.copyWith(
                                color: context.ink,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3,
                              ),
                    ),
                    if (!compact) ...[
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: context.inkMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (compact)
                IconButton(
                  key: const ValueKey('playback_settings_close'),
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: onBack,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 20,
                    color: scheme.onSurface,
                  ),
                ),
            ],
          ),
          if (compact) ...[
            const SizedBox(height: 8),
            Divider(
              height: 1,
              thickness: 0.75,
              color: scheme.outlineVariant.withValues(alpha: 0.55),
            ),
          ],
        ],
      ),
    );
  }
}

class _PlaybackInfoContent extends StatelessWidget {
  const _PlaybackInfoContent({
    required this.subject,
    required this.episode,
    required this.line,
    required this.playbackMessage,
  });

  final AnimeSubject? subject;
  final AnimeEpisode? episode;
  final PlaybackLine? line;
  final String? playbackMessage;

  String get _contentTitle {
    final title = subject?.title.trim();
    final episodeText = episode == null ? '' : ' · 第${episode!.displayNumber}集';
    if (title == null || title.isEmpty) return '未选择内容$episodeText';
    return '$title$episodeText';
  }

  @override
  Widget build(BuildContext context) {
    final rows = [
      ('内容', _contentTitle),
      ('清晰度', _textOrFallback(line?.quality)),
      ('格式', _textOrFallback(line?.format)),
      ('状态', _playbackStatusText(line, playbackMessage)),
      ('延迟', _latencyText(line?.latency)),
      ('大小', _textOrFallback(line?.sizeLabel)),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (label, value) in rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 64,
                    child: Text(
                      label,
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: context.inkFaint),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      value,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(
                        context,
                      ).textTheme.bodyMedium?.copyWith(color: context.inkMuted),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ShortcutHelpContent extends StatelessWidget {
  const _ShortcutHelpContent({required this.read});
  final PlaybackSettingsView Function() read;
  PlaybackSettings get settings => read().settings;
  void onChanged(PlaybackSettings next) => read().onChanged(next);

  @override
  Widget build(BuildContext context) {
    final enabled = settings.keyboardShortcutsEnabled;
    Widget shortcut(
      List<String> keys,
      String title,
      String subtitle,
      bool checked,
      PlaybackSettings Function(bool) change,
    ) {
      void toggle(bool next) => onChanged(change(next));
      return Opacity(
        opacity: enabled ? 1 : .48,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: enabled ? () => toggle(!checked) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              spacing: 8,
              children: [
                keyCaps(keys),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Text(
                        title,
                        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                          color: context.ink,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        subtitle,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: context.inkMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  key: ValueKey('shortcut_switch_$title'),
                  value: checked,
                  onChanged: enabled ? toggle : null,
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsSwitchRow(
            title: '启用键盘控制',
            subtitle: '允许桌面端播放器响应键盘操作',
            value: enabled,
            onChanged: (value) =>
                onChanged(settings.copyWith(keyboardShortcutsEnabled: value)),
          ),
          Divider(
            height: 1,
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          shortcut(
            const ['Space', 'K'],
            '播放与暂停',
            '切换当前内容的播放状态',
            settings.shortcutPlayPause,
            (value) => settings.copyWith(shortcutPlayPause: value),
          ),
          shortcut(
            const ['←', '→'],
            '快退与快进',
            '每次跳转 ${settings.rewindSeconds} / ${settings.forwardSeconds} 秒',
            settings.shortcutSeek,
            (value) => settings.copyWith(shortcutSeek: value),
          ),
          shortcut(
            const ['↑', '↓'],
            '音量调节',
            '提高或降低播放器音量',
            settings.shortcutVolume,
            (value) => settings.copyWith(shortcutVolume: value),
          ),
          shortcut(
            const ['F'],
            '全屏切换',
            '进入或退出全屏播放',
            settings.shortcutFullscreen,
            (value) => settings.copyWith(shortcutFullscreen: value),
          ),
          shortcut(
            const ['M'],
            '静音',
            '切换静音和恢复声音',
            settings.shortcutMute,
            (value) => settings.copyWith(shortcutMute: value),
          ),
          shortcut(
            const ['R'],
            '重载线路',
            '重新连接当前播放线路',
            settings.shortcutReload,
            (value) => settings.copyWith(shortcutReload: value),
          ),
          Opacity(
            opacity: enabled ? 1 : .48,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
              child: Row(
                spacing: 8,
                children: [
                  keyCaps(const ['Esc'], runSpacing: 0),
                  Expanded(
                    child: Text(
                      '关闭面板或退出全屏',
                      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        color: context.inkMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  static Widget keyCaps(List<String> keys, {double runSpacing = 5}) => SizedBox(
    width: 96,
    child: Wrap(
      spacing: 5,
      runSpacing: runSpacing,
      children: [for (final keyLabel in keys) _KeyCap(keyLabel)],
    ),
  );
}

class _KeyCap extends StatelessWidget {
  const _KeyCap(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: context.inkFaint),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: context.ink,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }
}

String _textOrFallback(String? value) {
  final text = value?.trim();
  if (text == null || text.isEmpty) return '未知';
  return text;
}

String _playbackStatusText(PlaybackLine? line, String? playbackMessage) {
  final message = playbackMessage?.trim();
  if (line == null) return message?.isNotEmpty == true ? message! : '等待选线';
  // Route failures through playbackLineFailureLabel instead of surfacing
  // line.message directly. The raw message is resolver-internal text -- things
  // like "HLS 子清单已经失效。" or "DASH 清单没有可验证的初始化或媒体分片。" --
  // and this status row is user-facing.
  if (!line.available) return playbackLineFailureLabel(line);
  if ((line.url ?? '').trim().isEmpty) return playbackLineFailureLabel(line);
  return message?.isNotEmpty == true ? message! : '可播放';
}

String _latencyText(Duration? value) {
  if (value == null) return '未知';
  return '${value.inMilliseconds} ms';
}

class _VolumeCard extends StatelessWidget {
  const _VolumeCard({required this.settings, required this.onChanged});

  final PlaybackSettings settings;
  final ValueChanged<PlaybackSettings> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: dark ? 0.55 : 0.78),
          width: 0.75,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '音量增强',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: settings.volumeBoost > 0
                        ? scheme.primary.withValues(alpha: 0.14)
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      '+${(settings.volumeBoost * 100).round()}%',
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: settings.volumeBoost > 0
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('volume_boost_reset'),
                  tooltip: '恢复默认',
                  visualDensity: VisualDensity.compact,
                  onPressed: () =>
                      onChanged(settings.copyWith(volumeBoost: 0.26)),
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
              ),
              child: Slider(
                key: const ValueKey('volume_boost_slider'),
                value: settings.volumeBoost,
                min: 0,
                max: 1,
                onChanged: (value) =>
                    onChanged(settings.copyWith(volumeBoost: value)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  Text(
                    '0%',
                    style: Theme.of(
                      context,
                    ).textTheme.labelSmall?.copyWith(color: context.inkFaint),
                  ),
                  const Spacer(),
                  Text(
                    '+50%',
                    style: Theme.of(
                      context,
                    ).textTheme.labelSmall?.copyWith(color: context.inkFaint),
                  ),
                  const Spacer(),
                  Text(
                    '+100%',
                    style: Theme.of(
                      context,
                    ).textTheme.labelSmall?.copyWith(color: context.inkFaint),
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

class ServiceSettingsPage extends ConsumerWidget {
  const ServiceSettingsPage({super.key, required this.kind});

  final String kind;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return AsyncAnimeGate(
      select: (state) => (state.accountSession, state.services),
      builder: (context, state) {
        final form = _ServiceForm(context, PageAccount(ref), state.services);
        void back() => safeNavigateBack(context, fallbackRoute: '/settings');
        final fields = switch (kind) {
          'danmaku' => form.danmaku(),
          'playback' => form.playback(),
          _ => const [
            _InfoCard(title: '未知设置', lines: ['这个页面暂时没有可调整的设置。']),
          ],
        };
        if (AppLayout.isWindows(context)) {
          return AppChrome(
            active: ChromeDestination.settings,
            title: switch (kind) {
              'danmaku' => '弹幕来源',
              'playback' => '在线服务',
              _ => '外部服务',
            },
            showSearch: false,
            onBack: back,
            child: ListView(
              padding: context.pagePadding,
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: fields,
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        return Scaffold(
          body: SafeArea(
            child: Stack(
              children: [
                ListView(
                  padding: const EdgeInsets.fromLTRB(8, 0, 12, 120),
                  children: [
                    _SettingsTitle(
                      onBack: back,
                      compact: false,
                      title: '外部服务',
                      subtitle: '管理资料来源与第三方接口',
                    ),
                    const SizedBox(height: 12),
                    ...fields,
                  ],
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: Center(child: BackPill(onBack: back)),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ServiceForm {
  _ServiceForm(this.context, this.owner, this.settings);

  final BuildContext context;
  final PageAccount owner;
  final ExternalServiceSettings settings;

  SettingsSwitchRow _switch(
    String title,
    bool value,
    ExternalServiceSettings? Function(ExternalServiceSettings, bool) change, {
    String? subtitle,
  }) => SettingsSwitchRow(
    title: title,
    value: value,
    subtitle: subtitle,
    onChanged: (enabled) {
      final current = owner.current?.services;
      if (current == null) return;
      final next = change(current, enabled);
      if (next != null) owner.controller.updateServices(next);
    },
  );

  List<Widget> _cards(_InfoCard info, List<Widget> rows) => [
    info,
    const SizedBox(height: 12),
    SettingsCard(children: rows),
  ];

  List<Widget> playback() {
    final endpoint = settings.playbackBackendEndpoint.trim();
    final selfHosted = settings.playbackBackendSelfHosted;
    final cleartext = Uri.tryParse(endpoint)?.scheme == 'http';
    final endpointLabel = endpoint.isEmpty
        ? '未配置'
        : selfHosted
        ? cleartext
              ? '自托管 HTTP（不安全） · $endpoint'
              : '自托管 HTTPS · $endpoint'
        : '官方 HTTPS · $endpoint';
    return _cards(
      _InfoCard(
        title: '在线内容服务',
        lines: [
          settings.activeBackendUri == null
              ? '未启用，请检查服务地址和安全设置'
              : '已启用，连接状态以实际加载结果为准',
          '保存有效地址后，应用会自动启用在线服务，获取作品资料与播放地址。',
          '官方服务只接受 HTTPS。自托管 HTTP 需要单独授权，且不会携带云账号凭据。',
        ],
      ),
      [
        _switch(
          '使用自托管服务（高级）',
          selfHosted,
          (current, enabled) => current.copyWith(
            playbackBackendSelfHosted: enabled,
            playbackBackendEndpoint: enabled
                ? ''
                : defaultPlaybackBackendEndpoint,
            playbackBackendEnabled: !enabled && current.playbackBackendEnabled,
            allowInsecurePlaybackBackend: false,
          ),
          subtitle: selfHosted
              ? '地址由你维护；HTTPS 仍是推荐方式'
              : '关闭时使用 Zeluna 官方 HTTPS 服务',
        ),
        if (selfHosted)
          SettingsSwitchRow(
            title: '允许不安全 HTTP',
            subtitle: settings.allowInsecurePlaybackBackend
                ? '已允许；流量可能被读取或篡改，且不会发送账号凭据'
                : '默认关闭，仅为无法配置 HTTPS 的自托管服务保留',
            value: settings.allowInsecurePlaybackBackend,
            onChanged: (value) async {
              if (value && !await _confirmInsecurePlaybackBackend(context)) {
                return;
              }
              final current = owner.current?.services;
              if (current == null ||
                  !current.playbackBackendSelfHosted ||
                  current.playbackBackendEndpoint !=
                      settings.playbackBackendEndpoint) {
                return;
              }
              owner.controller.updateServices(
                current.copyWith(
                  allowInsecurePlaybackBackend: value,
                  playbackBackendEnabled:
                      (value || !cleartext) && current.playbackBackendEnabled,
                ),
              );
            },
          ),
        SettingsActionRow(
          title: '服务地址',
          subtitle: endpointLabel,
          onTap: () => _showEndpointEditor(playback: true),
        ),
      ],
    );
  }

  Future<bool> _confirmInsecurePlaybackBackend(BuildContext context) async {
    return confirmAction(
      context,
      title: '允许不安全 HTTP？',
      message:
          'HTTP 流量可能被同一网络中的其他人读取或篡改。此模式只用于你主动配置的自托管服务，Zeluna 不会向它发送你的云账号登录凭据。',
      confirm: '仍然允许',
      confirmKey: const ValueKey('confirm_insecure_playback_backend'),
    );
  }

  List<Widget> danmaku() => _cards(
    const _InfoCard(
      title: '弹幕源：Zeluna / 弹弹play开放弹幕网络 / Bilibili / 自建弹幕库',
      lines: [
        'Zeluna 用户弹幕默认接入：游客可读取，登录后可发送，也可删除自己发送的弹幕。',
        '弹弹play开放弹幕网络由 Zeluna 服务端安全接入，客户端无需填写或保存开放平台密钥。',
        '通过 B 站公开番剧搜索匹配到对应分集，再读取该集的公开弹幕。',
        '你也可以填自己的弹幕接口，作为补充来源。',
      ],
    ),
    [
      _switch(
        '启用弹弹play开放弹幕网络',
        settings.dandanplayDanmakuEnabled,
        (s, v) => s.copyWith(dandanplayDanmakuEnabled: v),
        subtitle: '由 Zeluna 服务端安全接入，无需填写密钥',
      ),
      SettingsActionRow(
        title: '弹弹play开放弹幕网络',
        subtitle: '官方网站：www.dandanplay.com',
        icon: Icons.open_in_new,
        onTap: () => _openDandanplayWebsite(context),
      ),
      _switch(
        '启用 Bilibili 弹幕',
        settings.bilibiliDanmakuEnabled,
        (s, v) => s.copyWith(bilibiliDanmakuEnabled: v),
      ),
      _switch(
        '启用自建弹幕库',
        settings.customDanmakuEnabled,
        (s, v) => s.copyWith(customDanmakuEnabled: v),
      ),
      SettingsActionRow(
        title: '自建接口地址',
        subtitle: settings.customDanmakuEndpoint.isEmpty
            ? '未填写'
            : settings.customDanmakuEndpoint,
        onTap: () => _showEndpointEditor(playback: false),
      ),
    ],
  );

  Future<void> _openDandanplayWebsite(BuildContext context) async {
    var launched = false;
    try {
      launched = await launchUrl(
        _dandanplayWebsiteUri,
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {}
    if (launched || !context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('没有找到可以打开官网的应用')));
  }

  void _showEndpointEditor({required bool playback}) {
    final original = playback
        ? settings.playbackBackendEndpoint
        : settings.customDanmakuEndpoint;
    var input = original;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: playback,
      builder: (sheetContext) {
        void save() {
          final settings = owner.current?.services;
          if (settings == null) {
            Navigator.of(sheetContext).pop();
            return;
          }
          if (!playback) {
            owner.controller.updateServices(
              settings.copyWith(customDanmakuEndpoint: input.trim()),
            );
          } else {
            final value = input.trim().replaceFirst(RegExp(r'/+$'), '');
            final next = settings.copyWith(
              playbackBackendEndpoint: value,
              allowInsecurePlaybackBackend: settings.insecureBackendAllowed,
              playbackBackendSelfHosted:
                  settings.playbackBackendSelfHosted ||
                  value != defaultPlaybackBackendEndpoint,
              playbackBackendEnabled:
                  value.isNotEmpty && settings.playbackBackendEnabled,
            );
            if (value.isNotEmpty && next.configuredBackendUri == null) {
              final isCleartext = Uri.tryParse(value)?.scheme == 'http';
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    isCleartext
                        ? '请先开启“自托管服务”和“允许不安全 HTTP”'
                        : '请输入有效的 HTTPS 地址',
                  ),
                ),
              );
              return;
            }
            owner.controller.updateServices(next);
          }
          Navigator.of(sheetContext).pop();
        }

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              18,
              20,
              MediaQuery.viewInsetsOf(sheetContext).bottom + 20,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 14,
              children: [
                TextFormField(
                  key: playback
                      ? const ValueKey('playback_backend_endpoint_field')
                      : null,
                  initialValue: original,
                  onChanged: (value) => input = value,
                  keyboardType: playback ? TextInputType.url : null,
                  autocorrect: !playback,
                  decoration: playback
                      ? const InputDecoration(
                          labelText: '服务地址',
                          hintText: 'https://api.example.com',
                        )
                      : const InputDecoration(labelText: '自建弹幕接口地址'),
                ),
                FilledButton(
                  key: playback
                      ? const ValueKey('save_playback_backend_endpoint')
                      : null,
                  onPressed: save,
                  child: const Text('保存'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({required this.title, required this.lines});

  final String title;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                color: context.ink,
                fontWeight: FontWeight.w900,
              ),
            ),
            const SizedBox(height: 10),
            for (final line in lines)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  line,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: context.inkMuted,
                    height: 1.35,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shader picker for the custom tier.
///
/// Expands in place inside the settings panel rather than opening a bottom
/// sheet: the sheet covered the video, and on the desktop panel a modal for a
/// checkbox list was heavier than the choice warrants. Ticking a shader applies
/// it immediately, so there is no confirm button to reach for.
class _Anime4KShaderPicker extends StatefulWidget {
  const _Anime4KShaderPicker({required this.selected, required this.onChanged});

  final List<String> selected;
  final ValueChanged<List<String>> onChanged;

  @override
  State<_Anime4KShaderPicker> createState() => _Anime4KShaderPickerState();
}

class _Anime4KShaderPickerState extends State<_Anime4KShaderPicker> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final validCount = widget.selected
        .where(Anime4KShaderManager.availableShaderFileNames.contains)
        .length;
    return Column(
      children: [
        InkWell(
          key: const ValueKey('setting_choice_高级着色器'),
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: () => setState(() => _expanded = !_expanded),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 68),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 3,
                      children: [
                        Text(
                          '高级着色器',
                          style: Theme.of(context).textTheme.bodyLarge
                              ?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                        Text(
                          validCount == 0 ? '尚未选择' : '已选择 $validCount 个',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: validCount == 0
                                    ? scheme.error
                                    : scheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '$validCount/${Anime4KShaderManager.availableShaderFileNames.length}',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: _expanded ? 0.25 : 0,
                    duration: AppMotion.quick,
                    child: Icon(
                      Icons.chevron_right_rounded,
                      color: scheme.onSurfaceVariant,
                      size: 21,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: AppMotion.quick,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _expanded
              ? _buildShaderList(context)
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  void _toggle(String shader, bool enabled) {
    final chosen = widget.selected
        .where(Anime4KShaderManager.availableShaderFileNames.contains)
        .toSet();
    if (enabled) {
      chosen.add(shader);
    } else {
      chosen.remove(shader);
    }
    // Emit in catalog order so the chain stays in a valid shader sequence
    // regardless of the order the user ticked things.
    widget.onChanged(
      Anime4KShaderManager.availableShaderFileNames
          .where(chosen.contains)
          .toList(growable: false),
    );
  }

  Widget _buildShaderList(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final chosen = widget.selected
        .where(Anime4KShaderManager.availableShaderFileNames.contains)
        .toSet();
    final categories = <String, List<String>>{};
    for (final shader in Anime4KShaderManager.availableShaderFileNames) {
      categories
          .putIfAbsent(
            Anime4KShaderManager.shaderCategory(shader),
            () => <String>[],
          )
          .add(shader);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (chosen.isNotEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(0, 4, 8, 0),
                  child: TextButton(
                    onPressed: () => widget.onChanged(const []),
                    child: const Text('清空'),
                  ),
                ),
              ),
            for (final category in categories.entries) ...[
              Padding(
                padding: EdgeInsets.fromLTRB(
                  14,
                  category.key == categories.keys.first && chosen.isEmpty
                      ? 12
                      : 6,
                  14,
                  2,
                ),
                child: Text(
                  category.key,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              for (final shader in category.value)
                CheckboxListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                  controlAffinity: ListTileControlAffinity.trailing,
                  value: chosen.contains(shader),
                  title: Text(
                    Anime4KShaderManager.shaderLabel(shader),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  onChanged: (enabled) => _toggle(shader, enabled == true),
                ),
            ],
            const SizedBox(height: 6),
          ],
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
