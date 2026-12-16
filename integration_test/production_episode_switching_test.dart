import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/catalog_short_clip.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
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
import 'package:window_manager/window_manager.dart';

import 'support/live_switch_account.dart';

part 'support/live_continuity.dart';

/// Opt in with --dart-define=ZELUNA_LIVE_SWITCH_QA=true. Android additionally
/// requires the .qa variant and the explicit launch extra --ez zelunaLiveQa true.
/// ZELUNA_LIVE_CASES accepts title/stable_id/first[/source] separated with
/// semicolons. Source is server (default), combined, or a one-based managed
/// subscription number. Only Windows supports multiple cases per run.
/// Set ZELUNA_LIVE_WATCH to 'end' or seconds for uninterrupted Windows
/// playback instead of taps. This can consume multiple gigabytes.
/// With 'end', ZELUNA_LIVE_AUTONEXT also verifies the automatic transition
/// from a full episode into the next 90 seconds without any taps or seeks.
/// ZELUNA_LIVE_RETURN_ONLY runs the reverse and rapid sequence from first+2.
/// ZELUNA_LIVE_RAPID_ONLY runs two rapid pairs on a short budget.
/// ZELUNA_LIVE_CHANGE_ROUTE adds a manual desktop route change and resume.
/// ZELUNA_LIVE_REPORT_AD tests local feedback on a public Windows source.
/// ZELUNA_LIVE_SELECT_AD first opens a flagged alternate if needed.
/// ZELUNA_LIVE_ROUTE_ONLY isolates a desktop route change, favoring MP4 when available.
/// ZELUNA_LIVE_SEEK_PERCENT taps the real seek bar before a desktop route
/// change (10..80). It cannot be used to shorten a continuous viewing run.
/// Real network traffic. Never run as a CI fixture or against a user's profile.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('ZELUNA_LIVE_SWITCH_QA');
  const input = String.fromEnvironment(
    'ZELUNA_LIVE_CASES',
    defaultValue: '迷宫饭/bangumi:395378/3',
  );
  final cases = input.split(';');
  if (Platform.isAndroid && cases.length != 1) {
    throw ArgumentError('Choose one mobile case per traffic budget');
  }
  for (final (index, entry) in cases.indexed) {
    final fields = entry.split('/');
    if ((fields.length != 3 && fields.length != 4) ||
        fields.first.trim().isEmpty ||
        (fields.length == 4 &&
            !RegExp(r'^(?:server|combined|[1-9]\d?)$').hasMatch(fields.last)) ||
        !RegExp(r'^(?:bangumi|tmdb:(?:tv|movie)):\d+$').hasMatch(fields[1])) {
      throw ArgumentError('Invalid public catalog test case');
    }
    _registerCase(
      binding,
      enabled,
      index + 1,
      fields.first,
      fields[1],
      int.parse(fields[2]),
      fields.length == 4 ? fields.last : 'server',
    );
  }
}

