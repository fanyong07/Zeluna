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

// Repeatedly replace the entire page (not merely the playlist) while event
// callbacks are active. Exercise actual delayed native destruction, in-process.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'retiring native players cannot disrupt a later page',
    (tester) async {
      MediaKit.ensureInitialized();
      await NativeVideoCompatibility.instance.initialize();
      await initializeDesktopWindow();
      final temp = await Directory.systemTemp.createTemp('zeluna-retire-qa-');
      Hive.init('${temp.path}/hive');
      final fixture = await LoopbackPlayerVideo.start(
        await prepareLoopbackPlayerVideo(temp),
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 500));
        await fixture.close();
        await Hive.close();
        await temp.delete(recursive: true);
      });
      Future<void> until(bool Function() ready, String reason) async {
        final clock = Stopwatch()..start();
        while (!ready() && clock.elapsed < const Duration(seconds: 20)) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(ready(), isTrue, reason: reason);
      }

      var decoded = 0;
      var duringOpen = 0;
      for (var i = 0; i < 9; i++) {
        final account = IsolatedPlayerTestAccount(
          mediaBase: fixture.baseUri,
          mediaFormat: fixture.format,
        );
        final previousRequests = fixture.requests.length;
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
                  initialLine: account.lineFor(playerTestEpisode),
                ),
              ),
            ),
          ),
        );
        await until(
          () => fixture.requests.length > previousRequests,
          'HTTP open $i',
        );
        if (i.isEven) {
          await until(() => account.firstFrames > 0, 'decoded frame $i');
          decoded++;
        } else if (account.firstFrames == 0) {
          duringOpen++;
        }
        if (i == 8) {
          final player = tester
              .widget<Video>(find.byType(Video).first)
              .controller
              .player;
          final start = player.state.position;
          final elapsed = Stopwatch()..start();
          while (elapsed.elapsed < const Duration(seconds: 7)) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(player.state.playing, isTrue);
          expect(
            player.state.position - start,
            greaterThan(const Duration(seconds: 3)),
          );
        } else {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
        expect(tester.takeException(), isNull);
      }
      expect(duringOpen, greaterThan(0));
      final evidence = <String, Object?>{
        'platform': Platform.operatingSystem,
        'pages': 9,
        'closed_during_open': duringOpen,
        'confirmed_decoded': decoded,
        'final_playing_after_grace': true,
      };
      binding.reportData = evidence;
      debugPrint('NATIVE_RETIREMENT ${jsonEncode(evidence)}');
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
