import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/app/desktop_window.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const frames = MethodChannel('app.anime.anime/window');
  const controls = MethodChannel('window_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test(
    'the browsing frame is opt-in and follows native placement events',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(controls, (call) async {
        calls.add(call);
        if (call.method == 'isMaximized') return true;
        if (call.method == 'isFullScreen') return false;
        return null;
      });
      messenger.setMockMethodCallHandler(frames, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(controls, null);
        messenger.setMockMethodCallHandler(frames, null);
      });

      Future<void> emit(String name) => messenger.handlePlatformMessage(
        controls.name,
        controls.codec.encodeMethodCall(
          MethodCall('onEvent', {'eventName': name}),
        ),
        null,
      );

      // A widget test can construct the Windows header without a runner.
      await desktopWindow.setIntegratedTitleBar(true);
      await desktopWindow.toggleMaximize();
      await desktopWindow.close();
      expect(calls, isEmpty);

      await initializeDesktopWindow();
      expect(desktopWindow.maximized.value, isTrue);
      expect(calls.map((c) => c.method), ['ensureInitialized', 'isMaximized']);
      calls.clear();

      // Startup and browsing share the caption during the launch fade.
      await desktopWindow.setLaunching(true);
      expect(calls.single.arguments, isTrue);
      await desktopWindow.setIntegratedTitleBar(true);
      await desktopWindow.setLaunching(false);
      await desktopWindow.setIntegratedTitleBar(true);
      final areas = Int32List.fromList([1280, 58, 230, 430, 900, 1060]);
      await desktopWindow.setCaptionAreas(areas);
      await desktopWindow.setCaptionAreas(Int32List.fromList(areas));
      await desktopWindow.toggleMaximize();
      await emit('unmaximize');
      expect(desktopWindow.maximized.value, isFalse);
      await desktopWindow.toggleMaximize();
      await emit('maximize');
      expect(desktopWindow.maximized.value, isTrue);
      await desktopWindow.startDragging();
      await desktopWindow.showSystemMenu();
      await desktopWindow.minimize();
      await emit('restore');
      expect(desktopWindow.maximized.value, isFalse);
      await desktopWindow.setIntegratedTitleBar(false);
      await desktopWindow.setCaptionAreas(areas);
      await desktopWindow.close();

      expect(calls.map((c) => c.method), [
        'setIntegratedTitleBar',
        'setCaptionAreas',
        'unmaximize',
        'maximize',
        'isFullScreen',
        'startDragging',
        'popUpWindowMenu',
        'minimize',
        'setIntegratedTitleBar',
        'close',
      ]);
      expect(calls.first.arguments, isTrue);
      expect(calls[1].arguments, orderedEquals(areas));
      expect(calls[calls.length - 2].arguments, isFalse);
    },
    skip: Platform.isWindows ? false : 'Windows-only host window controls',
  );
}
