import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/ui/playback_line_tile.dart';
import 'package:anime/src/player/video/native_android_surface_controller.dart';
import 'package:anime/src/player/video/native_video_compatibility.dart';
import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'support/live_switch_account.dart';

/// Opt in with --dart-define=ZELUNA_LIVE_SWITCH_QA=true. Android additionally
/// requires the .qa variant and the explicit launch extra --ez zelunaLiveQa true.
/// ZELUNA_LIVE_RETURN_ONLY runs just the reverse and rapid sequence from ep 9.
/// ZELUNA_LIVE_RAPID_ONLY runs two rapid pairs (9 to 7 to 9) on a short budget.
/// ZELUNA_LIVE_CHANGE_ROUTE adds a manual desktop route change and resume.
/// ZELUNA_LIVE_ROUTE_ONLY isolates a desktop route change, favoring MP4 when available.
/// Real network traffic. Never run as a CI fixture or against a user's profile.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('ZELUNA_LIVE_SWITCH_QA');
  const returnOnly = bool.fromEnvironment('ZELUNA_LIVE_RETURN_ONLY');
  const rapidOnly = bool.fromEnvironment('ZELUNA_LIVE_RAPID_ONLY');
  final routeOnly =
      Platform.isWindows &&
      const bool.fromEnvironment('ZELUNA_LIVE_ROUTE_ONLY');
  if (enabled) {
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  }
  testWidgets(
    'public routes survive forward, backward and rapid taps',
    (tester) async {
      final run = _LiveRun(tester, binding);
      final original = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null && message.startsWith('playback_trace ')) {
          run.trace(message.substring('playback_trace '.length));
        } else if (message?.startsWith('LIVE_SWITCH ') == true) {
          original(message, wrapWidth: wrapWidth);
        }
      };
      final account = run.account;
      final container = ProviderContainer(
        overrides: [animeControllerProvider.overrideWith(() => account)],
      );
      Directory? temporary;
      var success = false;
      try {
        await run.enter();
        MediaKit.ensureInitialized();
        await NativeVideoCompatibility.instance.initialize();
        await initializeDesktopWindow();
        temporary = await Directory.systemTemp.createTemp('zeluna-live-');
        Hive.init('${temporary.path}/hive');
        run.stage = 'catalog';
        await container
            .read(animeControllerProvider.future)
            .timeout(const Duration(seconds: 20));
        final detail = account.detailBundle;
        run.episodes = detail.episodes;
        run.report({'catalog_episodes': detail.episodes.length});
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: PlayerPage(
                request: PlaySessionRequest(
                  subject: detail.subject,
                  episodes: detail.episodes,
                  episode: run.episode(returnOnly || rapidOnly ? 9 : 7),
                ),
                nativeVideoControllerFactory: run.controller,
              ),
            ),
          ),
        );
        // Let real warmup run on the first episode. Later hops exercise cold
        // switches and cached previous results without forcing a particular route.
        if (routeOnly) {
          await run.prove(7, seconds: 8);
          await run.changeRoute(preferMp4: true);
        } else if (rapidOnly || returnOnly) {
          await run.prove(9, seconds: rapidOnly ? 3 : 4);
        } else {
          await run.prove(7, seconds: 19);
          await run.pauseResume();
          if (Platform.isWindows &&
              const bool.fromEnvironment('ZELUNA_LIVE_CHANGE_ROUTE')) {
            await run.changeRoute();
          }
          await run.hop(8);
          await run.hop(9);
        }
        if (!routeOnly) {
          if (rapidOnly) {
            await run.hop(7, rapid: true, seconds: 3);
          } else {
            await run.hop(8);
            await run.hop(7);
          }
          await run.hop(9, rapid: true);
        }
        run.stage = 'finish';
        expect(tester.takeException() == null, isTrue);
        success = true;
      } catch (error, stack) {
        // Third party exceptions may contain media URLs or signed query strings.
        final location = RegExp(
          r'production_episode_switching_test\.dart:(\d+)',
        ).firstMatch(stack.toString());
        run.report({
          'failure_line': int.tryParse(location?.group(1) ?? ''),
          'timeout': error is TimeoutException,
          'flutter_error': tester.takeException() != null,
        });
        fail('Live episode switch failed at ${run.stage}');
      } finally {
        try {
          if (temporary != null) {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 600));
            await Hive.close();
            if (await temporary.exists()) {
              await temporary.delete(recursive: true);
            }
          }
        } finally {
          container.dispose();
          debugPrint = original;
          await run.finish(success);
        }
      }
    },
    skip: !enabled || !(Platform.isAndroid || Platform.isWindows),
    timeout: const Timeout(Duration(minutes: 8)),
  );
}

