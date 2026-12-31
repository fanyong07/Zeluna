import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../app/desktop_window.dart';
import '../catalog/search_ranking.dart';
import '../data/anime_controller.dart';
import '../data/search_history_store.dart';
import '../domain/subject_content_type.dart';
import '../domain/anime_models.dart';
import '../theme/theme_ripple_transition.dart';
import 'app_design.dart';
import 'app_interactions.dart';
import 'page_account.dart';
import 'poster_card.dart';

export 'app_design.dart';
export 'app_empty_state.dart';
export 'section_scaffold.dart' show EmptyState, ErrorState, LoadingState;

part 'windows_chrome.dart';

class AppChrome extends StatelessWidget {
  const AppChrome({
    super.key,
    required this.active,
    required this.child,
    this.searchController,
    this.searchScope,
    this.onSearch,
    this.trailing,
    this.compactAction,
    this.showCompactTrailing = true,
    this.rightRail,
    this.bottomPlayer,
    this.title,
    this.showSearch = true,
    this.onBack,
    this.onOpenSuggestion,
    this.windowsTabs,
    this.onWindowsTitleTap,
    this.windowsHighlight = true,
  });

  final ChromeDestination active;
  final Widget child;
  final TextEditingController? searchController;
  final SubjectContentType? searchScope;
  CatalogMovieScope get _movieScope => searchScope != SubjectContentType.movie
      ? CatalogMovieScope.all
      : active == ChromeDestination.animatedFilm
      ? CatalogMovieScope.animation
      : CatalogMovieScope.regular;
  final ValueChanged<String>? onSearch;
  final Widget? trailing;
  final Widget? compactAction;
  final bool showCompactTrailing;
  final Widget? rightRail;
  final Widget? bottomPlayer;
  final String? title;
  final bool showSearch;
  final VoidCallback? onBack;
  final Widget? windowsTabs;
  final VoidCallback? onWindowsTitleTap;
  final bool windowsHighlight;

  /// Opens a suggested subject directly (usually the detail page). When null,
  /// picking a suggestion falls back to a normal keyword search.
  final ValueChanged<AnimeSubject>? onOpenSuggestion;

  static final profileHistorySectionKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    if (AppLayout.isWindows(context)) {
      return WindowsTitleBarScope(child: _WindowsChrome(chrome: this));
    }
    final width = MediaQuery.sizeOf(context).width;
    final desktop = width >= AppBreakpoints.desktop;
    final showRightRail =
        rightRail != null && width >= AppBreakpoints.extraWide;
    const railWidth = 300.0;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final mobileBottomSpace = desktop
        ? 0.0
        : AppLayout.mobileNavigationHeightFor(context) + bottomInset;

