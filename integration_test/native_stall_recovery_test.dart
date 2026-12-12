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
  testWidgets('a starved primary switches to a playing backup without a tap', (
    tester,
  ) async {
    MediaKit.ensureInitialized();
    await NativeVideoCompatibility.instance.initialize();
    await initializeDesktopWindow();
    final temp = await Directory.systemTemp.createTemp('zeluna-starvation-qa-');
    Hive.init('${temp.path}/hive');
    final clip = await prepareLoopbackPlayerVideo(temp);
    final fixture = await LoopbackPlayerVideo.start(
      clip,
      stallPrimaryAt: 512 * 1024,
    );
    final account = IsolatedPlayerTestAccount(
      mediaBase: fixture.baseUri,
      mediaFormat: fixture.format,
      autoSwitchLine: true,
    );
    final clock = Stopwatch()..start();
    final frames = <int>[];
    final originalPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null && message.startsWith('playback_trace ')) {
        final event = jsonDecode(message.substring('playback_trace '.length));
        if (event['event'] == 'first_frame') {
          frames.add(clock.elapsedMilliseconds);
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
      }
      if (path.contains('backup.${fixture.format}') &&
          frames.length >= 2 &&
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
      'primary_ms': primaryMax.inMilliseconds,
      'backup_start_ms': backupStart.inMilliseconds,
      'backup_ms': backupMax.inMilliseconds,
      'frame_times_ms': frames,
      'elapsed_ms': clock.elapsedMilliseconds,
    };
    binding.reportData = evidence;
    debugPrint('NATIVE_STALL_VALIDATION ${jsonEncode(evidence)}');
    expect(fixture.primaryBlocked, isTrue);
    expect(primaryMax, greaterThan(const Duration(seconds: 3)));
    expect(frames, hasLength(2));
    expect(
      backupStart,
      greaterThanOrEqualTo(primaryMax - const Duration(seconds: 2)),
    );
    expect(backupMax, greaterThan(primaryMax + const Duration(seconds: 2)));
    expect(tester.takeException(), isNull);
  });
}