void _registerCase(
  IntegrationTestWidgetsFlutterBinding binding,
  bool enabled,
  int caseNumber,
  String query,
  String catalogId,
  int first,
  String source,
) {
  final movie = catalogId.startsWith('tmdb:movie:');
  const returnOnly = bool.fromEnvironment('ZELUNA_LIVE_RETURN_ONLY');
  const rapidOnly = bool.fromEnvironment('ZELUNA_LIVE_RAPID_ONLY');
  const watch = String.fromEnvironment('ZELUNA_LIVE_WATCH');
  const autoNext = bool.fromEnvironment('ZELUNA_LIVE_AUTONEXT');
  if (autoNext && (watch != 'end' || movie || !Platform.isWindows)) {
    throw ArgumentError('Automatic transition requires a full Windows episode');
  }
  if (watch.isNotEmpty &&
      (!Platform.isWindows ||
          (watch != 'end' &&
              ((int.tryParse(watch) ?? 0) < 60 || int.parse(watch) > 10800)))) {
    throw ArgumentError('Long playback requires Windows and a valid duration');
  }
  final routeOnly =
      Platform.isWindows &&
      const bool.fromEnvironment('ZELUNA_LIVE_ROUTE_ONLY');
  final reportAd =
      Platform.isWindows && const bool.fromEnvironment('ZELUNA_LIVE_REPORT_AD');
  final manualOnly =
      Platform.isWindows &&
      const bool.fromEnvironment('ZELUNA_LIVE_MANUAL_ONLY');
  if (manualOnly &&
      (routeOnly || reportAd || returnOnly || rapidOnly || watch.isNotEmpty)) {
    throw ArgumentError('Use the manual-only check on its own');
  }
  const seekPercent = int.fromEnvironment('ZELUNA_LIVE_SEEK_PERCENT');
  if (seekPercent != 0 &&
      (seekPercent < 10 ||
          seekPercent > 80 ||
          watch.isNotEmpty ||
          !(routeOnly || reportAd))) {
    throw ArgumentError('Midpoint seek requires a desktop route test');
  }
  if (enabled) {
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  }
  testWidgets(
    'public playback case $caseNumber',
    (tester) async {
      final run = _LiveRun(
        tester,
        binding,
        caseNumber,
        LiveSwitchAccount(
          query: query,
          catalogId: catalogId,
          source: source,
          autoNext: autoNext,
        ),
      );
      run.longPlayback = watch.isNotEmpty;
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
      final previousErrorHandler = FlutterError.onError;
      try {
        if (previousErrorHandler != null) {
          FlutterError.onError = (details) {
            run.recordFrameworkError(details);
            previousErrorHandler(details);
          };
        }
        LocalRouteRanker.instance.resetForTesting();
        await run.enter();
        MediaKit.ensureInitialized();
        await NativeVideoCompatibility.instance.initialize();
        await initializeDesktopWindow();
        temporary = await Directory.systemTemp.createTemp('zeluna-live-');
        Hive.init('${temporary.path}/hive');
        run.stage = 'catalog';
        await container
            .read(animeControllerProvider.future)
            .timeout(const Duration(seconds: 35));
        final detail = account.detailBundle;
        run.episodes = detail.episodes;
        run.report({
          'catalog_episodes': detail.episodes.length,
          'source': source,
          'supplied': account.supplied,
          'enabled': account.ruleState.enabledIds.length,
        });
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: ThemeData.dark(),
              home: PlayerPage(
                request: PlaySessionRequest(
                  subject: detail.subject,
                  episodes: detail.episodes,
                  resumePosition: manualOnly
                      ? const Duration(minutes: 2)
                      : null,
                  episode: run.episode(
                    !movie && (returnOnly || rapidOnly) ? first + 2 : first,
                  ),
                ),
                nativeVideoControllerFactory: run.controller,
              ),
            ),
          ),
        );
        // Let real warmup run on the first episode. Later hops exercise cold
        // switches and cached previous results without forcing a particular route.
        if (manualOnly) {
          await run.verifyManualChoice(first);
        } else if (run.longPlayback) {
          if (autoNext) run.episode(first + 1);
          await run.watchThrough(first, seconds: int.tryParse(watch));
          if (autoNext) await run.verifyAutoNext(first);
        } else if (reportAd) {
          await run.prove(first, seconds: 16);
          if (const bool.fromEnvironment('ZELUNA_LIVE_SELECT_AD') &&
              !LocalRouteRanker.instance.hasAdRisk(account.lastSuccessful!)) {
            await run.changeRoute(requireAd: true);
            await run.sampleDecoded(first, seconds: 6, resumed: true);
          }
          if (seekPercent > 0) await run.seekFromBar(first, seekPercent);
          await run.reportAndChange();
        } else if (routeOnly) {
          await run.prove(first, seconds: 8);
          if (seekPercent > 0) await run.seekFromBar(first, seekPercent);
          await run.changeRoute(preferMp4: true);
          await run.sampleDecoded(first, seconds: 15, resumed: true);
        } else if (!movie && (rapidOnly || returnOnly)) {
          await run.prove(first + 2, seconds: rapidOnly ? 3 : 4);
        } else {
          await run.prove(first, seconds: movie ? 30 : 19);
          await run.pauseResume();
          if (Platform.isWindows &&
              const bool.fromEnvironment('ZELUNA_LIVE_CHANGE_ROUTE')) {
            await run.changeRoute();
          }
          if (!movie) {
            await run.hop(first + 1);
            await run.hop(first + 2);
          }
        }
        if (!run.longPlayback &&
            !routeOnly &&
            !reportAd &&
            !movie &&
            !manualOnly) {
          if (rapidOnly) {
            await run.hop(first, rapid: true, seconds: 3);
          } else {
            await run.hop(first + 1);
            await run.hop(first);
          }
          await run.hop(first + 2, rapid: true);
        }
        if (!run.longPlayback && Platform.isWindows) {
          // Finish all requested taps before assessing continuity. An
          // eventual picture after a failed open isn't a smooth transition.
          run.stage = 'continuity';
          expect(
            [run.sampledStalls, run.failures, run.autoSwitches, run.errors],
            [0, 0, 0, 0],
          );
        }
        run.stage = 'finish';
        expect(tester.takeException() == null, isTrue);
        success = true;
      } catch (error, stack) {
        // Third party exceptions may contain media URLs or signed query strings.
        final location = RegExp(
          r'(production_episode_switching_test|live_continuity)\.dart:(\d+)',
        ).firstMatch(stack.toString());
        run.report({
          'failure_file': location?.group(1),
          'failure_line': int.tryParse(location?.group(2) ?? ''),
          'timeout': error is TimeoutException,
          'flutter_error': tester.takeException() != null,
        });
        fail('Live episode switch failed at ${run.stage}');
      } finally {
        try {
          if (temporary != null) {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 600));
          }
        } finally {
          FlutterError.onError = previousErrorHandler;
          container.dispose();
          LocalRouteRanker.instance.resetForTesting();
          debugPrint = original;
          if (temporary != null) {
            await Hive.close();
            if (await temporary.exists()) {
              await temporary.delete(recursive: true);
            }
          }
          await run.finish(success);
        }
      }
    },
    skip: !enabled || !(Platform.isAndroid || Platform.isWindows),
    timeout: watch.isEmpty
        ? const Timeout(Duration(minutes: 8))
        : const Timeout(Duration(minutes: 200)),
  );
}

