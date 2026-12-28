import 'dart:async';

import 'package:anime/main.dart';
import 'package:anime/src/app/anime_app.dart';
import 'package:anime/src/app/startup_overlay.dart';
import 'package:anime/src/app/startup_wordmark.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _clients = TargetPlatformVariant({
  TargetPlatform.android,
  TargetPlatform.windows,
});

class _Data extends AnimeController {
  _Data(this.ready);
  final Future<AnimeState> ready;

  @override
  Future<AnimeState> build() => ready;
}

AnimeState _home({bool reduce = false}) => AnimeState(
  homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
  appearance: AppearanceSettings(reduceMotion: reduce),
);

Widget _client(Future<AnimeState> data, {Future<void> Function()? init}) =>
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => _Data(data))],
      child: ZelunaBootstrap(initializeRuntime: init ?? () async {}),
    );

ValueListenable<double> _progress(WidgetTester tester) =>
    tester.widget<ZelunaWordmark>(find.byType(ZelunaWordmark)).progress;

// The engine's shader compilation happens outside the fake test clock.
Future<void> _prepare(WidgetTester tester, {bool playable = true}) async {
  tester
      .widget<ZelunaWordmark>(find.byType(ZelunaWordmark))
      .onPrepared(playable);
  await tester.pump();
}

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('one intro survives runtime, data load and home handoff', (
    tester,
  ) async {
    final runtime = Completer<void>();
    final data = Completer<AnimeState>();
    await tester.pumpWidget(_client(data.future, init: () => runtime.future));
    final progress = _progress(tester);
    await tester.pump(const Duration(milliseconds: 750));
    expect(progress.value, 0);
    await _prepare(tester);
    await tester.pump(const Duration(milliseconds: 450));
    // A 450 ms stall must not skip straight past the first letter.
    expect(progress.value, inExclusiveRange(0, .04));
    expect(find.byType(AnimeApp), findsNothing);
    runtime.complete();
    await tester.pump();
    expect(find.byType(AnimeApp), findsOneWidget);
    expect(_progress(tester), same(progress));
    await tester.pump(const Duration(seconds: 2));
    expect(progress.value, 1);
    expect(find.byType(ZelunaStartupOverlay), findsOneWidget);
    data.complete(_home());
    await tester.pump();
    await tester.pump();
    expect(_progress(tester), same(progress));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.byType(ZelunaWordmark), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byType(ZelunaStartupOverlay), findsNothing);
    await _dispose(tester);
  }, variant: _clients);

  testWidgets(
    'steady frames preserve the approved timing after a short stall',
    (tester) async {
      // Keep the router's own transitions out of this frame check.
      await tester.pumpWidget(
        ProviderScope(
          child: ZelunaStartupOverlay(
            initialized: false,
            onFinished: () => fail('Still initializing'),
          ),
        ),
      );
      await _prepare(tester);
      final progress = _progress(tester);
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(progress.value, closeTo(200 / 1665, .001));
      await tester.pump(const Duration(milliseconds: 200));
      expect(progress.value, closeTo(250 / 1665, .001));
      expect(tester.binding.hasScheduledFrame, isTrue);
      for (var frame = 0; frame < 64; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(progress.value, 1);
      // ProviderScope always has a passive frame callback. Only an active
      // animation would request another frame while the data is still pending.
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(progress.value, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
      await _dispose(tester);
    },
  );

  testWidgets(
    'Android lays out the home page during the still beat before fading',
    (tester) async {
      await tester.pumpWidget(_client(Future.value(_home())));
      await tester.pump();
      await tester.pump();
      await _prepare(tester);
      final progress = _progress(tester);
      for (var frame = 0; frame < 70; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(AnimeApp), findsOneWidget);
      expect(find.byType(CatalogPage), findsNothing);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump();
      expect(find.byType(CatalogPage), findsOneWidget);
      expect(progress.value, lessThan(1));
      expect(_progress(tester), same(progress));
      final home = tester.state(find.byType(CatalogPage));
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.byType(ZelunaStartupOverlay), findsNothing);
      expect(tester.state(find.byType(CatalogPage)), same(home));
      await _dispose(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('an early tap stays skipped until data is ready', (tester) async {
    final data = Completer<AnimeState>();
    await tester.pumpWidget(_client(data.future));
    await tester.pump();
    await tester.tapAt(const Offset(30, 40));
    await tester.pump();
    expect(_progress(tester).value, 1);
    await _prepare(tester);
    data.complete(_home());
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byType(ZelunaStartupOverlay), findsNothing);
    expect(find.byType(CatalogPage), findsOneWidget);
    await _dispose(tester);
  }, variant: _clients);

  testWidgets('early results stay mounted beneath the skippable launch', (
    tester,
  ) async {
    await tester.pumpWidget(_client(Future.value(_home())));
    await tester.pump();
    await tester.pump();
    await _prepare(tester);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(AnimeApp), findsOneWidget);
    expect(_progress(tester).value, inExclusiveRange(0, 1));
    await tester.tapAt(const Offset(48, 48));
    await tester.pump();
    await tester.pump();
    expect(find.byType(ZelunaStartupOverlay), findsNothing);
    expect(find.byType(AnimeApp), findsOneWidget);
    await _dispose(tester);
  }, variant: _clients);

  testWidgets('a failed shader never traps the user behind the launch', (
    tester,
  ) async {
    await tester.pumpWidget(_client(Future.value(_home())));
    await tester.pump();
    await tester.pump();
    await _prepare(tester, playable: false);
    await tester.pump();
    expect(find.byType(ZelunaStartupOverlay), findsNothing);
    expect(find.byType(AnimeApp), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('startup never obscures an initial data error', (tester) async {
    final data = Completer<AnimeState>();
    await tester.pumpWidget(_client(data.future));
    await tester.pump();
    data.completeError(StateError('test failure'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(ZelunaWordmark), findsNothing);
    expect(find.text('内容暂时加载失败，请稍后重试。'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets(
    'system reduce motion holds a static word then exits immediately',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final data = Completer<AnimeState>();
      await tester.pumpWidget(_client(data.future));
      await tester.pump();
      expect(_progress(tester).value, 1);
      data.complete(_home());
      await tester.pump();
      await tester.pump();
      expect(find.byType(ZelunaStartupOverlay), findsNothing);
      await _dispose(tester);
    },
  );

  testWidgets('saved reduce motion stops the intro as soon as it loads', (
    tester,
  ) async {
    await tester.pumpWidget(_client(Future.value(_home(reduce: true))));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byType(ZelunaStartupOverlay), findsNothing);
    await _dispose(tester);
  });

  testWidgets('resize and rotation keep the glyphs centered and undistorted', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<AnimeState>();
    await tester.pumpWidget(_client(pending.future));
    final progress = _progress(tester);
    for (final (physical, scale) in [
      (const Size(1080, 2400), 2.625),
      (const Size(2400, 1080), 2.625),
      (const Size(840, 560), 1.25),
      (const Size(1920, 1080), 1.5),
      (const Size(3840, 2160), 2.0),
    ]) {
      tester.view.devicePixelRatio = scale;
      tester.view.physicalSize = physical;
      await tester.pump(const Duration(milliseconds: 40));
      final screen = physical / scale;
      final box = tester.getRect(find.byKey(const ValueKey('zeluna-wordmark')));
      expect((box.center - screen.center(Offset.zero)).distance, lessThan(.01));
      expect(box.size.aspectRatio, closeTo(1200 / 384, .0001));
      expect(box.width, lessThan(screen.width));
      expect(box.height, lessThan(screen.height));
      expect(_progress(tester), same(progress));
    }
    await _dispose(tester);
  });

  testWidgets(
    'other platforms retain the existing bootstrap',
    (tester) async {
      final pending = Completer<AnimeState>();
      await tester.pumpWidget(_client(pending.future));
      await tester.pump();
      expect(find.byType(ZelunaStartupOverlay), findsNothing);
      expect(find.byType(ZelunaStartupView), findsOneWidget);
      await _dispose(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
