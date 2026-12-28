import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/shared_ui/skeleton.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountedController extends AnimationController {
  _CountedController(WidgetTester tester)
    : super(vsync: tester, duration: const Duration(seconds: 1));

  int statusListeners = 0;

  @override
  void addStatusListener(AnimationStatusListener listener) {
    super.addStatusListener(listener);
    statusListeners++;
  }

  @override
  void removeStatusListener(AnimationStatusListener listener) {
    super.removeStatusListener(listener);
    statusListeners--;
  }
}

void main() {
  testWidgets(
    'route rebuilds keep Windows still and preserve other platforms’ curves without retaining listeners',
    (tester) async {
      const key = ValueKey('route-context');
      await tester.pumpWidget(
        const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: false),
            child: SizedBox(key: key),
          ),
        ),
      );
      final context = tester.element(find.byKey(key));
      final route = ModalRoute.of(context)! as PageRoute<dynamic>;
      final input = _CountedController(tester);
      final builders = AnimeTheme.light().pageTransitionsTheme.builders;
      const child = SizedBox.shrink();
      try {
        for (final platform in TargetPlatform.values) {
          final transition = builders[platform]!;
          for (var i = 0; i <= 16; i++) {
            final t = i / 16;
            // Rebuild immediately on reversal, including at interior positions.
            for (final reverse in [false, true]) {
              if (reverse) {
                input.reverse(from: t);
              } else {
                input.forward(from: t);
              }
              final result = transition.buildTransitions<dynamic>(
                route,
                context,
                input,
                kAlwaysDismissedAnimation,
                child,
              );
              if (!kIsWeb && platform == TargetPlatform.windows) {
                expect(result, same(child));
                expect(input.statusListeners, 0);
                continue;
              }
              final fade = result as FadeTransition;
              final slide = fade.child! as SlideTransition;
              final curve = reverse ? Curves.easeInCubic : Curves.easeOutCubic;
              final value = curve.transform(t);
              expect(fade.opacity.value, closeTo(value, 1e-12));
              expect(
                slide.position.value.dx,
                closeTo(.045 * (1 - value), 1e-12),
              );
              expect(slide.position.value.dy, 0);
              expect(slide.child, same(child));
            }
          }
        }
        expect(input.statusListeners, 0);
      } finally {
        input.dispose();
      }
    },
  );

  testWidgets('either reduced-motion preference bypasses route animations', (
    tester,
  ) async {
    const child = SizedBox.shrink();
    for (final system in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: system),
            child: const SizedBox(key: ValueKey('motion')),
          ),
        ),
      );
      final context = tester.element(find.byKey(const ValueKey('motion')));
      final route = ModalRoute.of(context)! as PageRoute<dynamic>;
      final theme = AnimeTheme.dark(reduceMotion: !system);
      for (final builder in theme.pageTransitionsTheme.builders.values) {
        expect(
          builder.buildTransitions<dynamic>(
            route,
            context,
            kAlwaysCompleteAnimation,
            kAlwaysDismissedAnimation,
            child,
          ),
          same(child),
        );
      }
    }
  });

  testWidgets('pulse reuses one animation and preserves the reverse wave', (
    tester,
  ) async {
    Widget buildPulse(int size, {bool reduced = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: SkeletonPulse(child: SizedBox.square(dimension: size.toDouble())),
    );
    Animation<double> pulse() =>
        tester.widget<FadeTransition>(find.byType(FadeTransition)).opacity;

    await tester.pumpWidget(buildPulse(1));
    await tester.pump();
    final animation = pulse();
    for (var i = 0; i < 32; i++) {
      await tester.pumpWidget(buildPulse(i + 1));
      expect(pulse(), same(animation));
    }
    for (var tick = 0; tick <= 8; tick++) {
      if (tick != 0) await tester.pump(const Duration(milliseconds: 275));
      final t = (tick <= 4 ? tick : 8 - tick) / 4;
      expect(
        animation.value,
        closeTo(.5 + .45 * Curves.easeInOut.transform(t), 1e-9),
      );
    }
    await tester.pumpWidget(buildPulse(7, reduced: true));
    expect(find.byType(FadeTransition), findsNothing);
    expect(tester.widget<Opacity>(find.byType(Opacity)).opacity, .72);
    final paused = animation.value;
    await tester.pump(const Duration(milliseconds: 300));
    expect(animation.value, paused);
    await tester.pumpWidget(buildPulse(8));
    expect(pulse(), same(animation));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
  });
}
