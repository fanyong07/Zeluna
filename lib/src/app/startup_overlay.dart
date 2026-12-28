import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/anime_controller.dart';
import 'desktop_window.dart';
import 'startup_wordmark.dart';

/// Lives above both bootstrap and the first route. Navigation and subsequent
/// AsyncAnimeGate loads must never create another launch animation.
class ZelunaStartupOverlay extends ConsumerWidget {
  const ZelunaStartupOverlay({
    super.key,
    required this.initialized,
    this.onWordStill,
    required this.onFinished,
  });

  final bool initialized;
  final VoidCallback? onWordStill;
  final VoidCallback onFinished;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Reading the controller before Hive is ready starts the data layer too soon.
    final status = initialized
        ? ref.watch(
            animeControllerProvider.select(
              (state) => (
                loaded: state.hasValue,
                failed: state.hasError,
                reduce: state.value?.appearance.reduceMotion ?? false,
              ),
            ),
          )
        : (loaded: false, failed: false, reduce: false);
    return _LaunchAnimation(
      loaded: status.loaded,
      failed: status.failed,
      reduceMotion: MediaQuery.disableAnimationsOf(context) || status.reduce,
      onWordStill: onWordStill,
      onFinished: onFinished,
    );
  }
}

class _LaunchAnimation extends StatefulWidget {
  const _LaunchAnimation({
    required this.loaded,
    required this.failed,
    required this.reduceMotion,
    required this.onWordStill,
    required this.onFinished,
  });

  final bool loaded;
  final bool failed;
  final bool reduceMotion;
  final VoidCallback? onWordStill;
  final VoidCallback onFinished;

  @override
  State<_LaunchAnimation> createState() => _LaunchAnimationState();
}

class _LaunchAnimationState extends State<_LaunchAnimation>
    with TickerProviderStateMixin {
  final _intro = ValueNotifier<double>(0);
  late final _clock = createTicker(_tick);
  Duration _previous = Duration.zero;
  Duration _drawn = Duration.zero;
  late final _exit = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 265),
  );
  bool _finished = false;
  bool _skipped = false;

  @override
  void initState() {
    super.initState();
    if (defaultTargetPlatform == TargetPlatform.windows) {
      unawaited(desktopWindow.setLaunching(true));
    }
    _advance();
  }

  void _start(bool playable) {
    if (_finished || _intro.value == 1 || _clock.isActive) return;
    if (!playable || widget.reduceMotion) {
      _advance(skip: true);
      return;
    }
    _clock.start();
  }

  void _tick(Duration elapsed) {
    // A busy first route can drop several vsyncs. Never jump across an
    // entire letter to catch up. Use the still portion after the last glint
    // (1.41 s) first, and bound the delay even if the app was suspended.
    const maxStep = Duration(milliseconds: 50);
    const lastGlint = Duration(milliseconds: 1410);
    final limit = ZelunaWordmark.intro + const Duration(milliseconds: 550);
    final step = elapsed - _previous;
    _previous = elapsed;
    final wasMoving = _drawn < lastGlint;
    _drawn += step > maxStep ? maxStep : step;
    if (wasMoving && (_drawn >= lastGlint || elapsed >= limit)) {
      widget.onWordStill?.call();
    }
    if (elapsed >= limit ||
        (elapsed >= ZelunaWordmark.intro && _drawn >= lastGlint)) {
      _clock.stop();
      _intro.value = 1;
      _advance();
      return;
    }
    _intro.value = _drawn.inMicroseconds / ZelunaWordmark.intro.inMicroseconds;
  }

  @override
  void didUpdateWidget(_LaunchAnimation oldWidget) {
    super.didUpdateWidget(oldWidget);
    _advance();
  }

  void _advance({bool skip = false}) {
    if (!mounted || _finished) return;
    if (skip || widget.reduceMotion) _skipped = true;
    if (widget.failed || _skipped) {
      _clock.stop();
      _intro.value = 1;
      if (widget.failed || widget.loaded) _finish();
      return;
    }
    // A slow data load holds the finished word without a running ticker.
    if (widget.loaded && _intro.value == 1 && !_exit.isAnimating) {
      _exit.forward().then((_) => _finish());
    }
  }

  void _finish() {
    if (!mounted || _finished) return;
    _finished = true;
    // A provider update can request dismissal during build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onFinished();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _clock.dispose();
    _intro.dispose();
    _exit.dispose();
    if (defaultTargetPlatform == TargetPlatform.windows) {
      unawaited(desktopWindow.setLaunching(false));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.failed) return const SizedBox.shrink();
    return BlockSemantics(
      child: Semantics(
        label: 'Zeluna 正在启动',
        textDirection: TextDirection.ltr,
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: startupSystemUi,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _advance(skip: true),
            child: FadeTransition(
              opacity: ReverseAnimation(
                _exit.drive(CurveTween(curve: Curves.easeInOut)),
              ),
              child: ColoredBox(
                color: Colors.black,
                child: ZelunaWordmark(progress: _intro, onPrepared: _start),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const startupSystemUi = SystemUiOverlayStyle(
  statusBarColor: Colors.black,
  statusBarIconBrightness: Brightness.light,
  statusBarBrightness: Brightness.dark,
  systemNavigationBarColor: Colors.black,
  systemNavigationBarIconBrightness: Brightness.light,
  systemNavigationBarContrastEnforced: false,
);
