import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> mountControls(
  WidgetTester tester,
  Size size, {
  double textScale = 1,
  EdgeInsets padding = EdgeInsets.zero,
  ValueChanged<bool>? onDanmaku,
  VoidCallback? onDanmakuPanel,
  ValueChanged<String>? onSend,
  TargetPlatform platform = TargetPlatform.android,
  VoidCallback? onFullscreen,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  final input = TextEditingController();
  addTearDown(input.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: AnimeTheme.dark(),
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          padding: padding,
          textScaler: TextScaler.linear(textScale),
        ),
        child: Scaffold(
          body: Stack(
            children: [
              PlayerBottomBar(
                line: null,
                settings: const PlaybackSettings(),
                services: const ExternalServiceSettings(),
                danmaku: const DanmakuSettings(),
                position: const Duration(minutes: 2, seconds: 28),
                duration: const Duration(minutes: 23, seconds: 15),
                buffer: const Duration(minutes: 4),
                volume: 100,
                playing: true,
                buffering: false,
                loadingLine: false,
                fullscreen: size.width > size.height,
                muted: false,
                onPlayPause: () async {},
                onPreviousEpisode: () async {},
                onNextEpisode: () async {},
                onSeek: (_) async {},
                onMute: () async {},
                onVolumeChanged: (_) {},
                onSpeedSelected: (_) {},
                onFullscreen: () async {
                  onFullscreen?.call();
                },
                onDanmakuPanel: onDanmakuPanel ?? () {},
                onDanmakuEnabledChanged: onDanmaku ?? (_) {},
                danmakuInput: input,
                onSendDanmaku: onSend ?? (_) {},
                onEpisodePanel: () {},
                onLinePanel: () {},
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'portrait has only a danmaku toggle and fullscreen at the outer right',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var fullscreenCalls = 0;
      bool? danmakuEnabled;
      await mountControls(
        tester,
        const Size(390, 844),
        padding: const EdgeInsets.only(right: 16),
        onFullscreen: () => fullscreenCalls++,
        onDanmaku: (value) => danmakuEnabled = value,
      );
      expect(find.byTooltip('弹幕设置'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      final fullscreen = tester.getRect(find.byTooltip('全屏'));
      final toggle = tester.getRect(
        find.byKey(const ValueKey('playerDanmakuQuickToggle')),
      );
      expect(fullscreen.left, greaterThanOrEqualTo(toggle.right + 8));
      expect(fullscreen.right, closeTo(390 - 16 - 10, .1));
      expect(fullscreen.height, greaterThanOrEqualTo(40));
      await tester.tap(find.byTooltip('全屏'));
      await tester.tap(find.byTooltip('关闭弹幕'));
      expect(fullscreenCalls, 1);
      expect(danmakuEnabled, isFalse);
      expect(tester.takeException(), isNull);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'wide landscape keeps smaller artwork and visible space between groups',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final toggles = <bool>[];
      var settingsCalls = 0;
      await mountControls(
        tester,
        const Size(1194, 672),
        onDanmaku: toggles.add,
        onDanmakuPanel: () => settingsCalls++,
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.pause_rounded)).size,
        lessThanOrEqualTo(26),
      );
      final check = find.byKey(const ValueKey('danmakuOnIcon'));
      final gear = find.byKey(const ValueKey('danmakuSettingsIcon'));
      expect(find.byIcon(Icons.comment_outlined), findsNothing);
      for (final icon in [check, gear]) {
        expect(tester.getSize(icon).longestSide, lessThanOrEqualTo(20));
      }
      expect(tester.getRect(check).right, lessThan(tester.getRect(gear).left));
      await tester.tap(check);
      expect(toggles, [false]);
      expect(settingsCalls, 0);
      await tester.tap(gear);
      expect(settingsCalls, 1);
      expect(toggles, [false]);
      expect(
        tester.widget<TextField>(find.byType(TextField)).style!.fontSize,
        lessThanOrEqualTo(12),
      );
      expect(
        tester.widget<Text>(find.text('线路')).style!.fontSize,
        inInclusiveRange(12, 14),
      );
      final send = tester.getRect(find.widgetWithText(TextButton, '发送'));
      expect(send.width, greaterThanOrEqualTo(40));
      expect(send.height, greaterThanOrEqualTo(40));
      expect(
        tester.getSize(find.byType(TextField)).height,
        greaterThanOrEqualTo(40),
      );
      final inputWidget = tester.widget<TextField>(find.byType(TextField));
      expect(inputWidget.textAlignVertical, TextAlignVertical.center);
      expect(
        inputWidget.decoration!.hintStyle!.fontSize,
        inputWidget.style!.fontSize,
      );
      final next = tester.getRect(find.byTooltip('下一集'));
      final settings = tester.getRect(find.byTooltip('弹幕设置'));
      final episode = tester.getRect(find.byTooltip('选集'));
      final speed = tester.getRect(find.byTooltip('播放速度'));
      final route = tester.getRect(find.byTooltip('线路'));
      expect(settings.left - next.right, greaterThanOrEqualTo(20));
      expect(speed.left - episode.right, greaterThanOrEqualTo(8));
      expect(route.left - speed.right, greaterThanOrEqualTo(8));
      expect(
        tester.getSize(find.byTooltip('暂停')).shortestSide,
        greaterThanOrEqualTo(40),
      );
      expect(tester.takeException(), isNull);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'Windows hint, typed text and send stay on the same center line',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final sent = <String>[];
      for (final width in [854.0, 1536.0]) {
        await mountControls(
          tester,
          Size(width, 600),
          platform: TargetPlatform.windows,
          textScale: 1.3,
          onSend: sent.add,
        );
        final send = find.widgetWithText(TextButton, '发送');
        final center = tester.getCenter(send).dy;
        expect(tester.getCenter(find.text('发条弹幕吧…')).dy, closeTo(center, 2));
        await tester.enterText(find.byType(TextField), '海边的清晨');
        await tester.pump();
        final editable = tester
            .state<EditableTextState>(find.byType(EditableText))
            .renderEditable;
        final caret = editable.getLocalRectForCaret(
          const TextPosition(offset: 5),
        );
        expect(editable.localToGlobal(caret.center).dy, closeTo(center, 2));
        await tester.tap(send);
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
      debugDefaultTargetPlatformOverride = null;
      expect(sent, ['海边的清晨', '海边的清晨']);
    },
  );

  testWidgets(
    'landscape keeps controls and inline composer at small widths and increased text scale',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final width in [568.0, 640.0, 800.0, 854.0, 1097.0, 1280.0]) {
        for (final scale in [1.0, 1.3]) {
          await mountControls(tester, Size(width, 320), textScale: scale);
          expect(
            tester.takeException(),
            isNull,
            reason: 'width=$width scale=$scale',
          );
          expect(find.byType(TextField), findsOneWidget);
          expect(find.byTooltip('弹幕设置'), findsOneWidget);
          final play = tester.getRect(find.byTooltip('暂停'));
          final input = tester.getRect(find.byType(TextField));
          final full = tester.getRect(find.byTooltip('退出全屏'));
          expect((play.center.dy - input.center.dy).abs(), lessThan(2));
          expect(
            input.width,
            greaterThan(24),
            reason: 'composer must remain usable width=$width scale=$scale',
          );
          expect(full.right, closeTo(width - 10, .1));
        }
      }
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