class _LiveRun {
  _LiveRun(this.tester, this.binding);

  static const _traffic = MethodChannel('app.anime.anime/network-status');
  static const _events = {
    'play_requested',
    'line_lookup_completed',
    'line_open_requested',
    'player_open_dispatched',
    'line_open_failed',
    'line_probe_failed',
    'line_rejected',
    'native_startup_timeout',
    'auto_switch_started',
    'first_frame',
    'buffering_started',
    'buffering_ended',
    'runtime_failure',
    'playback_failed',
    'stall_detected',
    'media_request_failed',
    'decoder_fallback',
    'recovery_started',
    'episode_transition_warmup_hit',
    'recent_episode_route_hit',
    'next_warmup_started',
    'next_warmup_primary_ready',
    'next_warmup_failed',
    'playback_recovered',
  };
  final WidgetTester tester;
  final IntegrationTestWidgetsFlutterBinding binding;
  final account = LiveSwitchAccount();
  final clock = Stopwatch()..start();
  late List<AnimeEpisode> episodes;
  late NativeVideoController video;
  late int Function() serial;
  String stage = 'start';
  int? initialBytes;
  int? usedBytes;
  bool keepAwake = false;
  int requested = 0;
  int opened = -1;
  int frameCount = 0;
  int started = 0;
  int switches = 0;
  int autoSwitches = 0;
  int errors = 0;
  int? firstFrame;
  final _providers = <Object>{};
  int? bufferingAt;
  int bufferingMs = 0;
  int stalls = 0;
  bool sampling = false;
  int get now => clock.elapsedMilliseconds;
  Player get player => video.player;
  AnimeEpisode episode(int n) => episodes.singleWhere((ep) => ep.number == n);

  void report(Map<String, Object?> values) {
    debugPrint(
      'LIVE_SWITCH ${jsonEncode({'ms': now, 'episode': requested, ...values, if (usedBytes != null) 'traffic_kib': usedBytes! ~/ 1024})}',
    );
  }

  Future<int> traffic() async {
    final bytes = await _traffic.invokeMethod<int>('qaTrafficBytes');
    if (bytes == null || bytes < 0) throw StateError('no_qa_counter');
    return bytes;
  }

  Future<void> enter() async {
    if (Platform.isAndroid) {
      stage = 'qa_launch';
      initialBytes = await traffic();
      stage = 'foreground';
      report({'waiting_foreground': true});
      while (binding.lifecycleState != AppLifecycleState.resumed &&
          now < 90000) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(binding.lifecycleState, AppLifecycleState.resumed);
      await WakelockPlus.enable();
      keepAwake = true;
    }
    report({'platform': Platform.operatingSystem, 'foreground': true});
  }

  Future<void> finish(bool success) async {
    if (keepAwake) await WakelockPlus.disable();
    if (initialBytes != null) usedBytes = await traffic() - initialBytes!;
    report({
      'finished': true,
      'passed': success,
      'stage': stage,
      'switch_taps': switches,
      'decoded_visits': account.decodedEpisodes.length,
      'auto_switches': autoSwitches,
      'native_errors': errors,
    });
  }

