import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:media_kit/media_kit.dart';

import 'src/app/anime_app.dart';
import 'src/app/deferred_fonts.dart';
import 'src/app/desktop_window.dart';
import 'src/app/startup_overlay.dart';
import 'src/player/playback_journal.dart';
import 'src/player/video/native_video_compatibility.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'KazumiRules',
    ], await rootBundle.loadString('assets/licenses/KazumiRules-LICENSE.txt'));
    yield LicenseEntryWithLineBreaks([
      'Instrument Serif',
    ], await rootBundle.loadString('assets/licenses/OFL-InstrumentSerif.txt'));
  });
  // Desktop plugins must be initialized before the first frame.
  await initializeDesktopWindow();
  runApp(const ZelunaBootstrap());
}

class ZelunaBootstrap extends StatefulWidget {
  const ZelunaBootstrap({super.key, this.initializeRuntime});

  final Future<void> Function()? initializeRuntime;

  @override
  State<ZelunaBootstrap> createState() => _ZelunaBootstrapState();
}

class _ZelunaBootstrapState extends State<ZelunaBootstrap> {
  bool _ready = false;
  bool _initializing = false;
  bool _launchFinished = false;
  bool _wordStill = false;
  Object? _initializationError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initialize());
    });
  }

  Future<void> _initialize() async {
    if (_initializing) return;
    _initializing = true;
    if (_initializationError != null && mounted) {
      setState(() => _initializationError = null);
    }

    try {
      await (widget.initializeRuntime?.call() ?? _initializeRuntime());
      if (!mounted) return;
      setState(() => _ready = true);
      // The large emphasis fonts are intentionally loaded after the real app
      // takes over, so startup does not wait on them.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(loadDeferredFonts());
      });
    } catch (error) {
      if (mounted) setState(() => _initializationError = error);
    } finally {
      _initializing = false;
    }
  }

  Future<void> _initializeRuntime() async {
    MediaKit.ensureInitialized();
    unawaited(PlaybackJournal.initialize());
    await NativeVideoCompatibility.instance.initialize();
    await Hive.initFlutter('anime');
  }

  @override
  Widget build(BuildContext context) {
    final showLaunch =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.windows);
    if (!showLaunch) {
      return _ready ? const ProviderScope(child: AnimeApp()) : _bootstrapView();
    }

    // On phones the first poster layout can monopolize the UI thread. Use
    // the still beat at the end of the word for that layout, while settings
    // and catalog data load from the start.
    final deferPage =
        defaultTargetPlatform == TargetPlatform.android &&
        !_wordStill &&
        !_launchFinished;
    final app = deferPage
        ? const AnimeApp(deferFirstPage: true)
        : const AnimeApp();
    return ProviderScope(
      child: Stack(
        textDirection: TextDirection.ltr,
        fit: StackFit.expand,
        children: [
          _ready ? app : _bootstrapView(),
          if (!_launchFinished && _initializationError == null)
            ZelunaStartupOverlay(
              initialized: _ready,
              onWordStill: deferPage
                  ? () => setState(() => _wordStill = true)
                  : null,
              onFinished: () => setState(() => _launchFinished = true),
            ),
        ],
      ),
    );
  }

  Widget _bootstrapView() {
    return MaterialApp(
      title: 'Zeluna',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: Stack(
        children: [
          const ZelunaStartupView(),
          if (_initializationError != null)
            Positioned(
              left: 24,
              right: 24,
              bottom: 48,
              child: SafeArea(
                child: Center(
                  child: FilledButton.tonal(
                    onPressed: _initialize,
                    child: const Text('启动失败，点击重试'),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
