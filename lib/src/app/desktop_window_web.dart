import 'package:flutter/foundation.dart';

/// Web has no OS window to hand over; the browser owns it.
Future<void> initializeDesktopWindow() async {}

final desktopWindow = DesktopWindow._();

class DesktopWindow {
  DesktopWindow._();

  final ValueListenable<bool> maximized = ValueNotifier(false);
  Future<void> setLaunching(bool enabled) async {}
  Future<void> setIntegratedTitleBar(bool enabled) async {}
  Future<void> setCaptionAreas(Int32List areas) async {}
  Future<void> startDragging() async {}
  Future<void> toggleMaximize() async {}
  Future<void> minimize() async {}
  Future<void> close() async {}
  Future<void> showSystemMenu() async {}
}
