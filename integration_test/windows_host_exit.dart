// Standalone Windows runner regression. Build this target in a QA checkout:
// flutter build windows --release --no-pub -t integration_test/windows_host_exit.dart
// Launch the resulting exe with "required" and "close", also with "-caption"
// appended. Each process must print its mode after the first frame and exit 0.
// Run outside flutter_test so that a native crash cannot pass as a lost tester.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:anime/src/app/desktop_window.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

Future<void> main(List<String> args) async {
  const modes = {'required', 'close', 'required-caption', 'close-caption'};
  if (!Platform.isWindows || args.length != 1 || !modes.contains(args.single)) {
    exit(64);
  }
  final mode = args.single;
  // A hang or a framework error must be distinguishable from a clean exit.
  Timer(const Duration(seconds: 20), () => exit(2));
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    exit(3);
  };
  await initializeDesktopWindow();
  if (mode.endsWith('-caption')) {
    await desktopWindow.setIntegratedTitleBar(true);
  }
  runApp(const SizedBox.shrink());
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
  stdout.writeln('Zeluna host exit: $mode');
  await stdout.flush();
  if (mode.startsWith('required')) {
    // Matches the exit after launching the Windows updater, without installing.
    await ServicesBinding.instance.exitApplication(ui.AppExitType.required);
  } else {
    await desktopWindow.close();
  }
}