  NativeVideoController controller(int Function() readSerial) {
    serial = readSerial;
    video = NativeVideoController(readOpenSerial: readSerial);
    video.track(player.stream.error.listen((_) => errors++));
    video.track(
      player.stream.buffering.listen((isBuffering) {
        if (!sampling) return;
        if (isBuffering && bufferingAt == null) {
          bufferingAt = now;
          stalls++;
        } else if (!isBuffering && bufferingAt != null) {
          bufferingMs += now - bufferingAt!;
          bufferingAt = null;
        }
      }),
    );
    return video;
  }

  void trace(String json) {
    final data = jsonDecode(json) as Map;
    final event = data['event'];
    if (!_events.contains(event)) return;
    if (event == 'play_requested') {
      requested = data['episode_number'] as int;
      started = now;
      firstFrame = null;
    }
    if (event == 'auto_switch_started') autoSwitches++;
    if (event == 'first_frame') firstFrame ??= now - started;
    final provider = data['provider'];
    if (provider != null) _providers.add(provider);
    report({
      'event': event,
      'elapsed': now - started,
      if (provider != null) 'route': _providers.toList().indexOf(provider) + 1,
      if (const {'hls', 'm3u8', 'mp4', 'dash', 'mkv'}.contains(data['format']))
        'format': data['format'],
      for (final key in [
        'line_count',
        'playable_count',
        'client_verified',
        'server_verified',
        'buffering',
        'has_duration',
        'has_video_size',
        'has_alternative',
        'has_position',
        'position_ms',
        'buffer_ahead_ms',
        'buffering_ms',
        'source_latency_ms',
      ])
        if (data[key] is num || data[key] is bool) key: data[key],
    });
  }

  Future<void> tick([int ms = 120]) async {
    if (now > 420000) throw StateError('deadline');
    if (Platform.isAndroid) {
      if (binding.lifecycleState != AppLifecycleState.resumed) {
        stage = 'background';
        throw StateError(stage);
      }
      usedBytes = await traffic() - initialBytes!;
      const limitMiB = int.fromEnvironment(
        'ZELUNA_LIVE_MAX_MIB',
        defaultValue: 320,
      );
      if (usedBytes! < 0 || usedBytes! > limitMiB.clamp(1, 320) * 1024 * 1024) {
        stage = 'traffic_limit';
        throw StateError(stage);
      }
    }
    await tester.pump(Duration(milliseconds: ms));
  }

  Future<void> until(
    String label,
    bool Function() ready, {
    int seconds = 6,
  }) async {
    stage = label;
    final end = now + seconds * 1000;
    while (!ready()) {
      if (now >= end) throw TimeoutException(label);
      await tick();
    }
  }

  Future<void> tap(String name, {int delay = 180}) async {
    final control = find.byTooltip(name).hitTestable();
    if (control.evaluate().isEmpty) {
      final rect = tester.getRect(find.byType(Video).first);
      if (Platform.isWindows) {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        try {
          await mouse.addPointer(location: rect.center);
          await mouse.moveTo(Offset(rect.center.dx, rect.bottom - 12));
          await tick(150);
        } finally {
          await mouse.removePointer();
        }
      } else {
        await tester.tapAt(rect.center);
        await tick(380);
      }
    }
    await until('control', () => control.evaluate().isNotEmpty);
    await tester.tap(control.first);
    await tick(delay);
  }

  Future<void> hop(int target, {bool rapid = false, int? seconds}) async {
    stage = rapid ? 'rapid' : 'switch';
    final previousSerial = serial();
    final count = rapid ? 2 : 1;
    final delta = target > requested ? 1 : -1;
    final firstTap = switches;
    for (var i = 0; i < count; i++) {
      await tap(delta > 0 ? '下一集' : '上一集', delay: 140);
      switches++;
    }
    report({'taps': switches - firstTap});
    await until(
      'tap_applied',
      () => requested == target && serial() >= previousSerial + count,
      seconds: 2,
    );
    await prove(target, seconds: seconds ?? (rapid ? 9 : 5));
  }

  bool current(int target) {
    final list = player.state.playlist;
    final index = list.index;
    final id = episode(target).id;
    return requested == target &&
        index >= 0 &&
        index < list.medias.length &&
        account.decodedEpisodes.lastOrNull == id &&
        account.lastSuccessful?.episodeId == id &&
        video.hasDecodedFrame &&
        video.events.isCurrent(
          currentOpenSerial: serial(),
          playerMediaUri: list.medias[index].uri,
        );
  }

