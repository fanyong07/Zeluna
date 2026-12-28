import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

final desktopWindow = DesktopWindow._();

/// Initializes the desktop window plugin before widgets use it.
Future<void> initializeDesktopWindow() async {
  if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) return;
  await windowManager.ensureInitialized();
  if (Platform.isWindows) await desktopWindow._attach();
}

/// One listener for the host window, independent of the number of mounted tabs.
/// Widget tests that bypass main() never attach to a native window.
class DesktopWindow with WindowListener {
  DesktopWindow._();

  static const _channel = MethodChannel('app.anime.anime/window');
  final _maximized = ValueNotifier(false);
  ValueListenable<bool> get maximized => _maximized;
  bool _attached = false;
  bool _integrated = false;
  bool _launching = false;
  bool _browsing = false;
  Int32List? _captionAreas;

  Future<void> _attach() async {
    if (_attached) return;
    _maximized.value = await windowManager.isMaximized();
    windowManager.addListener(this);
    _attached = true;
  }

  @override
  void onWindowMaximize() => _maximized.value = true;

  @override
  void onWindowUnmaximize() => _maximized.value = false;

  @override
  void onWindowRestore() => _maximized.value = false;

  /// The loading surface and the first browsing route overlap briefly.
  /// Releasing either one must not flash a native caption between them.
  Future<void> setLaunching(bool enabled) async {
    if (!_attached) return;
    _launching = enabled;
    await _syncTitleBar();
  }

  Future<void> setIntegratedTitleBar(bool enabled) async {
    if (!_attached) return;
    _browsing = enabled;
    await _syncTitleBar();
  }

  Future<void> _syncTitleBar() async {
    final enabled = _launching || _browsing;
    if (_integrated == enabled) return;
    _integrated = enabled;
    if (!enabled) _captionAreas = null;
    try {
      await _channel.invokeMethod<void>('setIntegratedTitleBar', enabled);
    } on PlatformException catch (error) {
      if (_integrated == enabled) _integrated = !enabled;
      debugPrint('Window title bar could not change: ${error.code}');
    }
  }

  /// Layout width, toolbar height and the two unobstructed horizontal
  /// intervals in physical client pixels. Rebuilds with identical geometry
  /// need no round trip to Windows.
  Future<void> setCaptionAreas(Int32List areas) async {
    if (!_attached || !_integrated || listEquals(areas, _captionAreas)) return;
    _captionAreas = areas;
    try {
      await _channel.invokeMethod<void>('setCaptionAreas', areas);
    } on PlatformException catch (error) {
      _captionAreas = null;
      debugPrint('Title bar hit regions unavailable: ${error.code}');
    }
  }

  Future<void> startDragging() async {
    if (_attached) await windowManager.startDragging();
  }

  Future<void> toggleMaximize() async {
    if (!_attached) return;
    if (_maximized.value) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  Future<void> minimize() async {
    if (_attached) await windowManager.minimize();
  }

  Future<void> close() async {
    if (_attached) await windowManager.close();
  }

  Future<void> showSystemMenu() async {
    if (_attached) await windowManager.popUpWindowMenu();
  }
}
