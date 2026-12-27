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
import 'support/live_video_diagnostics.dart';
import 'support/review_frame_writer.dart';

part 'support/live_continuity.dart';

/// Opt in with --dart-define=ZELUNA_LIVE_SWITCH_QA=true. Android additionally
/// requires the .qa variant and the explicit launch extra --ez zelunaLiveQa true.
/// ZELUNA_LIVE_CASES accepts title/stable_id/first[/source] separated with
/// semicolons. Source is server (default), combined, or a one-based managed
/// subscription number. Only Windows supports multiple cases per run.
/// 'scenes' checks the opening and four later positions on one route. Inspect
/// the local frames to verify the actual title. Motion alone cannot prove it.
/// Set ZELUNA_LIVE_WATCH to 'end' or seconds for uninterrupted Windows
/// playback instead of taps. This can consume multiple gigabytes.
/// With 'end', ZELUNA_LIVE_AUTONEXT also verifies the automatic transition
/// from a full episode into the next 90 seconds without any taps or seeks.
/// 'tail' with AUTONEXT seeks to 98%, then checks the automatic switch.
/// It is a transition test and does not count as uninterrupted playback.
/// ZELUNA_LIVE_RETURN_ONLY runs the reverse and rapid sequence from first+2.
/// ZELUNA_LIVE_RAPID_ONLY runs two rapid pairs on a short budget.
/// ZELUNA_LIVE_BURST with RAPID_ONLY drives 20 real Windows taps and checks
/// the requested episode at every decode, including late callbacks.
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
  const burst = bool.fromEnvironment('ZELUNA_LIVE_BURST');
  const watch = String.fromEnvironment('ZELUNA_LIVE_WATCH');
  const autoNext = bool.fromEnvironment('ZELUNA_LIVE_AUTONEXT');
  const tail = watch == 'tail';
  const scenes = watch == 'scenes';
  if (scenes &&
      (!const bool.fromEnvironment('ZELUNA_LIVE_FRAMES') ||
          (Platform.environment['ZELUNA_QA_FRAME_DIR'] ?? '').isEmpty ||
          rapidOnly ||
          returnOnly ||
          const bool.fromEnvironment('ZELUNA_LIVE_ROUTE_ONLY') ||
          const bool.fromEnvironment('ZELUNA_LIVE_REPORT_AD'))) {
    throw ArgumentError('Use scene verification with a local frame directory');
  }
  if (tail && !autoNext) throw ArgumentError('Use tail with automatic next');
  if (autoNext && ((!tail && watch != 'end') || movie || !Platform.isWindows)) {
    throw ArgumentError('Automatic transition requires a full Windows episode');
  }
  if (watch.isNotEmpty &&
      (!Platform.isWindows ||
          (!tail &&
              !scenes &&
              watch != 'end' &&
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
  if (burst &&
      (!Platform.isWindows ||
          !rapidOnly ||
          movie ||
          returnOnly ||
          routeOnly ||
          reportAd ||
          manualOnly ||
          watch.isNotEmpty)) {
    throw ArgumentError('Use burst with rapid-only Windows episodes');
  }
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
      final account = run.account..observe = run.report;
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
          'catalog_year': int.tryParse(detail.subject.year, radix: 10),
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
        } else if (tail) {
          await run.fromTail(first);
        } else if (scenes) {
          await run.prove(first, seconds: 12);
          const editionMs = int.fromEnvironment('ZELUNA_LIVE_MATCH_MS');
          if (editionMs > 0) {
            bool matches() =>
                (run.player.state.duration.inMilliseconds - editionMs).abs() <=
                2;
            if (const bool.fromEnvironment('ZELUNA_QA_WRONG_WORK')) {
              expect(matches(), isFalse);
            }
            if (!matches()) await run.changeRoute(editionMs: editionMs);
            expect(matches(), isTrue);
            run.report({'matched_edition_ms': editionMs});
          }
          final originalOpen = run.serial();
          final length = run.player.state.duration.inMinutes;
          for (final percent in [if (length >= 75) 2 else 9, 17, 46, 79]) {
            await run.seekFromBar(first, percent);
            expect(run.serial(), originalOpen);
          }
          run.report({'scene_samples': 5, 'same_open': true});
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
        if (burst) {
          await run.rapidBurst(first);
        } else if (!run.longPlayback &&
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
        if (!run.longPlayback || scenes) {
          // Finish all requested taps before assessing continuity. An
          // eventual picture after a failed open isn't a smooth transition.
          run.stage = 'continuity';
          expect(
            [run.sampledStalls, run.failures, run.autoSwitches, run.errors],
            [0, 0, 0, 0],
          );
        }
        expect(account.unexpectedMirrors, 0);
        run.stage = 'evidence';
        await run._frames.finish();
        run.stage = 'finish';
        expect(tester.takeException() == null, isTrue);
        success = true;
      } catch (error, stack) {
        // Third party exceptions may contain media URLs or signed query strings.
        final location = RegExp(
          r'(production_episode_switching_test|live_continuity|live_switch_account|review_frame_writer|zeluna_backend_catalog_repository)\.dart:(\d+)',
        ).firstMatch(stack.toString());
        run.report({
          'bootstrap': account.loadStage,
          'error_kind': error is FormatException
              ? 'format'
              : error is StateError
              ? 'state'
              : error is TimeoutException
              ? 'timeout'
              : 'other',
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
          if (!success) {
            try {
              await run._frames.finish();
            } catch (_) {
              run.report({'frame_write_failed': true});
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
      'ad_kind': LocalRouteRanker.instance.adRisk(line).name,
      if (!path.contains('/api/v3/playlist/') &&
          uri.isScheme('https') &&
          !uri.host.contains(':') &&
          RegExp('[a-zA-Z]').hasMatch(uri.host))
        'host_hash': sha256
            .convert(utf8.encode(uri.host.toLowerCase()))
            .toString()
            .substring(0, 16),
      'managed_rule': account.ruleState.enabledIds.contains(line.providerId),
      if (line.animeMirror &&
          RegExp(
            r'^源[A-Za-z](?:-\d{1,3})?$',
          ).hasMatch(playbackLineProviderLabel(line)))
        'route_label': playbackLineProviderLabel(line),
      'domestic_cdn': LocalRouteRanker.domesticCdnFamily(line),
      'network_tier': LocalRouteRanker.instance.networkPriorityTierOf(line),
      'source_verified': line.serverVerified,
      'client_verified': line.clientVerified,
      'bitrate': line.bitrate,
      if (line.vodSeconds?.isFinite == true)
        'observed_length_ms': (line.vodSeconds! * 1000).round(),
      if (line.catalogRuntime.isNotEmpty)
        'expected_length_s': longCatalogRuntimeSeconds(line.catalogRuntime),
      'mp4_index_at_end':
          line.startupProfile == PlaybackStartupProfile.mp4TailMoov,
      'signed_query': uri.hasQuery,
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
        'opening_bytes',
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
      'unexpected_mirrors': account.unexpectedMirrors,
      'native_errors': errors,
    });
  }

  NativeVideoController controller(int Function() readSerial) {
    serial = readSerial;
    video = NativeVideoController(readOpenSerial: readSerial);
    final owner = video;
    var signals = 0;

    Future<void> readMode(int id, int attempt, int episode) async {
      final native = owner.player.platform;
      if (native is! NativePlayer) {
        return;
      }
      var mode = 'unknown';
      try {
        mode = liveAcceleration(
          await native
              .getProperty('hwdec-current')
              .timeout(const Duration(milliseconds: 150)),
        );
      } catch (_) {
        // The decoder can already be gone at END_FILE.
      }
      if (owner.isDisposed ||
          !identical(video, owner) ||
          readSerial() != attempt ||
          requested != episode) {
        return;
      }
      report({'video_signal': id, 'serial': attempt, 'acceleration': mode});
    }

    video.track(
      player.stream.log.listen((entry) {
        if (Platform.isWindows &&
            signals < 6 &&
            identical(video, owner) &&
            !owner.isDisposed) {
          final issue = liveVideoIssue(entry.prefix, entry.level, entry.text);
          if (issue != null) {
            final id = ++signals;
            final attempt = readSerial();
            final state = owner.player.state;
            report({
              'video_signal': id,
              'video_issue': issue,
              'fatal': entry.level == 'fatal',
              'serial': attempt,
              'decoded': owner.hasDecodedFrame,
              'width': state.videoParams.w,
              'height': state.videoParams.h,
              'position_ms': state.position.inMilliseconds,
              'buffer_ms': state.buffer.inMilliseconds,
              'buffering': state.buffering,
              'playing': state.playing,
            });
            unawaited(readMode(id, attempt, requested));
          }
        }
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

  // Optional Android QA only. Reuse foreground test ticks, never start a timer,
  // probe the texture, inspect a URL, or use this data for switching decisions.
  static const _traceOpen = bool.fromEnvironment('ZELUNA_QA_ANDROID_OPEN');
  Future<void> Function()? _sampleOpen;

  void _armOpenTrace(bool arm) {
    _sampleOpen = null;
    if (!arm || account.source != 'server') return;
    final owner = video;
    final native = owner.player.platform;
    if (native is! NativePlayer) return;
    final attempt = serial();
    final number = requested;
    final open = opens;
    final dispatch = now;
    var busy = false;
    var lastSlot = 0;
    (int, int)? previous;
    late final Future<void> Function() sample;
    bool current() =>
        identical(_sampleOpen, sample) &&
        !owner.isDisposed &&
        identical(video, owner) &&
        serial() == attempt &&
        opens == open &&
        requested == number &&
        firstFrame == null &&
        owner.awaitingFirstFrame &&
        binding.lifecycleState == AppLifecycleState.resumed &&
        owner.events
            .readStartupSnapshot(
              currentOpenSerial: attempt,
              playerState: owner.player.state,
              hasAlternative: false,
            )
            .matchesCurrentOpen;

    sample = () async {
      final age = now - dispatch;
      final slot = age < 1200 ? 0 : (age < 2700 ? 1 : 2);
      if (busy || slot <= lastSlot || age > 3200 || !current()) return;
      lastSlot = slot;
      busy = true;
      Object? cache;
      try {
        cache = jsonDecode(
          await native
              .getProperty('demuxer-cache-state')
              .timeout(const Duration(milliseconds: 240)),
        );
      } catch (_) {
        // An unavailable packet queue is unknown, never evidence of a stall.
      } finally {
        busy = false;
      }
      if (!current()) return;
      final queue = switch (cache) {
        {'total-bytes': int total && >= 0, 'fw-bytes': int ahead && >= 0} => (
          total,
          ahead,
        ),
        _ => null,
      };
      final before = previous;
      previous = queue;
      final state = owner.player.state;
      final percent = state.bufferingPercentage;
      final surface = owner.surfaceController;
      final frame = surface is NativeAndroidSurfaceController
          ? surface.lastFrame
          : null;
      report({
        'open_cache_sample': slot,
        'serial': attempt,
        'open_index': open,
        'open_age_ms': age,
        'sample_ms': now - dispatch - age,
        'queue_known': queue != null,
        if (queue != null) ...{
          'cache_nonempty': queue.$1 > 0,
          'queue_nonempty': queue.$2 > 0,
          if (before != null) ...{
            'cache_grew': queue.$1 > before.$1,
            'queue_grew': queue.$2 > before.$2,
          },
        },
        if (percent.isFinite && percent >= 0 && percent <= 100)
          'buffer_percent': percent.round(),
        'buffer_ms': state.buffer.inMilliseconds,
        'frame_probe_count': owner.frameDiagnostics['frame_probe_count'],
        if (frame != null && frame.openSerial == attempt)
          'sampled_image': frame.hasImage,
      });
    };
    _sampleOpen = sample;
  }

  void trace(String json) {
    final data = jsonDecode(json) as Map;
    final event = data['event'];
    if (!_events.contains(event)) return;
    if (_traceOpen &&
        Platform.isAndroid &&
        const {
          'play_requested',
          'line_open_requested',
          'player_open_dispatched',
          'native_startup_timeout',
          'auto_switch_started',
          'runtime_failure',
          'line_open_failed',
          'first_frame',
          'playback_failed',
        }.contains(event)) {
      _armOpenTrace(
        event == 'player_open_dispatched' &&
            data['player'] == 'native' &&
            data['server_verified'] == true,
      );
    }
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
      if (provider is String &&
          RegExp(r'^源[A-Za-z](?:-\d{1,3})?$').hasMatch(provider))
        'route_label': provider,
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
      if (_traceOpen) unawaited(_sampleOpen?.call());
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
    // mpv can echo the requested offset before the first frame of the
    // new segment and then move tens of seconds past it. Require the
    // clock to stay near the target through real, uninterrupted progress.
    int? near;
    var maximum = 0;
    await until('seek_from_bar', () {
      final position = player.state.position.inMilliseconds;
      final error = (position - destination).abs();
      if (serial() != before) throw StateError('seek_reopened');
      if (!current(target) ||
          player.state.buffering ||
          !player.state.playing ||
          video.resumeSeek.isPending ||
          error >= 2500) {
        near = null;
        return false;
      }
      near ??= position;
      if (error > maximum) maximum = error;
      return position - near! >= 300;
    }, seconds: 35);
    report({
      'seek_percent': percent,
      'seek_ms': now - start,
      'landing_error_ms': near! - destination,
      'settled_max_error_ms': maximum,
      'destination_ms': destination,
      'position_ms': player.state.position.inMilliseconds,
    });
    await sampleDecoded(
      target,
      seconds: 7,
      resumed: true,
      seekTarget: destination,
    );
    expect(serial(), before);
  }

  Future<void> rapidBurst(int first) async {
    stage = 'burst';
    final priorSerial = serial();
    final begin = now;
    final orders = <int>[
      for (var i = 0; i < 4; i++) ...[-1, -1, 1, 1],
      -1,
      1,
      -1,
      -1,
    ];
    var expected = first + 2;
    var stale = 0;
    account.observeDecoded = (id) {
      if (episode(requested).id != id) stale++;
    };
    try {
      for (final delta in orders) {
        expected += delta;
        await tap(delta > 0 ? '下一集' : '上一集', delay: 120);
        switches++;
        expect(requested, expected);
      }
      expect(expected, first);
      expect(serial() - priorSerial, greaterThanOrEqualTo(orders.length));
      report({'burst_taps': orders.length, 'burst_ms': now - begin});
      await prove(first, seconds: 12);
      report({'stale_decodes': stale});
      expect(stale, 0);
      expect(account.conflictingMedia, isFalse);
    } finally {
      account.observeDecoded = null;
    }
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

  // Opt-in, isolated Windows QA. Reuse the already-read native BGRA
  // buffer so that sampling needs no additional decoder lock or seeking.
  final _frames = ReviewFrameWriter();
  int _frameIndex = 0;
  void _saveTestPicture(Uint8List bytes, int width, int height, int stride) {
    final directory = Platform.environment['ZELUNA_QA_FRAME_DIR'];
    if (directory == null || directory.isEmpty || !Platform.isWindows) return;
    if (_frameIndex == 0) {
      report({
        'capture_width': width,
        'capture_height': height,
        'capture_stride': stride,
        'capture_bytes': bytes.length,
        'track_width': player.state.videoParams.w,
        'track_height': player.state.videoParams.h,
      });
    }
    final at = player.state.position.inMilliseconds;
    final id = ++_frameIndex;
    _frames.add(
      '$directory/c${caseNumber}_e${requested}_${id}_${at}ms.png',
      bytes,
      width,
      height,
      stride,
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
    final frame = await (player.platform as NativePlayer)
        .screenshotWithLayout()
        .timeout(const Duration(seconds: 4));
    if (frame == null || frame.bytes.length < 128) throw StateError('no_image');
    if (const bool.fromEnvironment('ZELUNA_LIVE_FRAMES')) {
      _saveTestPicture(frame.bytes, frame.width, frame.height, frame.stride);
    }
    // Padding bytes do not describe the picture and can vary on a frozen frame.
    return sha256.convert([
      for (var y = 0; y < frame.height; ++y)
        for (var x = 0; x < frame.width * 4; x += 4 * 71)
          for (var channel = 0; channel < 3; channel++)
            frame.bytes[y * frame.stride + x + channel],
    ]);
  }

  void checkEpisodeLength(int target) {
    final actual = player.state.duration.inMilliseconds / 1000;
    if (incompleteCatalogEpisode(episode(target).catalogRuntime, actual)) {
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
    int? seekTarget,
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
    if (seekTarget != null) {
      expect((from - seekTarget).abs(), lessThan(2500));
    }
    stage = 'sustained';
    while (now - start < seconds * 1000) {
      await tick(180);
      if (serial() != opened || !current(target)) throw StateError('ownership');
    }
    var last = await picture();
    // Opening slates and fades can last longer than a 3 s rapid-switch
    // sample. Keep checking ownership and motion for a full 12 s in that
    // case. A running clock alone must never count as a moving picture.
    final heldOpening = last == initial;
    if (heldOpening) report({'static_sample_ms': now - start});
    while (last == initial && now - start < 12000) {
      await tick(750);
      if (serial() != opened || !current(target)) throw StateError('ownership');
      last = await picture();
    }
    final progress = player.state.position.inMilliseconds - from;
    final sampleMs = now - start;
    final changed = last != initial;
    sampling = false;
    sampledStalls += stalls;
    report({
      if (resumed) 'resumed_visit': frameCount else 'visit': frameCount,
      'serial': opened,
      if (!resumed) 'first_ms': firstFrame,
      'progress_ms': progress,
      'sample_ms': sampleMs,
      'started_at_ms': from,
      'saved_s': account.library.snapshot.history.firstOrNull
          ?.checkpointFor(episode(target))
          ?.position,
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
    if (seekTarget != null) {
      expect((progress - sampleMs).abs(), lessThan(1500));
    }
    expect(progress, greaterThanOrEqualTo(seconds * 800));
    if (heldOpening) expect(progress, greaterThanOrEqualTo(sampleMs * 0.8));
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
    int? editionMs,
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
          (editionMs == null ||
              ((widget.line.vodSeconds ?? 0) * 1000 - editionMs).abs() <= 2) &&
          (!requireAd || LocalRouteRanker.instance.hasAdRisk(widget.line)) &&
          widget.line.clientResolver == null &&
          widget.line.diagnosticStatus !=
              PlaybackDiscoveryStatus.clientResolverRequired &&
          playbackLineCanStartImmediately(widget.line),
    );
    stage = 'available_alternative';
    final end = now + 20000;
    var scrolled = 0;
    double drag = -245;
    Future<PlaybackLineTile> visibleChoice() async {
      while (now < end) {
        final choices = tester
            .widgetList<PlaybackLineTile>(alternatives)
            .toList();
        if (choices.isNotEmpty) {
          final lowerRisk = choices
              .where(
                (row) => !LocalRouteRanker.instance.avoidForAutoplay(row.line),
              )
              .toList();
          final pool = lowerRisk.isNotEmpty ? lowerRisk : choices;
          final mp4 = pool
              .where((row) => row.line.format.toLowerCase() == 'mp4')
              .firstOrNull;
          final choice =
              (preferMp4 ? mp4 : null) ??
              pool.where((row) => row.line.clientVerified).firstOrNull ??
              pool.first;
          final key = ValueKey('route-tap-${choice.line.id}');
          final route = find.byKey(key);
          if (route.evaluate().length == 1) {
            await tester.ensureVisible(route);
            await tick(200);
            // A probe can replace/reorder a row while it is scrolling.
            // Reacquire the eligible tile before tapping, within the same budget.
            final fresh = tester
                .widgetList<PlaybackLineTile>(alternatives)
                .where(
                  (row) =>
                      row.line.id == choice.line.id &&
                      row.line.url == choice.line.url,
                )
                .firstOrNull;
            if (fresh != null && route.hitTestable().evaluate().length == 1) {
              return fresh;
            }
          }
        }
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
          final position = Scrollable.of(tester.element(tiles.first)).position;
          if (position.extentAfter < 1) {
            drag = 245;
          } else if (position.extentBefore < 1) {
            drag = -245;
          }
          final list = find.ancestor(
            of: tiles.first,
            matching: find.byType(ListView),
          );
          await tester.drag(list.first, Offset(0, drag));
        }
        await tick(360);
        scrolled++;
      }
      throw StateError('no_visible_alternative');
    }

    final selected = await visibleChoice();
    final visibleAlternatives = alternatives.evaluate().length;
    final checkMismatch =
        editionMs != null && const bool.fromEnvironment('ZELUNA_QA_WRONG_WORK');
    if (checkMismatch) {
      final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
      expect(
        selected.line.reviewedHls?.conflictsWith(
          page.request.subject.identityKey,
        ),
        isTrue,
      );
    }
    bool choseTarget() {
      if (!checkMismatch) return account.lastSuccessful?.id == selected.line.id;
      // A verified misfiling must never replace the last successful provider.
      // Check the actual selection and media clock separately from memory.
      return account.lastSuccessful?.id == initial.id &&
          (player.state.duration.inMilliseconds - editionMs).abs() <= 2 &&
          tester
              .widgetList<PlaybackLineTile>(tiles)
              .any(
                (row) =>
                    row.selected &&
                    row.line.id == selected.line.id &&
                    row.line.url == selected.line.url,
              );
    }

    final route = find.byKey(ValueKey('route-tap-${selected.line.id}'));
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
          (choseTarget() || autoSwitches > previousSwitches) &&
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
      'manual_target': choseTarget(),
      if (checkMismatch)
        'retained_previous': account.lastSuccessful?.id == initial.id,
      'resume_delta_ms': resumed - prior,
      'visible_alternatives': visibleAlternatives,
      'picture_changed': before != after,
      'progress_ms': progress,
      'serial': serial(),
    });
    expect((resumed - prior).abs(), lessThan(3500));
    expect(choseTarget(), isTrue);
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