    final background = Theme.of(context).scaffoldBackgroundColor;
    return Scaffold(
      backgroundColor: background,
      body: ColoredBox(
        color: background,
        child: SafeArea(
          bottom: false,
          child: Stack(
            children: [
              Row(
                children: [
                  if (desktop)
                    _SideNavigation(active: active, bottomPlayer: bottomPlayer),
                  Expanded(
                    child: Column(
                      children: [
                        Builder(builder: _topBar),
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: Padding(
                                  padding: EdgeInsets.only(
                                    bottom: mobileBottomSpace,
                                  ),
                                  child: child,
                                ),
                              ),
                              if (showRightRail) ...[
                                const SizedBox(width: AppSpacing.lg),
                                SizedBox(
                                  width: railWidth,
                                  child: Padding(
                                    padding: const EdgeInsets.only(
                                      right: AppSpacing.lg,
                                      bottom: AppSpacing.xxl,
                                    ),
                                    child: rightRail!,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!desktop)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: SizedBox(
                    height: mobileBottomSpace,
                    child: _bottomBar(context, bottomInset),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bottomBar(BuildContext context, double bottomInset) {
    const pinned = [
      ChromeDestination.home,
      ChromeDestination.anime,
      ChromeDestination.series,
      ChromeDestination.movie,
    ];
    final last = pinned.contains(_bottomActive)
        ? ChromeDestination.favorite
        : _bottomActive;
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest.withValues(alpha: 0.97),
        border: Border(
          top: BorderSide(color: scheme.outlineVariant, width: 0.75),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: Row(
          children: [
            for (final item in [...pinned, last])
              Expanded(child: _bottomItem(context, item)),
          ],
        ),
      ),
    );
  }

  ChromeDestination get _bottomActive =>
      active == ChromeDestination.animatedFilm
      ? ChromeDestination.movie
      : active;

  Widget _bottomItem(BuildContext context, ChromeDestination item) {
    final selected = item == _bottomActive;
    final scheme = Theme.of(context).colorScheme;
    final color = selected ? scheme.primary : scheme.onSurfaceVariant;
    return Tooltip(
      message: item.label,
      child: InkWell(
        onTap: () => _go(context, selected ? active : item),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedContainer(
              duration: AppMotion.quick,
              curve: Curves.easeOutCubic,
              width: 52,
              height: 28,
              decoration: BoxDecoration(
                color: selected
                    ? scheme.primary.withValues(
                        alpha: context.isDarkMode ? 0.16 : 0.10,
                      )
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(AppRadius.pill),
              ),
              child: Icon(item.icon, size: 22, color: color),
            ),
            const SizedBox(height: 2),
            Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: color,
                fontSize: 11,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < AppBreakpoints.compact;
    final horizontal = width < AppBreakpoints.mobile ? 12.0 : 20.0;
    final mainRow = Row(
      children: [
        if (onBack != null) ...[
          AppIconButton(
            icon: Icons.arrow_back,
            tooltip: '返回',
            onPressed: onBack,
            size: 40,
          ),
          const SizedBox(width: AppSpacing.sm),
        ] else if (width < AppBreakpoints.desktop && showSearch) ...[
          const _BrandMark(compact: true),
          const SizedBox(width: AppSpacing.sm),
        ],
        Expanded(
          child: showSearch
              ? Align(
                  alignment: Alignment.center,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: _SearchField(
                      key: ValueKey((searchScope, _movieScope)),
                      controller: searchController,
                      scope: searchScope,
                      movieScope: _movieScope,
                      onSearch: onSearch,
                      onOpenSuggestion: onOpenSuggestion,
                    ),
                  ),
                )
              : Text(
                  title ?? '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    color: Theme.of(context).colorScheme.onSurface,
                    fontWeight: FontWeight.w700,
                  ),
                ),
        ),
        const SizedBox(width: AppSpacing.sm),
        if (compact && compactAction != null) ...[
          compactAction!,
          const SizedBox(width: AppSpacing.xs),
        ],
        const _ThemeModeButton(),
        if (!compact && trailing != null) ...[
          const SizedBox(width: AppSpacing.md),
          trailing!,
        ],
      ],
    );

    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.7),
            width: 0.75,
          ),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: horizontal,
          vertical: compact ? 6 : 8,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(height: compact ? 44 : 42, child: mainRow),
            if (compact &&
                trailing != null &&
                compactAction == null &&
                showCompactTrailing) ...[
              const SizedBox(height: AppSpacing.sm),
              SizedBox(
                width: double.infinity,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: trailing!,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

enum ChromeDestination {
  home(Icons.home_rounded, '首页', '/'),
  anime(Icons.explore_outlined, '番剧', '/anime'),
  schedule(Icons.calendar_month_outlined, '新番时间表', '/schedule'),
  series(Icons.live_tv_outlined, '剧集', '/series'),
  movie(Icons.movie_outlined, '电影', '/movies'),
  animatedFilm(Icons.movie_filter_outlined, '动画电影', '/animated-movies'),
  favorite(Icons.person_outline_rounded, '我的', '/profile'),
  download(Icons.download_for_offline_outlined, '下载', '/profile/offline'),
  history(Icons.history_rounded, '历史', '/history'),
  settings(Icons.settings_outlined, '设置', '/settings');

  const ChromeDestination(this.icon, this.label, this.route);

  final IconData icon;
  final String label;
  final String route;
}

/// A consistent surface for cards, rails, settings groups and detail sections.
class AppPanel extends StatelessWidget {
  const AppPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.lg),
    this.radius = AppRadius.lg,
    this.borderColor,
    this.color,
    this.gradient,
    this.elevated = false,
    this.onTap,
    this.clipBehavior = Clip.antiAlias,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color? borderColor;
  final Color? color;
  final Gradient? gradient;
  final bool elevated;
  final VoidCallback? onTap;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final dark = context.isDarkMode;
    final resolvedColor = _resolveLegacySurface(context, color);
    final resolvedBorder = _resolveLegacyBorder(context, borderColor);
    final subtleBorder = borderColor == null
        ? resolvedBorder.withValues(alpha: dark ? 0.55 : 0.8)
        : resolvedBorder.withValues(alpha: resolvedBorder.a * 0.6);
    final decoration = BoxDecoration(
      color: gradient == null ? resolvedColor : null,
      gradient: gradient,
      borderRadius: BorderRadius.circular(radius.clamp(0.0, AppRadius.lg)),
      border: Border.all(color: subtleBorder, width: 0.75),
      boxShadow: elevated ? AppShadows.elevated : null,
    );
    final content = Padding(padding: padding, child: child);

    return DecoratedBox(
      decoration: decoration,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        clipBehavior: clipBehavior,
        child: onTap == null
            ? content
            : Material(
                color: Colors.transparent,
                child: InkWell(onTap: onTap, child: content),
              ),
      ),
    );
  }
}

Color _resolveLegacySurface(BuildContext context, Color? color) {
  final scheme = Theme.of(context).colorScheme;
  if (color == null) return scheme.surfaceContainer;
  if (Theme.of(context).brightness == Brightness.dark) return color;
  final opaque = color.withValues(alpha: 1);
  final alpha = color.a;
  if (opaque == AppColors.bg) {
    return scheme.surfaceContainerLowest.withValues(alpha: alpha);
  }
  if (opaque == AppColors.bg2) {
    return scheme.surfaceContainerLow.withValues(alpha: alpha);
  }
  if (opaque == AppColors.panel) {
    return scheme.surfaceContainer.withValues(alpha: alpha);
  }
  if (opaque == AppColors.panelHigh || opaque == AppColors.panelHover) {
    return scheme.surfaceContainerHigh.withValues(alpha: alpha);
  }
  return color;
}

Color _resolveLegacyBorder(BuildContext context, Color? color) {
  final scheme = Theme.of(context).colorScheme;
  if (color == null) return scheme.outlineVariant;
  if (Theme.of(context).brightness == Brightness.dark) return color;
  final opaque = color.withValues(alpha: 1);
  final alpha = color.a;
  if (opaque == AppColors.border) {
    return scheme.outlineVariant.withValues(alpha: alpha);
  }
  if (opaque == AppColors.borderBright) {
    return scheme.outline.withValues(alpha: alpha);
  }
  return color;
}

/// Constrains page content without forcing every screen to repeat max-width
/// and responsive padding decisions.
class AppContentContainer extends StatelessWidget {
  const AppContentContainer({
    super.key,
    required this.child,
    this.padding,
    this.maxWidth = AppLayout.maxContentWidth,
    this.alignment = Alignment.topCenter,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double maxWidth;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: alignment,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: padding ?? AppLayout.pagePadding(context),
          child: child,
        ),
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle({
    super.key,
    required this.title,
    this.subtitle,
    this.action,
    this.icon,
    this.inlineActionMinWidth = 340,
  });

  final String title;
  final String? subtitle;
  final Widget? action;
  final IconData? icon;
  final double inlineActionMinWidth;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final heading = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (icon != null) ...[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 19, color: scheme.onSurface),
          ),
          const SizedBox(width: AppSpacing.sm),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                const SizedBox(height: AppSpacing.xxs),
                Text(
                  subtitle!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    if (action == null) return heading;
    return LayoutBuilder(
      builder: (context, constraints) {
        final stack =
            constraints.maxWidth < inlineActionMinWidth ||
            MediaQuery.textScalerOf(context).scale(1) > 1.3;
        if (stack) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              heading,
              const SizedBox(height: AppSpacing.md),
              Align(alignment: Alignment.centerLeft, child: action!),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: heading),
            const SizedBox(width: AppSpacing.lg),
            action!,
          ],
        );
      },
    );
  }
}

class AccentButton extends StatefulWidget {
  const AccentButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.filled = true,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool filled;
  final bool compact;

  @override
  State<AccentButton> createState() => _AccentButtonState();
}

class _AccentButtonState extends State<AccentButton> {
  var _pressed = false;

  IconData get icon => widget.icon;
  String get label => widget.label;
  VoidCallback? get onTap => widget.onTap;
  bool get filled => widget.filled;
  bool get compact => widget.compact;

  void _setPressed(bool value) {
    if (!mounted || _pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final style = compact
        ? ButtonStyle(
            minimumSize: const WidgetStatePropertyAll(Size(0, 38)),
            padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
          )
        : null;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final button = filled
        ? FilledButton.icon(
            onPressed: onTap,
            style: style,
            icon: Icon(icon, size: compact ? 17 : 18),
            label: Text(label),
          )
        : OutlinedButton.icon(
            onPressed: onTap,
            style: style,
            icon: Icon(icon, size: compact ? 17 : 18),
            label: Text(label),
          );
    if (reduceMotion || onTap == null) return button;
    return Listener(
      onPointerDown: (_) => _setPressed(true),
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: AnimatedScale(
        scale: _pressed ? 0.96 : 1,
        duration: AppMotion.quick,
        curve: Curves.easeOut,
        child: button,
      ),
    );
  }
}

class AppIconButton extends StatelessWidget {
  const AppIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.selected = false,
    this.size = 42,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: selected
            ? scheme.primary.withValues(alpha: 0.14)
            : scheme.surfaceContainerHigh.withValues(alpha: 0.72),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox.square(
            dimension: size,
            child: Icon(
              icon,
              size: 20,
              color: selected ? scheme.primary : scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class SmallBadge extends StatelessWidget {
  const SmallBadge({
    super.key,
    required this.label,
    this.active = false,
    this.icon,
    this.onTap,
    this.compact = false,
  });

  final String label;
  final bool active;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final content = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7 : 10,
        vertical: compact ? 3 : 6,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(
              icon,
              size: 14,
              color: active ? scheme.onPrimary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: AppSpacing.xs),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: active ? scheme.onPrimary : scheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
                fontSize: compact ? 11 : null,
              ),
            ),
          ),
        ],
      ),
    );
    final decorated = DecoratedBox(
      decoration: BoxDecoration(
        color: active ? scheme.primary : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: active ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      child: content,
    );
    if (onTap == null) return decorated;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: decorated,
      ),
    );
  }
}

class CompactSubjectRow extends StatelessWidget {
  const CompactSubjectRow({
    super.key,
    required this.subject,
    this.trailing,
    this.onTap,
  });

  final AnimeSubject subject;
  final String? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(AppRadius.md),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.sm,
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: SizedBox(
                  width: 64,
                  height: 44,
                  child: PosterArt(
                    animeKey: animeArtworkKey(subject),
                    coverUrl: subject.bannerUrl,
                    fallbackCoverUrl: subject.coverUrl,
                    title: subject.title,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      subject.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xxs),
                    Text(
                      [
                        subject.subtitle,
                        ?trailing,
                      ].where((value) => value.trim().isNotEmpty).join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: AppSpacing.xs),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 19,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Session-wide collapse state for the YouTube-style desktop sidebar.
final ValueNotifier<bool> sideNavigationCollapsed = ValueNotifier(false);

class _SideNavigation extends StatelessWidget {
  const _SideNavigation({required this.active, this.bottomPlayer});

  final ChromeDestination active;
  final Widget? bottomPlayer;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: sideNavigationCollapsed,
      builder: _rail,
    );
  }

  Widget _rail(BuildContext context, bool collapsed, Widget? _) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final edge = Border(
      right: BorderSide(color: scheme.outlineVariant, width: 0.75),
    );
    final width = collapsed
        ? AppLayout.sideRailCollapsedWidth
        : AppLayout.sideNavigationWidth;
    final divider = Divider(
      height: 1,
      thickness: 0.75,
      color: scheme.outlineVariant,
    );

    Widget option(ChromeDestination item) => _item(context, item, collapsed);

    Widget group(String label, List<ChromeDestination> items) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!collapsed)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 6, 12, 6),
              child: Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 0.6,
                ),
              ),
            ),
          for (final item in items) option(item),
        ],
      );
    }

    // Lay out each mode at its own width. Only the visible viewport animates.
    return AnimatedContainer(
      width: width,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : AppMotion.standard,
      curve: Curves.easeOutCubic,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        border: edge,
      ),
      clipBehavior: Clip.hardEdge,
      child: OverflowBox(
        alignment: AlignmentDirectional.centerStart,
        minWidth: 0,
        maxWidth: width - edge.dimensions.horizontal,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: AppLayout.topBarHeight,
              child: _header(context, collapsed),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SizedBox(height: AppSpacing.xs),
                    group('发现', _discoverDestinations),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: collapsed ? AppSpacing.md : AppSpacing.lg,
                        vertical: AppSpacing.sm,
                      ),
                      child: divider,
                    ),
                    group('我的内容', _libraryDestinations),
                    if (bottomPlayer != null && !collapsed) ...[
                      const SizedBox(height: AppSpacing.md),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md,
                        ),
                        child: bottomPlayer!,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            divider,
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: option(ChromeDestination.settings),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context, bool collapsed) {
    final scheme = Theme.of(context).colorScheme;
    final toggle = Tooltip(
      message: collapsed ? '展开侧栏' : '收起侧栏',
      child: InkWell(
        key: const ValueKey('sideNavigationToggle'),
        customBorder: const CircleBorder(),
        onTap: () => sideNavigationCollapsed.value = !collapsed,
        child: SizedBox.square(
          dimension: 40,
          child: Icon(Icons.menu_rounded, size: 22, color: scheme.onSurface),
        ),
      ),
    );
    if (collapsed) return Center(child: toggle);
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.md),
      child: Row(
        children: [
          toggle,
          const SizedBox(width: AppSpacing.xs),
          const Expanded(child: _BrandMark()),
        ],
      ),
    );
  }

  Widget _item(BuildContext context, ChromeDestination item, bool collapsed) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = active == item;
    final icon = Icon(
      item.icon,
      size: 21,
      color: selected ? scheme.primary : scheme.onSurfaceVariant,
    );
    Widget label(TextStyle? style, TextOverflow overflow) {
      return Text(
        item.label,
        maxLines: 1,
        overflow: overflow,
        style: style?.copyWith(
          color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        ),
      );
    }

    Widget tile(double height, double radius, Widget child) {
      return Material(
        color: selected ? scheme.surfaceContainerHigh : Colors.transparent,
        borderRadius: BorderRadius.circular(radius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _go(context, item),
          child: SizedBox(height: height, child: child),
        ),
      );
    }

    if (collapsed) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Tooltip(
          message: item.label,
          child: tile(
            52,
            AppRadius.md,
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                icon,
                const SizedBox(height: 3),
                label(
                  theme.textTheme.labelSmall?.copyWith(fontSize: 10),
                  TextOverflow.clip,
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 1,
      ),
      child: tile(
        42,
        AppRadius.sm,
        Row(
          children: [
            const SizedBox(width: AppSpacing.md),
            icon,
            const SizedBox(width: AppSpacing.lg),
            Expanded(
              child: label(theme.textTheme.labelLarge, TextOverflow.ellipsis),
            ),
          ],
        ),
      ),
    );
  }
}