  Future<Object> picture() async {
    final surface = video.surfaceController;
    if (surface is NativeAndroidSurfaceController) {
      expect(
        await surface
            .readFrame(serial: serial())
            .timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return surface.lastFrame!.frames;
    }
    // Read native pixels without spending seconds encoding HD JPEGs while
    // holding media-kit's command lock. Retain only a sparse in-memory digest.
    final frame = await player
        .screenshot(format: null)
        .timeout(const Duration(seconds: 4));
    if (frame == null || frame.length < 128) throw StateError('no_image');
    return sha256.convert([
      for (var i = 0; i < frame.length; i += 127) frame[i],
    ]);
  }

  Future<void> prove(int target, {required int seconds}) async {
    await until(
      'first_frame',
      () =>
          firstFrame != null &&
          serial() > opened &&
          account.decodedEpisodes.length > frameCount &&
          current(target) &&
          player.state.playing &&
          !player.state.buffering,
      seconds: 60,
    );
    opened = serial();
    frameCount = account.decodedEpisodes.length;
    stage = 'decode';
    expect(account.conflictingMedia, isFalse);
    expect(player.platform is NativePlayer, isTrue);
    expect(find.byType(Video), findsWidgets);
    expect(player.state.volume, 0);
    bufferingAt = null;
    stalls = bufferingMs = 0;
    sampling = true;
    // Raw screenshots take media-kit's command lock. On an HD phone a
    // capture can delay position notifications for over a second. Compare
    // clocks between captures, keeping the same sustained playback threshold.
    final initial = await picture();
    await tick(260);
    final start = now;
    final from = player.state.position.inMilliseconds;
    stage = 'sustained';
    while (now - start < seconds * 1000) {
      await tick(180);
      if (serial() != opened || !current(target)) throw StateError('ownership');
    }
    final progress = player.state.position.inMilliseconds - from;
    final sampleMs = now - start;
    final last = await picture();
    final changed = last != initial;
    sampling = false;
    report({
      'visit': frameCount,
      'serial': opened,
      'first_ms': firstFrame,
      'progress_ms': progress,
      'sample_ms': sampleMs,
      'picture_changed': changed,
      'stall_count': stalls,
      'stall_ms': bufferingMs + (bufferingAt == null ? 0 : now - bufferingAt!),
      'playing': player.state.playing,
      'buffering': player.state.buffering,
      'video_width': player.state.videoParams.w,
      'video_height': player.state.videoParams.h,
    });
    expect(
      current(target) &&
          serial() == opened &&
          player.state.playing &&
          !player.state.buffering,
      isTrue,
    );
    expect(progress, greaterThanOrEqualTo(seconds * 800));
    expect(changed, isTrue);
    expect(tester.takeException() == null, isTrue);
  }

  Future<void> changeRoute({bool preferMp4 = false}) async {
    final tab = find.textContaining(RegExp(r'^线路 \(\d+\)$')).hitTestable();
    await until('sidebar', () => tab.evaluate().isNotEmpty);
    await tester.tap(tab.first);
    await tick(250);
    final initial = account.lastSuccessful!;
    final tiles = find.byType(PlaybackLineTile);
    await until('sidebar_tiles', () => tiles.evaluate().isNotEmpty);
    final alternatives = find.byWidgetPredicate(
      (widget) =>
          widget is PlaybackLineTile &&
          !widget.selected &&
          !widget.runtimeFailed &&
          widget.onTap != null &&
          widget.line.episodeId == initial.episodeId &&
          widget.line.url != initial.url &&
          widget.line.clientResolver == null &&
          widget.line.diagnosticStatus !=
              PlaybackDiscoveryStatus.clientResolverRequired &&
          playbackLineCanStartImmediately(widget.line),
    );
    stage = 'available_alternative';
    final end = now + 20000;
    var scrolled = 0;
    while (alternatives.evaluate().isEmpty && now < end) {
      final rows = tester.widgetList<PlaybackLineTile>(tiles).toList();
      if (scrolled % 5 == 0) {
        report({
          'rows': rows.length,
          'clickable': rows.where((row) => row.onTap != null).length,
          'verified': rows.where((row) => row.line.clientVerified).length,
          'same_episode': rows
              .where((row) => row.line.episodeId == initial.episodeId)
              .length,
        });
      }
      if (rows.isNotEmpty) {
        final list = find.ancestor(
          of: tiles.first,
          matching: find.byType(ListView),
        );
        await tester.drag(list.first, const Offset(0, -245));
      }
      await tick(360);
      scrolled++;
    }
    final choices = tester.widgetList<PlaybackLineTile>(alternatives).toList();
    expect(choices.isNotEmpty, isTrue);
    final mp4 = choices
        .where((row) => row.line.format.toLowerCase() == 'mp4')
        .firstOrNull;
    final selected =
        (preferMp4 ? mp4 : null) ??
        choices.where((row) => row.line.clientVerified).firstOrNull ??
        choices.first;
    final route = find.byKey(ValueKey('route-tap-${selected.line.id}'));
    await tester.ensureVisible(route);
    await tick(200);
    expect(tester.widget<InkWell>(route).onTap, isNotNull);
    final oldSerial = serial();
    final prior = player.state.position.inMilliseconds;
    final start = now;
    final previousSwitches = autoSwitches;
    await tester.tap(route);
    var nextSample = start + 2000;
    await until('manual_resume', () {
      if (now >= nextSample) {
        final diagnostics = video.frameDiagnostics;
        report({
          'move_ms': now - start,
          'pos_ms': player.state.position.inMilliseconds,
          'buffer_ms': player.state.buffer.inMilliseconds,
          'prior_ms': prior,
          'buffering': player.state.buffering,
          'playing': player.state.playing,
          'decoded': video.hasDecodedFrame,
          'seek_pending': video.resumeSeek.isPending,
          'probe_count': diagnostics['frame_probe_count'],
          'probe_timeout': diagnostics['frame_probe'] == 'probe_timeout',
          'width': player.state.videoParams.w,
        });
        nextSample = now + 3000;
      }
      return serial() > oldSerial &&
          current(7) &&
          (account.lastSuccessful?.id == selected.line.id ||
              autoSwitches > previousSwitches) &&
          player.state.playing &&
          !player.state.buffering &&
          player.state.position.inMilliseconds >= prior + 300;
    }, seconds: 45);
    final resumed = player.state.position.inMilliseconds;
    final took = now - start;
    final before = await picture();
    final active = serial();
    final sampledAt = now;
    while (now - sampledAt < 3000) {
      await tick(150);
      expect(serial(), active);
    }
    final after = await picture();
    final progress = player.state.position.inMilliseconds - resumed;
    report({
      'manual_resume_ms': took,
      'manual_target': account.lastSuccessful?.id == selected.line.id,
      'resume_delta_ms': resumed - prior,
      'visible_alternatives': choices.length,
      'picture_changed': before != after,
      'progress_ms': progress,
      'serial': serial(),
    });
    expect((resumed - prior).abs(), lessThan(3500));
    expect(account.lastSuccessful?.id == selected.line.id, isTrue);
    expect(active, serial());
    expect(autoSwitches, previousSwitches);
    expect(before != after && progress >= 2300 && current(7), isTrue);
  }

  Future<void> pauseResume() async {
    await tap('暂停');
    await until('pause', () => !player.state.playing);
    await tick(260);
    final at = player.state.position;
    await tick(900);
    expect((player.state.position - at).inMilliseconds.abs(), lessThan(300));
    expect(player.state.playing, isFalse);
    await tap('播放');
    await until(
      'resume',
      () =>
          player.state.playing &&
          player.state.position > at + const Duration(milliseconds: 500),
    );
    expect(serial(), opened);
    report({'pause_resume': true});
  }
}
