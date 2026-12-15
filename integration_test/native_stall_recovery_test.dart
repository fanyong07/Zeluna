import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/video/native_video_compatibility.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'support/generated_player_video.dart';
import 'support/isolated_player_environment.dart';

// The failure is a real suspended loopback HTTP response, not a synthetic
// player event. The generated clip and temporary account never contact a provider.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  }
  testWidgets(
    'a frozen startup yields to a verified backup before the hard deadline',
    (tester) => _exerciseStall(tester, binding, duringStartup: true),
  );
  // Opt in only for the fixed-rate clip that reproduces the partial MP4
  // startup stall. Other encoders may deliver enough data to start at 512 KiB.
  if (const bool.fromEnvironment('ZELUNA_QA_PARTIAL_MP4')) {
    testWidgets(
      'a partially buffered MP4 yields when the cache stops growing',
      (tester) =>
          _exerciseStall(tester, binding, duringStartup: true, partial: true),
    );
  }
  testWidgets(
    'a starved primary switches to a playing backup without a tap',
    (tester) => _exerciseStall(tester, binding, duringStartup: false),
  );
}

Future<void> _exerciseStall(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding, {
  required bool duringStartup,
  bool partial = false,
}) async {
  MediaKit.ensureInitialized();
  await NativeVideoCompatibility.instance.initialize();
  await initializeDesktopWindow();
  final temp = await Directory.systemTemp.createTemp('zeluna-starvation-qa-');
  Hive.init('${temp.path}/hive');
  final clip = await prepareLoopbackPlayerVideo(temp);
  final fixture = await LoopbackPlayerVideo.start(
    clip,
    // Stop at the header for startup. For mid-stream stalls wait until
    // the primary actually plays, independent of bitrate and buffering.
    stallPrimaryAt: duringStartup ? (partial ? 512 * 1024 : 32) : null,
    pacePrimary: !duringStartup,
  );
  final account = IsolatedPlayerTestAccount(
    mediaBase: fixture.baseUri,
    mediaFormat: fixture.format,
    autoSwitchLine: true,
  );
  final clock = Stopwatch()..start();
  final frames = <int>[];
  final requiredFrames = duringStartup ? 1 : 2;
  int? cutAt;
  int? stallAt;
  int? switchAt;
  String? timeoutPhase;
  final originalPrint = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null && message.startsWith('playback_trace ')) {
      final event = jsonDecode(message.substring('playback_trace '.length));
      if (event['event'] == 'first_frame') {
        frames.add(clock.elapsedMilliseconds);
      } else if (event['event'] == 'buffering_started' &&
          frames.length == 1 &&
          cutAt != null &&
          switchAt == null) {
        // Ignore the backup's own initial buffering before its first frame.
        stallAt ??= clock.elapsedMilliseconds;
      } else if (event['event'] == 'auto_switch_started') {
        switchAt = clock.elapsedMilliseconds;
      } else if (event['event'] == 'native_startup_timeout') {
        timeoutPhase = event['phase'] as String?;
      }
    }
    originalPrint(message, wrapWidth: wrapWidth);
  };
  addTearDown(() async {
    debugPrint = originalPrint;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
    await fixture.close();
    await Hive.close();
    await temp.delete(recursive: true);
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => account)],
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: PlayerPage(
          request: PlaySessionRequest(
            subject: playerTestSubject,
            episodes: const [playerTestEpisode],
            episode: playerTestEpisode,
          ),
        ),
      ),
    ),
  );
  while (find.byType(Video).evaluate().isEmpty &&
      clock.elapsed < const Duration(seconds: 15)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(find.byType(Video), findsWidgets);
  final video = tester.widget<Video>(find.byType(Video).first);
  final player = video.controller.player;
  var primaryMax = Duration.zero;
  var backupStart = Duration.zero;
  var backupMax = Duration.zero;
  while (clock.elapsed < const Duration(seconds: 38)) {
    await tester.pump(const Duration(milliseconds: 100));
    final state = player.state;
    final path = state.playlist.medias.firstOrNull?.uri ?? '';
    if (path.contains('primary.${fixture.format}') &&
        frames.isNotEmpty &&
        state.position > primaryMax) {
      primaryMax = state.position;
      if (!duringStartup &&
          cutAt == null &&
          state.playing &&
          !state.buffering &&
          primaryMax > const Duration(milliseconds: 3200)) {
        cutAt = clock.elapsedMilliseconds;
        fixture.suspendPrimary();
      }
    }
    if (path.contains('backup.${fixture.format}') &&
        frames.length >= requiredFrames &&
        state.playing &&
        !state.buffering) {
      if (backupStart == Duration.zero) backupStart = state.position;
      backupMax = state.position;
      if (backupMax > primaryMax + const Duration(seconds: 2)) break;
    }
  }
  final evidence = <String, Object?>{
    'format': fixture.format,
    'platform': Platform.operatingSystem,
    'blocked': fixture.primaryBlocked,
    'partial_mp4': partial,
    'primary_ms': primaryMax.inMilliseconds,
    'cut_ms': cutAt,
    'backup_start_ms': backupStart.inMilliseconds,
    'backup_ms': backupMax.inMilliseconds,
    'frame_times_ms': frames,
    'switch_ms': switchAt,
    'timeout_phase': timeoutPhase,
    if (stallAt != null && frames.length == 2)
      'recovery_ms': frames.last - stallAt!,
    'elapsed_ms': clock.elapsedMilliseconds,
  };
  binding.reportData = evidence;
  final marker = duringStartup
      ? 'NATIVE_STARTUP_STALL'
      : 'NATIVE_STALL_VALIDATION';
  debugPrint('$marker ${jsonEncode(evidence)}');
  expect(fixture.primaryBlocked, isTrue);
  expect(frames, hasLength(requiredFrames));
  expect(switchAt, isNotNull);
  expect(frames.last, greaterThanOrEqualTo(switchAt!));
  if (duringStartup) {
    expect(primaryMax, Duration.zero);
    expect(frames.single, lessThan(15000));
    expect(timeoutPhase, 'soft');
  } else {
    expect(cutAt, isNotNull);
    expect(primaryMax, greaterThan(const Duration(seconds: 3)));
  }
  expect(
    backupStart,
    greaterThanOrEqualTo(primaryMax - const Duration(seconds: 2)),
  );
  expect(backupMax, greaterThan(primaryMax + const Duration(seconds: 2)));
  expect(tester.takeException(), isNull);
}
