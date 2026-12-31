part of 'app_chrome.dart';

/// The visible route owns the caption. An indexed tab or page covered by
/// another opaque route has its tickers disabled. An open menu or dialog
/// leaves the underlying caption intact.
class WindowsTitleBarScope extends StatefulWidget {
  const WindowsTitleBarScope({super.key, required this.child});

  final Widget child;

  @override
  State<WindowsTitleBarScope> createState() => _WindowsTitleBarScopeState();
}

class _WindowsTitleBarScopeState extends State<WindowsTitleBarScope> {
  static int _visibleCount = 0;
  static bool _syncPending = false;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateVisibility(TickerMode.valuesOf(context).enabled);
  }

  void _updateVisibility(bool visible) {
    if (visible == _visible) return;
    _visible = visible;
    _visibleCount += visible ? 1 : -1;
    if (_syncPending) return;
    _syncPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncPending = false;
      unawaited(desktopWindow.setIntegratedTitleBar(_visibleCount > 0));
    });
  }

  @override
  void dispose() {
    _updateVisibility(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _WindowsChrome extends StatefulWidget {
  const _WindowsChrome({required this.chrome});

  final AppChrome chrome;

  @override
  State<_WindowsChrome> createState() => _WindowsChromeState();
}

class _WindowsChromeState extends State<_WindowsChrome> {
  final _drawer = GlobalKey<ScaffoldState>();

  void _back() {
    if (_drawer.currentState?.isDrawerOpen ?? false) {
      _drawer.currentState?.closeDrawer();
    } else {
      widget.chrome.onBack?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final chrome = widget.chrome;
    final width = MediaQuery.sizeOf(context).width;
    final right = chrome.rightRail != null && width >= AppBreakpoints.extraWide
        ? 300.0 + AppLayout.windowsGutter(context)
        : 0.0;
    return CallbackShortcuts(
      bindings: {
        if (chrome.onBack != null)
          const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): _back,
      },
      child: Listener(
        onPointerDown: (event) {
          if (event.buttons == kBackMouseButton) _back();
        },
        child: ValueListenableBuilder<bool>(
          valueListenable: sideNavigationCollapsed,
          child: chrome.child,
          builder: (context, collapsed, body) {
            // Grow the label area out of the extra width. The catalog never
            // gets narrower as the user drags the window wider.
            final rail = width < 620
                ? 0.0
                : collapsed
                ? 68.0
                : (width - 978).clamp(68.0, 196.0);
            final overlay = width < 1120;
            void toggle() {
              final scaffold = _drawer.currentState;
              if (scaffold?.isDrawerOpen ?? false) {
                scaffold?.closeDrawer();
              } else if (overlay) {
                scaffold?.openDrawer();
              } else {
                sideNavigationCollapsed.value = !collapsed;
              }
            }

            Widget navigation({bool drawer = false}) => _WindowsNavigation(
              active: chrome.windowsHighlight ? chrome.active : null,
              bottomPlayer: chrome.bottomPlayer,
              showTheme: drawer && width < 620,
              width: drawer ? 210 : rail,
              onSelect: (item) {
                if (drawer) _drawer.currentState?.closeDrawer();
                _go(context, item);
              },
            );

            final bar = _WindowsBar(
              chrome: chrome,
              inlineTabs: chrome.windowsTabs != null && width >= 1210,
              rail: rail,
              right: right,
              toggle: toggle,
              compact: overlay || collapsed,
              onBack: _back,
            );
            return Material(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  bar,
                  Expanded(
                    child: Scaffold(
                      key: _drawer,
                      drawerEnableOpenDragGesture: false,
                      drawer: overlay
                          ? Drawer(
                              width: 210,
                              shape: const RoundedRectangleBorder(),
                              child: navigation(drawer: true),
                            )
                          : null,
                      body: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: rail,
                            child: rail == 0 ? null : navigation(),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (chrome.windowsTabs != null &&
                                    !bar.inlineTabs)
                                  Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: AppLayout.windowsGutter(
                                        context,
                                      ),
                                    ),
                                    child: chrome.windowsTabs,
                                  ),
                                Expanded(child: body!),
                              ],
                            ),
                          ),
                          if (right > 0)
                            Padding(
                              padding: EdgeInsets.only(
                                right: right - 300,
                                top: 12,
                                bottom: 20,
                              ),
                              child: SizedBox(
                                width: 300,
                                child: chrome.rightRail,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _WindowsBar extends StatelessWidget {
  const _WindowsBar({
    required this.chrome,
    required this.inlineTabs,
    required this.rail,
    required this.right,
    required this.toggle,
    required this.compact,
    required this.onBack,
  });

  final AppChrome chrome;
  final double rail;
  final double right;
  final VoidCallback toggle;
  final bool compact;
  final VoidCallback onBack;

  final bool inlineTabs;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final small = width < 620;
    final hasBack = chrome.onBack != null;
    final brand = width >= 790;
    final height = small ? 48.0 : 58.0;
    final action = small
        ? chrome.compactAction ??
              (chrome.showCompactTrailing ? chrome.trailing : null)
        : chrome.trailing;
    final showTheme = !small;
    final controls = small ? 40.0 : 46.0;
    final start = math.max(
      brand ? 180.0 : (small ? 54.0 : 112.0),
      rail + AppLayout.windowsGutter(context),
    );
    final leading = start + (hasBack ? 42 : 0);
    final middle = (width + rail - right) / 2;
    // Reserve space on both sides of the *content* center. Prefer reducing
    // the field width over letting a toolbar action nudge it off axis.
    final left = leading + (inlineTabs ? 308 : 0);
    final end =
        width -
        controls * 3 -
        (showTheme ? 40 : 0) -
        (action == null ? 0 : 44) -
        // Even in a snapped window there must be somewhere to grab the bar.
        (small ? 54 : 48);
    final ideal = (width * .36).clamp(272.0, 520.0);
    final available = math.min(middle - left, end - middle) * 2;
    final fieldWidth = math.min(
      math.max(80.0, end - left),
      available >= 220 ? math.min(ideal, available) : ideal,
    );
    final fieldStart = (middle - fieldWidth / 2)
        .clamp(left, math.max(left, end - fieldWidth))
        .toDouble();
    final dragEnd =
        end +
        (small ? 52 : 25) -
        (!chrome.showSearch && action != null ? 100 : 0);
    final titleStyle = theme.textTheme.titleMedium?.copyWith(
      fontSize: small ? 15 : 17,
      fontWeight: FontWeight.w700,
    );
    final onTitleTap = chrome.showSearch ? null : chrome.onWindowsTitleTap;
    // The host handles caption hits before Flutter receives a mouse event.
    // Keep only the interactive label out of the draggable area.
    final titleWidth = onTitleTap == null
        ? 0.0
        : TextPainter.computeWidth(
            text: TextSpan(text: chrome.title, style: titleStyle),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            maxLines: 1,
          ).ceilToDouble();
    _registerCaptionAreas(
      context,
      height: height,
      left: left + titleWidth,
      right: chrome.showSearch ? fieldStart : dragEnd,
      secondLeft: fieldStart + fieldWidth,
      secondRight: chrome.showSearch ? dragEnd : 0,
    );
    return Material(
      color: scheme.surfaceContainerLowest,
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            const _WindowsDragRegion(),
            Positioned(
              left: small ? 6 : 14,
              top: (height - 40) / 2,
              child: Row(
                children: [
                  IconButton(
                    key: const ValueKey('sideNavigationToggle'),
                    tooltip: compact ? '展开侧栏' : '收起侧栏',
                    onPressed: toggle,
                    icon: const Icon(Icons.menu_rounded, size: 21),
                  ),
                  if (!small) ...[
                    const SizedBox(width: 8),
                    if (brand)
                      const SizedBox(width: 112, child: _BrandMark())
                    else
                      const _BrandMark(compact: true),
                  ],
                ],
              ),
            ),
            if (hasBack)
              Positioned(
                left: start - 6,
                top: (height - 40) / 2,
                child: IconButton(
                  onPressed: onBack,
                  tooltip: '返回',
                  icon: const Icon(Icons.arrow_back_rounded, size: 21),
                ),
              ),
            if (inlineTabs)
              Positioned(
                left: leading,
                width: 300,
                top: (height - 42) / 2,
                child: chrome.windowsTabs!,
              ),
            if (chrome.showSearch &&
                chrome.title != null &&
                !inlineTabs &&
                fieldStart - leading > 150 &&
                chrome.searchController == null)
              Positioned(
                left: leading,
                width: fieldStart - leading - 28,
                top: 0,
                bottom: 0,
                child: IgnorePointer(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      chrome.title!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ),
            if (chrome.showSearch)
              Positioned(
                key: const ValueKey('windowsSearchBox'),
                left: fieldStart,
                width: fieldWidth,
                top: (height - 36) / 2,
                height: 36,
                child: _SearchField(
                  key: ValueKey((chrome.searchScope, chrome._movieScope)),
                  controller: chrome.searchController,
                  scope: chrome.searchScope,
                  movieScope: chrome._movieScope,
                  onSearch: chrome.onSearch,
                  onOpenSuggestion: chrome.onOpenSuggestion,
                ),
              )
            else
              Positioned(
                left: leading,
                right: width - end + (action == null ? 0 : 72),
                top: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: onTitleTap == null,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      excludeFromSemantics: true,
                      onTap: onTitleTap,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        widthFactor: 1,
                        child: Text(
                          chrome.title ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: titleStyle,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              child: Row(
                children: [
                  ?action,
                  if (showTheme) const _ThemeModeButton(),
                  if (!small)
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 10),
                      width: 1,
                      height: 16,
                      color: scheme.outlineVariant,
                    ),
                  WindowsCaptionButtons(width: controls),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _registerCaptionAreas(
  BuildContext context, {
  required double height,
  required double left,
  required double right,
  double secondLeft = 0,
  double secondRight = 0,
}) {
  if (!TickerMode.valuesOf(context).enabled ||
      ModalRoute.isCurrentOf(context) == false) {
    return;
  }
  final scale = MediaQuery.devicePixelRatioOf(context);
  final width = MediaQuery.sizeOf(context).width;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted ||
        !TickerMode.valuesOf(context).enabled ||
        ModalRoute.isCurrentOf(context) == false) {
      return;
    }
    unawaited(
      desktopWindow.setCaptionAreas(
        Int32List.fromList([
          (width * scale).round(),
          (height * scale).floor(),
          (left * scale).ceil(),
          (right * scale).floor(),
          (secondLeft * scale).ceil(),
          (secondRight * scale).floor(),
        ]),
      ),
    );
  });
}

class _WindowsDragRegion extends StatelessWidget {
  const _WindowsDragRegion({this.child});
  final Widget? child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: const ValueKey('windowsDragRegion'),
    behavior: HitTestBehavior.opaque,
    onPanStart: (_) => desktopWindow.startDragging(),
    onDoubleTap: desktopWindow.toggleMaximize,
    onSecondaryTap: desktopWindow.showSystemMenu,
    child: child,
  );
}

/// Only the space between navigation and the trailing controls is draggable.
/// A split view can place the window buttons in its other pane.
class WindowsCaptionBar extends StatelessWidget {
  const WindowsCaptionBar({
    super.key,
    required this.leading,
    required this.title,
    required this.trailing,
    required this.height,
    this.leadingWidth = 56,
  });

  final Widget leading;
  final Widget title;
  final Widget trailing;
  final double height;
  final double leadingWidth;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Row(
        children: [
          SizedBox(
            width: leadingWidth,
            child: Center(child: leading),
          ),
          Expanded(
            child: SizedBox.expand(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  _registerCaptionAreas(
                    context,
                    height: height,
                    left: leadingWidth,
                    right: leadingWidth + constraints.maxWidth,
                  );
                  return _WindowsDragRegion(
                    child: IgnorePointer(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: title,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          trailing,
        ],
      ),
    );
  }
}

class WindowsCaptionButtons extends StatelessWidget {
  const WindowsCaptionButtons({super.key, required this.width});
  final double width;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _WindowButton(
        width: width,
        tooltip: '最小化',
        glyph: '\uE921',
        onPressed: desktopWindow.minimize,
      ),
      ValueListenableBuilder<bool>(
        valueListenable: desktopWindow.maximized,
        builder: (_, maximized, _) => _WindowButton(
          width: width,
          tooltip: maximized ? '还原' : '最大化',
          glyph: maximized ? '\uE923' : '\uE922',
          onPressed: desktopWindow.toggleMaximize,
        ),
      ),
      _WindowButton(
        width: width,
        tooltip: '关闭',
        glyph: '\uE8BB',
        onPressed: desktopWindow.close,
        close: true,
      ),
    ],
  );
}

class _WindowButton extends StatelessWidget {
  const _WindowButton({
    required this.width,
    required this.tooltip,
    required this.glyph,
    required this.onPressed,
    this.close = false,
  });
  final double width;
  final String tooltip;
  final String glyph;
  final VoidCallback onPressed;
  final bool close;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: width,
        height: double.infinity,
        child: TextButton(
          onPressed: onPressed,
          style: ButtonStyle(
            shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
            padding: const WidgetStatePropertyAll(EdgeInsets.zero),
            minimumSize: const WidgetStatePropertyAll(Size.zero),
            overlayColor: WidgetStateProperty.resolveWith(
              (states) => close && states.contains(WidgetState.hovered)
                  ? const Color(0xFFC42B1C)
                  : null,
            ),
            foregroundColor: WidgetStateProperty.resolveWith(
              (states) => close && states.contains(WidgetState.hovered)
                  ? Colors.white
                  : scheme.onSurface,
            ),
          ),
          child: Text(
            glyph,
            textScaler: TextScaler.noScaling,
            style: const TextStyle(
              fontFamily: 'Segoe MDL2 Assets',
              fontWeight: FontWeight.w400,
              fontSize: 11,
              height: 1,
            ),
          ),
        ),
      ),
    );
  }
}

class _WindowsNavigation extends StatelessWidget {
  const _WindowsNavigation({
    required this.active,
    required this.width,
    required this.onSelect,
    required this.showTheme,
    required this.bottomPlayer,
  });

  final ChromeDestination? active;
  final double width;
  final ValueChanged<ChromeDestination> onSelect;
  final bool showTheme;
  final Widget? bottomPlayer;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labels = width >= 140;
    final short = MediaQuery.sizeOf(context).height < 610;
    final inset = labels ? 12.0 : 9.0;
    final line = Divider(
      height: 21,
      indent: labels ? 24 : 17,
      endIndent: labels ? 24 : 17,
      color: scheme.outlineVariant.withValues(alpha: .7),
      thickness: .8,
    );
    Widget item(ChromeDestination destination) {
      final selected = destination == active;
      final fg = selected ? scheme.primary : scheme.onSurfaceVariant;
      final icon = Icon(destination.icon, size: 21, color: fg);
      final text = destination == ChromeDestination.schedule && !labels
          ? '时间表'
          : destination.label;
      final label = Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelLarge?.copyWith(
          fontSize: labels ? 14 : 11,
          height: 1.2,
          color: selected ? scheme.primary : scheme.onSurfaceVariant,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
        ),
      );
      return Semantics(
        selected: selected,
        button: true,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: inset, vertical: 2),
          child: Tooltip(
            message: !labels && short ? destination.label : '',
            child: Material(
              color: selected
                  ? scheme.primary.withValues(
                      alpha: context.isDarkMode ? .14 : .09,
                    )
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(11),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => onSelect(destination),
                child: SizedBox(
                  height: short ? 36 : (labels ? 42 : 52),
                  child: labels
                      ? Row(
                          children: [
                            const SizedBox(width: 12),
                            icon,
                            const SizedBox(width: 12),
                            Expanded(child: label),
                          ],
                        )
                      : Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            icon,
                            if (!short) ...[const SizedBox(height: 3), label],
                          ],
                        ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return ColoredBox(
      color: scheme.surfaceContainerLowest,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              primary: false,
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ..._discoverDestinations.map(item),
                  line,
                  ..._libraryDestinations.map(item),
                  if (bottomPlayer != null && width >= 178)
                    Padding(
                      padding: EdgeInsets.fromLTRB(inset, 16, inset, 4),
                      child: bottomPlayer!,
                    ),
                ],
              ),
            ),
          ),
          if (showTheme)
            Row(
              children: [
                Expanded(child: item(ChromeDestination.settings)),
                const _ThemeModeButton(),
                const SizedBox(width: 12),
              ],
            )
          else
            item(ChromeDestination.settings),
          const SizedBox(height: 10),
        ],
      ),
    );
  }
}

class _WindowsSearchActions extends StatelessWidget {
  const _WindowsSearchActions({
    required this.controller,
    required this.focus,
    required this.wide,
    required this.onSubmit,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focus;
  final bool wide;
  final VoidCallback? onSubmit;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([controller, focus]),
      builder: (context, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (wide && controller.text.isEmpty && !focus.hasFocus)
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(color: scheme.outlineVariant),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  child: Text(
                    'Ctrl K',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ),
              ),
            ),
          if (controller.text.isNotEmpty && wide)
            SizedBox.square(
              dimension: 28,
              child: IconButton(
                onPressed: onClear,
                padding: EdgeInsets.zero,
                tooltip: '清空',
                icon: const Icon(Icons.close_rounded, size: 16),
              ),
            ),
          SizedBox.square(
            dimension: 36,
            child: IconButton(
              key: const ValueKey('appSearchSubmit'),
              tooltip: '搜索',
              padding: EdgeInsets.zero,
              onPressed: onSubmit,
              icon: const Icon(Icons.search_rounded, size: 20),
            ),
          ),
        ],
      ),
    );
  }
}