class _LiveRun {
  _LiveRun(this.tester, this.binding, this.caseNumber, this.account);

  static const _traffic = MethodChannel('app.anime.anime/network-status');
  static const _events = {
    'backup_rechecked',
    'backup_ready',
    'play_requested',
    'line_lookup_completed',
    'line_open_requested',
    'player_open_dispatched',
    'line_open_failed',
    'line_probe_failed',
    'line_rejected',
    'native_startup_timeout',
    'native_error_observed',
    'native_error_recovered',
    'premature_media_end',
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
  final int caseNumber;
  final LiveSwitchAccount account;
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
  int sampledStalls = 0;
  int errors = 0;
  int nativeLogs = 0;
  bool longPlayback = false;
  int opens = 0;
  int failures = 0;
  int? firstFrame;
  final _providers = <Object>{};
  final _hosts = <String>{};
  Map<String, Object?> routeInfo() {
    final line = account.lastSuccessful;
    final uri = Uri.tryParse(line?.url ?? '');
    if (line == null || uri == null || uri.host.isEmpty) return {};
    _hosts.add(uri.host);
    final path = uri.path.toLowerCase();
    final diagnostics = video.frameDiagnostics;
    return {
      'host_slot': _hosts.toList().indexOf(uri.host) + 1,
      'managed_rule': account.ruleState.enabledIds.contains(line.providerId),
      'hls':
          path.endsWith('.m3u8') ||
          path.contains('/api/v3/playlist/') ||
          const {'hls', 'm3u8'}.contains(line.format.toLowerCase()),
      'mp4': path.endsWith('.mp4') || line.format.toLowerCase() == 'mp4',
      'adaptive': line.adaptive,
      'public_only': line.publicHttpOnly,
      'server_playlist': path.contains('/api/v3/playlist/'),
      'ad_risk': LocalRouteRanker.instance.hasAdRisk(line),
      for (final key in const [
        'segments_served',
        'segments_prepared',
        'media_kib',
        'first_segment_range',
        'segment_retries',
        'segment_recoveries',
        'resumed_ranges',
        'verified_breaks',
        'reused_manifests',
        'reused_mp4_index',
        'manifest_reconnects',
        'repeated_root_served',
        'delayed_audio_start',
        'temporary_video_clock',
      ])
        key: diagnostics[key],
    };
  }

  int? bufferingAt;
  int bufferingMs = 0;
  int stalls = 0;
  int? lastTerminalSignal;
  int? lastTerminalAt;
  int? lastTerminalPosition;
  int? completionAt;
  int? completionPosition;
  ({int serial, int opens, Map<String, Object?> route})? completedOpen;
  bool sampling = false;
  int get now => clock.elapsedMilliseconds;
  Player get player => video.player;
  AnimeEpisode episode(int n) => episodes.singleWhere((ep) => ep.number == n);

  void report(Map<String, Object?> values) {
    debugPrint(
      'LIVE_SWITCH ${jsonEncode({'case': caseNumber, 'ms': now, 'episode': requested, ...values, if (usedBytes != null) 'traffic_kib': usedBytes! ~/ 1024})}',
    );
  }

  // takeException consumes the original error. Keep a small, source-only
  // location for diagnosis without logging messages, device paths or URLs.
  void recordFrameworkError(FlutterErrorDetails details) {
    final frames = RegExp(
      r'package:(anime|media_kit(?:_video)?|flutter)/[\w/]+\.dart:\d+',
    ).allMatches(details.stack?.toString() ?? '').map((m) => m[0]!);
    report({
      'framework_error': switch (details.exception) {
        FlutterError() => 'framework',
        AssertionError() => 'assertion',
        StateError() => 'state',
        SocketException() => 'socket',
        HttpException() => 'http',
        TimeoutException() => 'timeout',
        _ => 'other',
      },
      'stage': stage,
      'site': frames.firstOrNull,
      'app_site': frames
          .where((s) => s.startsWith('package:anime/'))
          .firstOrNull,
    });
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
      'runtime_failures': failures,
      'sampled_stalls': sampledStalls,
      'native_errors': errors,
    });
  }

  NativeVideoController controller(int Function() readSerial) {
    serial = readSerial;
    video = NativeVideoController(readOpenSerial: readSerial);
    video.track(
      player.stream.log.listen((entry) {
        if (entry.level != 'error' || nativeLogs++ >= 20) return;
        const allowed = {'file', 'ffmpeg', 'vd', 'ad', 'cplayer', 'stream'};
        report({
          'native_log': allowed.contains(entry.prefix) ? entry.prefix : 'other',
          'category': _errorCategory(entry.text),
        });
      }),
    );
    video.track(
      player.stream.error.listen((error) {
        errors++;
        if (errors > 20) return;
        final state = player.state;
        report({
          'native_error': _errorCategory(error),
          'position_ms': state.position.inMilliseconds,
          'buffer_ms': state.buffer.inMilliseconds,
          'buffering': state.buffering,
          'playing': state.playing,
          'completed': state.completed,
          'serial': serial(),
        });
      }),
    );
    video.track(
      player.stream.completed.listen((completed) {
        if (!sampling || !completed) return;
        completionAt = now;
        completionPosition = player.state.position.inMilliseconds;
        if (account.autoNext) {
          // PlayerPage can dispatch the next open before the next test tick.
          completedOpen = (serial: serial(), opens: opens, route: routeInfo());
        }
      }),
    );
    video.track(
      player.stream.buffering.listen((isBuffering) {
        if (!sampling) return;
        if (isBuffering && bufferingAt == null) {
          bufferingAt = now;
          stalls++;
          lastTerminalAt = null;
          lastTerminalPosition = player.state.position.inMilliseconds;
        } else if (!isBuffering && bufferingAt != null) {
          final delta = now - bufferingAt!;
          bufferingMs += delta;
          if (delta < 100 &&
              lastTerminalPosition == player.state.position.inMilliseconds) {
            lastTerminalSignal = delta;
            lastTerminalAt = now;
          }
          bufferingAt = null;
        }
      }),
    );
    return video;
  }

  // Never include mpv messages, URLs or header values in device reports.
  static String _errorCategory(String text) {
    final lower = text.toLowerCase();
    for (final term in const [
      'timeout',
      'timed out',
      '403',
      '404',
      '429',
      'tls',
      'certificate',
      'tcp',
      'failed to resolve',
      'connection',
      'read error',
      'end of file',
      'http',
      'audio',
      'decoder',
      'video',
      'demux',
      'seek',
      'format',
    ]) {
      if (lower.contains(term)) return term.replaceAll(' ', '_');
    }
    return 'other';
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
    if (event == 'line_open_requested') {
      opens++;
      firstFrame = null;
    }
    if (event == 'runtime_failure') failures++;
    if (event == 'first_frame') firstFrame ??= now - started;
    final provider = data['provider'];
    if (provider != null) _providers.add(provider);
    report({
      'event': event,
      'elapsed': now - started,
      if (provider != null) 'route': _providers.toList().indexOf(provider) + 1,
      if (event == 'media_request_failed') ...{
        if (const {
          'http',
          'timeout',
          'tls',
          'connection',
          'policy',
          'manifest',
          'unknown',
        }.contains(data['reason_code']))
          'reason_code': data['reason_code'],
        if (const {'media', 'manifest'}.contains(data['resource_type']))
          'resource_type': data['resource_type'],
        if (data['http_status'] is int) 'http_status': data['http_status'],
        if (data['segment_blocked'] == true) 'segment_blocked': true,
        if (data['media_failures'] is int)
          'media_failures': data['media_failures'],
      },
      if (const {
        'hls',
        'm3u8',
        'mp4',
        'dash',
        'mkv',
      }.contains(data['format']?.toString().toLowerCase()))
        'format': data['format'].toString().toLowerCase(),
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
        'video_advanced',
        'position_ms',
        'buffer_ahead_ms',
        'buffering_ms',
        'source_latency_ms',
      ])
        if (data[key] is num || data[key] is bool) key: data[key],
    });
  }

  Future<void> tick([int ms = 120]) async {
    if (now > (longPlayback ? 11880000 : 420000)) {
      throw StateError('deadline');
    }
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

  Future<void> showControls(Finder control) async {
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
  }

  Future<void> tap(String name, {int delay = 180}) async {
    final control = find.byTooltip(name).hitTestable();
    await showControls(control);
    await tester.tap(control.first);
    await tick(delay);
  }

  Future<void> seekFromBar(int target, int percent) async {
    final track = find.byKey(const ValueKey('playerSeekTrack')).hitTestable();
    await showControls(track);
    final area = tester.getRect(track);
    final destination = player.state.duration.inMilliseconds * percent ~/ 100;
    final before = serial();
    final start = now;
    await tester.tapAt(
      Offset(area.left + area.width * percent / 100, area.center.dy),
    );
    await until(
      'seek_from_bar',
      () =>
          current(target) &&
          !player.state.buffering &&
          player.state.playing &&
          (player.state.position.inMilliseconds - destination).abs() < 2500,
      seconds: 35,
    );
    report({
      'seek_percent': percent,
      'seek_ms': now - start,
      'destination_ms': destination,
      'position_ms': player.state.position.inMilliseconds,
    });
    await sampleDecoded(target, seconds: 7, resumed: true);
    expect(serial(), before);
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

  void checkEpisodeLength(int target) {
    final actual = player.state.duration.inMilliseconds / 1000;
    if (incompleteCatalogEpisode(episode(target).duration, actual)) {
      stage = 'episode_length';
      report({'duration_mismatch': true, 'duration_s': actual.round()});
      throw StateError('incomplete_episode');
    }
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
    await sampleDecoded(target, seconds: seconds);
  }

  Future<void> sampleDecoded(
    int target, {
    required int seconds,
    bool resumed = false,
  }) async {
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
    sampledStalls += stalls;
    report({
      if (resumed) 'resumed_visit': frameCount else 'visit': frameCount,
      'serial': opened,
      if (!resumed) 'first_ms': firstFrame,
      'progress_ms': progress,
      'sample_ms': sampleMs,
      'buffer_ahead_ms':
          (player.state.buffer - player.state.position).inMilliseconds,
      'picture_changed': changed,
      'stall_count': stalls,
      'stall_ms': bufferingMs + (bufferingAt == null ? 0 : now - bufferingAt!),
      'playing': player.state.playing,
      'buffering': player.state.buffering,
      'video_width': player.state.videoParams.w,
      'video_height': player.state.videoParams.h,
      'duration_s': player.state.duration.inSeconds,
      ...routeInfo(),
    });
    checkEpisodeLength(target);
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

  // A group can have only rejected mirrors left. The viewer must see the
  // reason, retain a usable choice and resume there only after an actual tap.
  Future<void> verifyManualChoice(int target) async {
    final hint = find.textContaining('已跳过可能含广告的线路。');
    await until(
      'manual_hint',
      () => hint.evaluate().isNotEmpty || firstFrame != null,
      seconds: 90,
    );
    expect(hint, findsWidgets);
    await tick(2500);
    final tab = find.textContaining(RegExp(r'^线路 \(\d+\)$')).hitTestable();
    await until('sidebar', () => tab.evaluate().isNotEmpty);
    await tester.tap(tab.first);
    await tick(250);
    final choices = find.byWidgetPredicate(
      (w) =>
          w is PlaybackLineTile &&
          !w.selected &&
          !w.runtimeFailed &&
          w.onTap != null &&
          w.line.episodeId == episode(target).id &&
          LocalRouteRanker.instance.manualOnly(w.line),
    );
    await until('manual_row', () => choices.evaluate().isNotEmpty);
    final selected = tester.widget<PlaybackLineTile>(choices.first).line;
    final row = find.byKey(ValueKey('route-tap-${selected.id}'));
    await tester.ensureVisible(row);
    await tick(200);
    expect(row.hitTestable(), findsOneWidget);
    expect(player.state.playing, isFalse);
    expect(firstFrame, isNull);
    expect(account.decodedEpisodes, isEmpty);
    report({'manual_hint': true, 'prior_decoded': 0, 'prior_opens': opens});
    started = now;
    await tester.tap(row);
    await until(
      'manual_start',
      () =>
          firstFrame != null &&
          current(target) &&
          player.state.playing &&
          !player.state.buffering &&
          player.state.position.inSeconds >= 119,
      seconds: 55,
    );
    final resumed = player.state.position.inMilliseconds;
    report({'manual_start_ms': now - started, 'manual_position_ms': resumed});
    expect(resumed, inInclusiveRange(119000, 124000));
    expect(account.lastSuccessful?.id == selected.id, isTrue);
    await sampleDecoded(target, seconds: 15);
  }

  Future<void> reportAndChange() async {
    final initial = account.lastSuccessful!;
    final target = requested;
    final ranker = LocalRouteRanker.instance;
    final tab = find.textContaining(RegExp(r'^线路 \(\d+\)$')).hitTestable();
    await until('sidebar', () => tab.evaluate().isNotEmpty);
    await tester.tap(tab.first);
    await tick(250);
    final button = find.byKey(ValueKey('report-ad-${initial.id}'));
    final list = find.ancestor(
      of: find.byType(PlaybackLineTile).first,
      matching: find.byType(ListView),
    );
    stage = 'report_button';
    if (button.evaluate().isEmpty && list.evaluate().isNotEmpty) {
      await tester.drag(list.first, const Offset(0, 3000));
      await tick(350);
    }
    for (var i = 0; i < 20 && button.evaluate().isEmpty; i++) {
      await tester.drag(list.first, const Offset(0, -300));
      await tick(200);
    }
    await tester.ensureVisible(button);
    await tick(250);
    expect(button.hitTestable(), findsOneWidget);
    expect(ranker.isAdDemoted(initial), isFalse);
    final old = serial();
    final before = player.state.position.inMilliseconds;
    final start = now;
    final switches = autoSwitches;
    await tester.tap(button);
    await tick(200);
    expect(ranker.isAdDemoted(initial), isTrue);
    await until(
      'ad_resume',
      () =>
          serial() > old &&
          current(target) &&
          account.lastSuccessful!.id != initial.id &&
          !ranker.hasAdRisk(account.lastSuccessful!) &&
          player.state.position.inMilliseconds >= before + 250 &&
          player.state.playing &&
          !player.state.buffering,
      seconds: 45,
    );
    final delta = player.state.position.inMilliseconds - before;
    report({
      'ad_resume_ms': now - start,
      'resume_delta_ms': delta,
      'media_changed': account.lastSuccessful?.url != initial.url,
      ...routeInfo(),
    });
    expect(delta.abs(), lessThan(3500));
    expect(account.lastSuccessful?.url != initial.url, isTrue);
    // A route change keeps the same episode and recommendation impression.
    // Check the current serial, decoded pixels and clock without requiring
    // a duplicate episode-level first-frame callback.
    await sampleDecoded(target, seconds: 12, resumed: true);
    expect(autoSwitches, switches);
  }

  Future<void> changeRoute({
    bool preferMp4 = false,
    bool requireAd = false,
  }) async {
    final target = requested;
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
          (!requireAd || LocalRouteRanker.instance.hasAdRisk(widget.line)) &&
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
    final lowerRisk = choices
        .where((row) => !LocalRouteRanker.instance.avoidForAutoplay(row.line))
        .toList();
    final pool = lowerRisk.isNotEmpty ? lowerRisk : choices;
    final mp4 = pool
        .where((row) => row.line.format.toLowerCase() == 'mp4')
        .firstOrNull;
    final selected =
        (preferMp4 ? mp4 : null) ??
        pool.where((row) => row.line.clientVerified).firstOrNull ??
        pool.first;
    final route = find.byKey(ValueKey('route-tap-${selected.line.id}'));
    await tester.ensureVisible(route);
    await tick(200);
    expect(tester.widget<InkWell>(route).onTap, isNotNull);
    expect(route.hitTestable(), findsOneWidget);
    final currentTile = tester.widget<PlaybackLineTile>(
      find.ancestor(of: route, matching: tiles),
    );
    expect(currentTile.line.url == selected.line.url, isTrue);
    expect(playbackLineCanStartImmediately(currentTile.line), isTrue);
    expect(currentTile.selected || currentTile.runtimeFailed, isFalse);
    final oldSerial = serial();
    final prior = player.state.position.inMilliseconds;
    final start = now;
    final previousSwitches = autoSwitches;
    report({
      'manual_requested': true,
      'manual_client_verified': selected.line.clientVerified,
      'manual_hls': const {
        'hls',
        'm3u8',
      }.contains(selected.line.format.toLowerCase()),
      'manual_latency_ms': selected.line.latency?.inMilliseconds,
      'manual_same_provider': selected.line.providerId == initial.providerId,
    });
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
          current(target) &&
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
    expect(before != after && progress >= 2300 && current(target), isTrue);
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