const _discoverDestinations = <ChromeDestination>[
  ChromeDestination.home,
  ChromeDestination.anime,
  ChromeDestination.schedule,
  ChromeDestination.series,
  ChromeDestination.movie,
  ChromeDestination.animatedFilm,
];

const _libraryDestinations = <ChromeDestination>[
  ChromeDestination.favorite,
  ChromeDestination.download,
  ChromeDestination.history,
];

class _SearchField extends ConsumerStatefulWidget {
  const _SearchField({
    super.key,
    required this.controller,
    required this.scope,
    required this.movieScope,
    required this.onSearch,
    required this.onOpenSuggestion,
  });

  final TextEditingController? controller;
  final SubjectContentType? scope;
  final CatalogMovieScope movieScope;
  final ValueChanged<String>? onSearch;
  final ValueChanged<AnimeSubject>? onOpenSuggestion;

  @override
  ConsumerState<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends ConsumerState<_SearchField> {
  static const _debounce = Duration(milliseconds: 300);

  final _portal = OverlayPortalController();
  final _link = LayerLink();
  final _focus = FocusNode();
  TextEditingController? _ownController;
  Timer? _debounceTimer;
  var _querySerial = 0;
  var _suggestions = const <AnimeSubject>[];
  var _history = const <String>[];

  TextEditingController get _controller =>
      widget.controller ?? (_ownController ??= TextEditingController());

  String get _accountId =>
      ref.read(animeControllerProvider).value?.accountSession.current?.id ?? '';

  @override
  void initState() {
    super.initState();
    _focus.addListener(_handleFocus);
    _focus.onKeyEvent = _handleFieldKeyEvent;
    HardwareKeyboard.instance.addHandler(_handleGlobalKeyEvent);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleGlobalKeyEvent);
    _debounceTimer?.cancel();
    _focus.removeListener(_handleFocus);
    _focus.dispose();
    _ownController?.dispose();
    super.dispose();
  }

