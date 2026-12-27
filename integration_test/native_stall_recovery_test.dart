import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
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

enum _Cut { header, incompleteFrame, playablePrefix, whilePlaying }

const _partial = bool.fromEnvironment('ZELUNA_QA_PARTIAL_MP4');

// The failure is a real suspended loopback HTTP response, not a synthetic
// player event. The generated clip and temporary account never contact a provider.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  }
  // Each case gets the same healthy starting inventory. Without isolation
  // the previous case's failure can legitimately select the backup first.
  setUp(LocalRouteRanker.instance.resetForTesting);
  tearDown(LocalRouteRanker.instance.resetForTesting);
  File? local;
  if (_partial && !const bool.fromEnvironment('ZELUNA_QA_H264')) {
    setUpAll(() async {
      if (!Platform.isWindows) {
        throw StateError('Supply a fixed-layout QA MP4 with ZELUNA_QA_H264.');
      }
      final dir = await Directory.systemTemp.createTemp('zeluna-stall-clip-');
      addTearDown(() => dir.delete(recursive: true));
      local = File('${dir.path}/fixture.mp4');
      // Reserve the index up to the first packet. At 512 KiB only the
      // start of the first picture has arrived. At 1 MiB several seconds
      // have decoded. Never silently run a partial-MP4 test on the AVI.
      final clip = await Process.run('ffmpeg.exe', [
        ...('-hide_banner -loglevel error -nostdin -n '
                '-f lavfi -i testsrc2=size=640x360:rate=24 '
                '-f lavfi -i anullsrc=r=44100:cl=stereo -t 180 '
                '-c:v libx264 -threads:v 3 -preset ultrafast -pix_fmt yuv420p '
                '-b:v 640k -minrate 640k -maxrate 640k -bufsize 1280k -g 48 '
                '-x264-params nal-hrd=cbr:scenecut=0 -c:a aac -b:a 64k '
                '-moov_size 524160')
            .split(' '),
        local!.path,
      ]);
      expect(clip.exitCode, 0, reason: 'Could not create the H.264 fixture');
    });
  }
  for (final entry in {
    _Cut.header:
        'a frozen startup yields to a verified backup before the hard deadline',
    if (_partial) ...{
      _Cut.incompleteFrame:
          'a partially buffered MP4 yields when the cache stops growing',
      _Cut.playablePrefix:
          'a playable MP4 prefix resumes on the backup after starvation',
    },
    _Cut.whilePlaying:
        'a starved primary switches to a playing backup without a tap',
  }.entries) {
    testWidgets(
      entry.value,
      (tester) => _exerciseStall(tester, binding, entry.key, local),
    );
  }
}

Future<void> _exerciseStall(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding,
  _Cut cut,
  File? local,
) async {
  final duringStartup = cut == _Cut.header || cut == _Cut.incompleteFrame;
  MediaKit.ensureInitialized();
  await NativeVideoCompatibility.instance.initialize();
  await initializeDesktopWindow();
  final temp = await Directory.systemTemp.createTemp('zeluna-starvation-qa-');
  addTearDown(() => temp.delete(recursive: true));
  final clip = local ?? await prepareLoopbackPlayerVideo(temp);
  if (_partial) {
    final header = await clip.openRead(4, 8).expand((bytes) => bytes).toList();
    expect(ascii.decode(header), 'ftyp');
  }
  Hive.init('${temp.path}/hive');
  addTearDown(Hive.close);
  final fixture = await LoopbackPlayerVideo.start(
    clip,
    stallPrimaryAt: switch (cut) {
      _Cut.header => 32,
      _Cut.incompleteFrame => 512 * 1024,
      _Cut.playablePrefix => 1024 * 1024,
      _Cut.whilePlaying => null,
    },
    pacePrimary: cut == _Cut.whilePlaying,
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
  var maxTickGap = 0;
  int? lastTick;
  void tick() {
    final now = clock.elapsedMilliseconds;
    final gap = now - (lastTick ?? now);
    if (gap > maxTickGap) maxTickGap = gap;
    lastTick = now;
  }

  final diagnostics = <List<Object>>[];

  while (clock.elapsed < const Duration(seconds: 38)) {
    await tester.pump(const Duration(milliseconds: 100));
    final state = player.state;
    final path = state.playlist.medias.firstOrNull?.uri ?? '';
    if (duringStartup &&
        frames.isEmpty &&
        clock.elapsed.inSeconds >= 7 + 3 * diagnostics.length) {
      diagnostics.add([
        clock.elapsedMilliseconds,
        state.playing,
        state.buffering,
        state.position.inMilliseconds,
        state.buffer.inMilliseconds,
      ]);
    }
    if (cut == _Cut.playablePrefix && fixture.primaryBlocked) {
      cutAt ??= clock.elapsedMilliseconds;
    }
    if (path.contains('primary.${fixture.format}') &&
        frames.isNotEmpty &&
        state.position > primaryMax) {
      primaryMax = state.position;
      tick();
      if (cut == _Cut.whilePlaying &&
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
      if (state.position > backupMax) tick();
      if (backupStart == Duration.zero) backupStart = state.position;
      backupMax = state.position;
      if (backupMax > primaryMax + const Duration(seconds: 2)) break;
    }
  }
  final evidence = <String, Object?>{
    'format': fixture.format,
    'platform': Platform.operatingSystem,
    'blocked': fixture.primaryBlocked,
    'cut': cut.name,
    'partial_mp4': cut == _Cut.incompleteFrame,
    if (diagnostics.isNotEmpty) 'startup_samples': diagnostics,
    if (!duringStartup) 'max_tick_gap_ms': maxTickGap,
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
    // A late primary packet after a long freeze must not hide the outage.
    expect(maxTickGap, inExclusiveRange(0, 10000));
    if (stallAt != null) expect(frames.last - stallAt!, lessThan(10000));
  }
  expect(
    backupStart,
    greaterThanOrEqualTo(primaryMax - const Duration(seconds: 2)),
  );
  expect(backupMax, greaterThan(primaryMax + const Duration(seconds: 2)));
  expect(tester.takeException(), isNull);
}
