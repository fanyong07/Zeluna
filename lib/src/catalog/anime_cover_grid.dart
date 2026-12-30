import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SliverConstraints;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import '../domain/anime_models.dart';
import '../shared_ui/anime_cover_prefetch.dart';
import '../shared_ui/app_design.dart';
import '../shared_ui/poster_card.dart';
import '../shared_ui/poster_image_provider.dart';

final animeCoverQueueProvider = Provider<AnimeCoverPrefetch>(
  (ref) => AnimeCoverPrefetch(
    load: warmAnimePoster,
    networkAllows: animeCoverNetworkAllows,
    busy: () => visiblePostersBusy,
  ),
);

/// Use the grid's own layout and skip the rows Flutter is already building.
/// No extra cards or off-screen decoded images are created for prefetch.
class AnimeCoverGrid extends ConsumerStatefulWidget {
  const AnimeCoverGrid({
    super.key,
    required this.subjects,
    required this.child,
  });
  final List<AnimeSubject> subjects;
  final SliverGrid child;

  @override
  ConsumerState<AnimeCoverGrid> createState() => _AnimeCoverGridState();
}

class _AnimeCoverGridState extends ConsumerState<AnimeCoverGrid>
    with WidgetsBindingObserver {
  late final AnimeCoverPrefetch _queue;
  ScrollPosition? _scroll;
  bool _enabled = false;
  bool _desktop = false;
  double _ratio = 1;
  Uri? _relay;
  (int, int, double)? _range;
  Record? _scheduled;

  @override
  void initState() {
    super.initState();
    _queue = ref.read(animeCoverQueueProvider);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (_scroll != position) {
      _scroll?.isScrollingNotifier.removeListener(_schedule);
      _scroll = position;
      _scroll?.isScrollingNotifier.addListener(_schedule);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _schedule();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scroll?.isScrollingNotifier.removeListener(_schedule);
    _queue.cancel(this);
    super.dispose();
  }

  bool get _idle {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return mounted &&
        _enabled &&
        _scroll?.isScrollingNotifier.value == false &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        !ref.read(animeControllerProvider.notifier).hasActivePlayback;
  }

  void _schedule() {
    final range = _range;
    if (range == null || !_idle) {
      if (_scheduled != null) _queue.cancel(this);
      _scheduled = null;
      return;
    }
    final account = ref
        .read(animeControllerProvider.notifier)
        .accountContextVersion;
    final key = (range, widget.subjects, _desktop, _ratio, _relay, account);
    if (_scheduled == key) return;
    _scheduled = key;
    final (start, end, width) = range;
    _queue.schedule(
      this,
      [
        for (var i = start; i < end; i++)
          ?nextAnimeCover(
            widget.subjects[i],
            width: width,
            pixelRatio: _ratio,
            desktop: _desktop,
            relay: _relay,
          ),
      ],
      active: () =>
          _idle &&
          _scheduled == key &&
          ref.read(animeControllerProvider.notifier).accountContextVersion ==
              account,
    );
  }

  (int, int, double)? _nextScreen(SliverConstraints c) {
    if (!_enabled || c.remainingPaintExtent <= 0 || widget.subjects.isEmpty) {
      return null;
    }
    final layout = widget.child.gridDelegate.getLayout(c);
    final visibleEnd = c.scrollOffset + c.remainingPaintExtent;
    final builtEnd = c.scrollOffset + c.cacheOrigin + c.remainingCacheExtent;
    final start =
        layout.getMaxChildIndexForScrollOffset(math.max(visibleEnd, builtEnd)) +
        1;
    if (start >= widget.subjects.length) return null;
    final nextEnd =
        layout.getMaxChildIndexForScrollOffset(
          visibleEnd + c.viewportMainAxisExtent,
        ) +
        1;
    final end = math.min(widget.subjects.length, math.min(start + 12, nextEnd));
    if (end <= start) return null;
    return (start, end, layout.getGeometryForChildIndex(start).crossAxisExtent);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return widget.child;
    final optIn = ref.watch(
      animeControllerProvider.select(
        (s) => s.value?.homePreferences.preloadAnimeCovers == true,
      ),
    );
    _enabled =
        optIn &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _desktop = AppLayout.isWindows(context);
    _ratio = MediaQuery.devicePixelRatioOf(context);
    _relay = PosterNetworkScope.catalogBaseOf(context);
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        _range = _nextScreen(constraints);
        _schedule();
        return widget.child;
      },
    );
  }
}