  KeyEventResult _handleFieldKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _unfocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _handleGlobalKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted || _focus.hasFocus) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;

    final key = event.logicalKey;
    final hw = HardwareKeyboard.instance;
    final isPrimaryModifier = hw.isControlPressed || hw.isMetaPressed;
    final wantsCtrlK =
        isPrimaryModifier && !hw.isAltPressed && key == LogicalKeyboardKey.keyK;
    final wantsSlash =
        !isPrimaryModifier &&
        !hw.isAltPressed &&
        !hw.isShiftPressed &&
        key == LogicalKeyboardKey.slash &&
        !_hasEditableFocus();

    if (!wantsCtrlK && !wantsSlash) return false;
    _focus.requestFocus();
    return true;
  }

  bool _hasEditableFocus() {
    final primary = FocusManager.instance.primaryFocus;
    final ctx = primary?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _dismiss() {
    _debounceTimer?.cancel();
    _querySerial++;
    _portal.hide();
  }

  void _handleFocus() {
    if (_focus.hasFocus) {
      _refreshOverlay();
    } else {
      _dismiss();
    }
  }

  Future<void> _refreshOverlay() async {
    _dismiss();
    final serial = _querySerial;
    final text = _controller.text.trim();
    bool current() => mounted && serial == _querySerial && _focus.hasFocus;

    if (text.isEmpty) {
      final history = await ref
          .read(searchHistoryStoreProvider)
          .load(_accountId);
      if (current() && _controller.text.trim().isEmpty) _show(history: history);
      return;
    }

    final preview = previewSearchSubjects(
      text,
      ref.read(animeControllerProvider).value?.homeFeed,
      scope: widget.scope,
      movieScope: widget.movieScope,
    );
    if (preview.isNotEmpty) _show(suggestions: preview);
    _debounceTimer = Timer(_debounce, () async {
      try {
        final results = await ref
            .read(animeControllerProvider.notifier)
            .search(text, scope: widget.scope);
        if (!current()) return;
        final ranked =
            rankSearchSubjects(
                  text,
                  results,
                  scope: widget.scope,
                  movieScope: widget.movieScope,
                )
                .where((item) => !item.source.startsWith('m3u-channel:'))
                .take(6)
                .toList(growable: false);
        _show(suggestions: ranked);
      } catch (_) {
        // _dismiss cleared the previous query. Keep any current local preview.
      }
    });
  }

  void _show({
    List<AnimeSubject> suggestions = const [],
    List<String> history = const [],
  }) {
    final owner = ref.read(animeControllerProvider.notifier);
    setState(() {
      _suggestions = suggestions
          .where(owner.canAccessSubject)
          .toList(growable: false);
      _history = history.where(owner.canShowSearchTerm).toList(growable: false);
    });
    if (_suggestions.isEmpty && _history.isEmpty) {
      _portal.hide();
    } else {
      _portal.show();
    }
  }

  void _unfocus() {
    _dismiss();
    _focus.unfocus();
  }

  void _record(String term) {
    _unfocus();
    // A typed query may be an unlabelled title. Do not mix opt-in searches
    // into the regular history, even if a suggestion hasn't loaded yet.
    if (ref.read(animeControllerProvider).value?.showRestrictedContent ==
            true ||
        !ref.read(animeControllerProvider.notifier).canShowSearchTerm(term)) {
      return;
    }
    unawaited(ref.read(searchHistoryStoreProvider).add(_accountId, term));
  }

  void _submit(String keyword) {
    final text = keyword.trim();
    if (text.isEmpty) return;
    _record(text);
    widget.onSearch?.call(text);
  }

  void _openSuggestion(AnimeSubject subject) {
    if (!ref.read(animeControllerProvider.notifier).canAccessSubject(subject)) {
      return;
    }
    _record(subject.title);
    final open = widget.onOpenSuggestion;
    if (open != null) {
      open(subject);
    } else {
      widget.onSearch?.call(subject.title);
    }
  }

  Future<void> _removeHistory(String term) async {
    final serial = ++_querySerial;
    final next = await ref
        .read(searchHistoryStoreProvider)
        .remove(_accountId, term);
    if (!mounted || serial != _querySerial) return;
    _show(history: next);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      animeControllerProvider.select(
        (value) => (
          account: value.value?.accountSession.current?.id ?? '',
          expanded: value.value?.showRestrictedContent == true,
          revision: value.value?.contentRevision ?? 0,
        ),
      ),
      (previous, next) {
        if (previous != null &&
            previous.account == next.account &&
            previous.expanded == next.expanded) {
          if (_portal.isShowing) {
            _show(suggestions: _suggestions, history: _history);
          }
          return;
        }
        _unfocus();
        _controller.clear();
      },
    );
    final scheme = Theme.of(context).colorScheme;
    final windows = AppLayout.isWindows(context);
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(windows ? 11 : AppRadius.pill),
      borderSide: BorderSide(
        color: windows
            ? scheme.outlineVariant.withValues(alpha: 0.45)
            : scheme.outlineVariant,
      ),
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: LayoutBuilder(
          builder: (context, constraints) {
            return OverlayPortal(
              controller: _portal,
              overlayChildBuilder: (context) => Positioned(
                width: constraints.maxWidth,
                child: CompositedTransformFollower(
                  link: _link,
                  targetAnchor: Alignment.bottomLeft,
                  offset: const Offset(0, 6),
                  showWhenUnlinked: false,
                  child: TapRegion(groupId: this, child: _menu(context)),
                ),
              ),
              child: CompositedTransformTarget(
                link: _link,
                child: TextField(
                  onTapOutside: (_) => _unfocus(),
                  // Include the overlay in EditableText's own tap region.
                  // Otherwise mouse down unfocuses and disposes the menu
                  // before a suggestion/history row receives mouse up.
                  groupId: this,
                  controller: _controller,
                  focusNode: _focus,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => _refreshOverlay(),
                  onSubmitted: _submit,
                  style: Theme.of(context).textTheme.bodyMedium,
                  decoration: InputDecoration(
                    isDense: windows ? true : null,
                    contentPadding: windows
                        ? const EdgeInsets.only(
                            left: 14,
                            right: 4,
                            top: 9,
                            bottom: 9,
                          )
                        : null,
                    prefixIcon: windows
                        ? null
                        : const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: windows
                        ? _WindowsSearchActions(
                            controller: _controller,
                            focus: _focus,
                            wide: constraints.maxWidth >= 300,
                            onSubmit: widget.onSearch == null
                                ? null
                                : () => _submit(_controller.text),
                            onClear: () {
                              _controller.clear();
                              _focus.requestFocus();
                              _refreshOverlay();
                            },
                          )
                        : IconButton(
                            key: const ValueKey('appSearchSubmit'),
                            tooltip: '搜索',
                            onPressed: widget.onSearch == null
                                ? null
                                : () => _submit(_controller.text),
                            icon: const Icon(
                              Icons.arrow_forward_rounded,
                              size: 20,
                            ),
                          ),
                    suffixIconConstraints: windows
                        ? const BoxConstraints(maxHeight: 36)
                        : const BoxConstraints.tightFor(width: 48, height: 48),
                    // 演员 was in this list, but nothing searches people:
                    // the backend query sends content_type 'anime,tv,movie'
                    // and search_ranking only scores title/originalTitle, so
                    // a cast search always came back empty.
                    hintText: windows && constraints.maxWidth < 240
                        ? '搜索'
                        : '搜索番剧、剧集、电影',
                    fillColor: scheme.surfaceContainerHigh.withValues(
                      alpha: 0.78,
                    ),
                    border: border,
                    enabledBorder: border,
                    focusedBorder: border.copyWith(
                      borderSide: BorderSide(color: scheme.primary, width: 1.4),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _menu(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    Widget result(
      String title, {
      required IconData icon,
      required EdgeInsets padding,
      required VoidCallback onTap,
      required Widget trailing,
    }) {
      return InkWell(
        onTap: onTap,
        child: Padding(
          padding: padding,
          child: Row(
            children: [
              Icon(icon, size: 15, color: scheme.onSurfaceVariant),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurface,
                  ),
                ),
              ),
              trailing,
            ],
          ),
        ),
      );
    }

    return Material(
      color: scheme.surfaceContainerLow,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: AppLayout.isWindows(context)
              ? (MediaQuery.sizeOf(context).height - 76).clamp(80.0, 336.0)
              : 336,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 6),
          children: [
            for (final subject in _suggestions)
              result(
                subject.title,
                icon: Icons.north_east_rounded,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                onTap: () => _openSuggestion(subject),
                trailing: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 10),
                  child: SmallBadge(
                    label: switch (subjectContentTypeOf(subject)) {
                      SubjectContentType.anime => '番剧',
                      SubjectContentType.series => '剧集',
                      SubjectContentType.movie =>
                        usesAnimationSources(subject) ? '动画电影' : '电影',
                    },
                  ),
                ),
              ),
            if (_history.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 6, 14, 4),
                child: Text(
                  '搜索历史',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
            for (final term in _history)
              result(
                term,
                icon: Icons.history_rounded,
                padding: const EdgeInsets.only(left: 14, right: 4),
                onTap: () => _submit(term),
                trailing: IconButton(
                  tooltip: '删除',
                  iconSize: 15,
                  onPressed: () => _removeHistory(term),
                  icon: Icon(
                    Icons.close_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ThemeModeButton extends ConsumerWidget {
  const _ThemeModeButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (appearance, _) = ref.watch(
      animeControllerProvider.select(
        (state) => (state.value?.appearance, state.value?.accountSession),
      ),
    );
    final account = PageAccount(ref);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion =
        (appearance?.reduceMotion ?? false) ||
        MediaQuery.disableAnimationsOf(context);
    return Tooltip(
      message: dark ? '切换到日间模式' : '切换到夜间模式',
      child: Material(
        color: AppLayout.isWindows(context)
            ? Colors.transparent
            : scheme.surfaceContainerHigh.withValues(alpha: 0.72),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: account.key,
          onTap: appearance == null
              ? null
              : () async {
                  if (account.current?.appearance != appearance) return;
                  zelunaSelectionHaptic();
                  final nextDark = !dark;
                  final next = appearance.copyWith(
                    followSystem: false,
                    darkMode: nextDark,
                  );
                  await ThemeRippleHost.runIfAvailable(
                    context,
                    origin: ThemeRippleHost.globalCenterOf(context),
                    accentColor: ThemeRippleHost.accentColorFor(
                      next,
                      dark: nextDark,
                    ),
                    nextIsDark: nextDark,
                    applyChange: () async {
                      if (account.current?.appearance != appearance) return;
                      await account.controller.updateAppearance(next);
                    },
                  );
                },
          child: SizedBox.square(
            dimension: 40,
            child: AnimatedSwitcher(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 320),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) {
                if (reduceMotion) return child;
                return RotationTransition(
                  turns: Tween<double>(
                    begin: 0.75,
                    end: 1.0,
                  ).animate(animation),
                  child: ScaleTransition(
                    scale: Tween<double>(
                      begin: 0.65,
                      end: 1.0,
                    ).animate(animation),
                    child: FadeTransition(opacity: animation, child: child),
                  ),
                );
              },
              child: Icon(
                dark ? Icons.light_mode_outlined : Icons.dark_mode_rounded,
                key: ValueKey<bool>(dark),
                size: 20,
                color: scheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radius = BorderRadius.circular(AppRadius.sm);

    Widget glyph(double size, BorderRadius corners) => ClipRRect(
      borderRadius: corners,
      child: Image.asset(
        'assets/brand/anime_logo_app_icon.png',
        width: size,
        height: size,
        fit: BoxFit.cover,
      ),
    );
    Widget home(String message, Widget child) => Tooltip(
      message: message,
      child: InkWell(
        onTap: () => _go(context, ChromeDestination.home),
        borderRadius: radius,
        child: child,
      ),
    );

    if (compact) return home('Zeluna', glyph(32, radius));
    return home(
      '返回首页',
      Padding(
        padding: const EdgeInsets.all(AppSpacing.xs),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            glyph(28, BorderRadius.circular(7)),
            const SizedBox(width: AppSpacing.sm),
            Flexible(
              child: Text(
                'Zeluna',
                maxLines: 1,
                overflow: TextOverflow.clip,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onSurface,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _go(BuildContext context, ChromeDestination item) {
  zelunaSelectionHaptic();
  final navigator = Navigator.of(context);
  final router = GoRouter.maybeOf(context);
  final currentPath = router?.state.uri.path;
  if (currentPath == item.route) {
    if (navigator.canPop()) {
      navigator.popUntil((route) => route.isFirst);
    }
    TabReselectBus.notify(item.route);
    return;
  }
  router?.go(item.route);
}
