import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/video/native_video_compatibility.dart';
import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

// Run with flutter test --no-pub -d windows --reporter expanded
//   --dart-define=ZELUNA_MIRROR_NATIVE_QA=true
//   integration_test/anime_public_mirror_native_test.dart
// Use ZELUNA_MIRROR_SWITCH_QA=true instead for one ordered 3–4 route plan.
// It opens a single player, seeks to 35%, then resumes on each new provider.
// The loopback service supplies one real backend row per case. No account,
// playback history, media URL, request header or decoded image goes in a report.
const _base = 'http://127.0.0.1:18765';
const _tick = Duration(milliseconds: 100);
final _safeId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
const _approved = {(554779, 1), (400602, 1), (400602, 3)};

void main() {
  const enabled = bool.fromEnvironment('ZELUNA_MIRROR_NATIVE_QA');
  const switching = bool.fromEnvironment('ZELUNA_MIRROR_SWITCH_QA');
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    switching
        ? 'Windows public anime mirrors switch on one native player'
        : 'Windows public anime mirrors decode on their own native player',
    (tester) async {
      final List<dynamic> cases;
      try {
        final plan = await _control().timeout(const Duration(seconds: 10));
        cases = jsonDecode(plan)['cases'] as List;
        if (cases.isEmpty) throw const FormatException();
      } catch (_) {
        fail('mirror_plan_invalid_or_unavailable');
      }
      final session = switching ? _SwitchSession.fromPlan(cases) : null;
      MediaKit.ensureInitialized();
      await NativeVideoCompatibility.instance.initialize();
      await initializeDesktopWindow();
      final seen = <String>{};
      var failed = 0;
      for (final (index, item) in cases.indexed) {
        final row = item is Map<String, dynamic> ? item : <String, dynamic>{};
        final id = row['id'];
        final valid = id is String && _safeId.hasMatch(id) && seen.add(id);
        final run = _MirrorRun(
          tester,
          valid ? id : 'invalid_$index',
          index + 1,
          session,
        );
        if (valid) {
          await run.execute(row);
        } else {
          run.result['error'] = 'invalid_or_duplicate_id';
        }
        if (run.result['ok'] != true) failed++;
        final body = jsonEncode(run.result);
        debugPrintSynchronously('ZELUNA_MIRROR_RESULT $body');
        try {
          await _control(body).timeout(const Duration(seconds: 2));
        } catch (_) {
          // Console output is authoritative even if the collector went away.
        }
      }
      expect(failed, 0, reason: 'One or more mirror cases failed');
    },
    skip: (!enabled && !switching) || !Platform.isWindows,
    timeout: const Timeout(Duration(hours: 2)),
  );
}

Future<String> _control([String? body]) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final request = body == null
        ? await client.getUrl(Uri.parse('$_base/qa/plan'))
        : await client.postUrl(Uri.parse('$_base/qa/result'));
    request.followRedirects = false;
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(body));
    }
    final response = await request.close();
    if (response.statusCode ~/ 100 != 2) throw const _Failure('qa_http');
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 256 * 1024) {
        throw const _Failure('qa_size');
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  } finally {
    client.close(force: true);
  }
}

class _Failure implements Exception {
  const _Failure(this.code);
  final String code;
}

class _SwitchSession {
  _SwitchSession.fromPlan(List<dynamic> cases) : count = cases.length {
    if (count < 3 || count > 4) fail('switch_plan_length');
    final ids = <String>{};
    final providers = <String>{};
    final episodes = <(int, int)>{};
    for (final item in cases) {
      if (item is! Map<String, dynamic>) fail('switch_plan_row');
      final id = item['id'];
      final subject = item['subject'];
      final episode = item['episode'];
      final provider = item['providerId'];
      if (id is! String ||
          !_safeId.hasMatch(id) ||
          !ids.add(id) ||
          provider is! String ||
          provider.trim().isEmpty ||
          !providers.add(provider.trim().toLowerCase()) ||
          subject is! int ||
          episode is! int ||
          !_approved.contains((subject, episode))) {
        fail('switch_plan_identity');
      }
      episodes.add((subject, episode));
    }
    if (episodes.length != 1) fail('switch_plan_episode_changed');
  }

  final int count;
  NativeVideoController? video;
  int currentSerial = 0;
  bool failed = false;
}

class _MirrorRun {
  _MirrorRun(this.tester, this.id, this.serial, this.session);
  final WidgetTester tester;
  final String id;
  final int serial;
  final _SwitchSession? session;
  late final result = <String, Object?>{
    'id': id,
    if (session != null) 'serial': serial,
    'ok': false,
    'error': null,
    'firstFrameMs': null,
    'advancedMs': 0,
    'frameChanges': 0,
    'seekOk': null,
  };
  var _stage = 'plan';
  var _active = true;
  NativeVideoController? _controller;
  final _cancel = RulePlaybackCancellationToken();

  Future<void> execute(Map<String, dynamic> row) async {
    final backend = ZelunaBackendPlaybackRepository(
      baseUrl: '$_base/$id',
      service: NetworkServiceKind.selfHostedPlaybackBackend,
      allowInsecureSelfHosted: true,
      requestTimeout: const Duration(seconds: 45),
    );
    final resolver = RulePlaybackResolver(timeout: const Duration(seconds: 20));
    try {
      final subjectId = row['subject'] as int;
      final number = row['episode'] as int;
      final seconds = row['seconds'] as int? ?? 12;
      final seek = session == null
          ? row['seek'] as bool? ?? false
          : serial == 1;
      final percent = session == null ? row['seekPercent'] as int? ?? 35 : 35;
      if (!_approved.contains((subjectId, number)) ||
          seconds < 3 ||
          seconds > 1800 ||
          (seek && (percent < 10 || percent > 80))) {
        throw const _Failure('invalid_plan_case');
      }
      if (seek || session != null) result['seekOk'] = false;
      final label = row['label'];
      if (label is String && _safeId.hasMatch(label)) result['label'] = label;
      result['subject'] = subjectId;
      result['episode'] = number;
      if (session?.failed == true) {
        throw const _Failure('switch_predecessor_failed');
      }
      final frieren = subjectId == 400602;
      final subject = AnimeSubject(
        id: subjectId,
        title:
            row['title'] as String? ??
            (frieren ? '葬送的芙莉莲' : 'Bangumi $subjectId'),
        originalTitle:
            row['originalTitle'] as String? ?? (frieren ? '葬送のフリーレン' : ''),
        date: row['year']?.toString() ?? (frieren ? '2023-09-29' : null),
        animation: true,
        platform: 'TV',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        language: '',
        region: '',
        status: '',
        categories: const [],
        tags: const [],
        totalEpisodes: frieren ? 28 : number,
      );
      final episode = AnimeEpisode(
        id: subjectId * 1000 + number,
        subjectId: subjectId,
        number: number,
        title: '第$number集',
        airdate: null,
        duration: '',
        description: '',
      );
      _stage = 'lookup';
      final lines = await backend
          .linesForEpisode(subject, episode, cancellationToken: _cancel)
          .timeout(const Duration(seconds: 50));
      if (lines.length != 1) {
        throw _Failure(lines.isEmpty ? 'no_route' : 'ambiguous_route');
      }
      final line = lines.single;
      if (line.episodeId != episode.id ||
          line.isLive ||
          (row['providerId'] != null && line.providerId != row['providerId'])) {
        throw const _Failure('route_mismatch');
      }
      _stage = 'probe';
      final probe = Stopwatch()..start();
      final verified = await resolver
          .verifyPlaybackLine(
            line: line,
            enrichMetadata: false,
            forceRefresh: true,
            cancellationToken: _cancel,
          )
          .timeout(const Duration(seconds: 25));
      result['probeMs'] = probe.elapsedMilliseconds;
      if (verified.id != line.id ||
          verified.episodeId != episode.id ||
          verified.providerId != line.providerId ||
          verified.isLive) {
        throw const _Failure('probe_identity_changed');
      }
      if (!verified.clientVerified ||
          !verified.available ||
          verified.url == null) {
        throw const _Failure('media_not_verified');
      }
      await _play(verified, resolver, seconds, seek ? percent : null);
    } on _Failure catch (failure) {
      result['error'] = failure.code;
    } on TimeoutException {
      result['error'] = '${_stage}_timeout';
    } catch (_) {
      result['error'] = '${_stage}_failed';
    } finally {
      _active = false;
      _cancel.cancel();
      backend.dispose();
      resolver.resetExecutionScope();
      if (session != null && tester.takeException() != null) {
        result['error'] ??= 'widget_failed';
      }
      final controller = _controller ?? session?.video;
      final release =
          session == null ||
          serial == session!.count ||
          result['error'] != null;
      if (controller != null && release) {
        session?.currentSerial = -1;
        session?.video = null;
        try {
          await tester.pumpWidget(const SizedBox.shrink());
        } catch (_) {
          result['error'] ??= 'detach_failed';
        }
        try {
          await controller.dispose().timeout(const Duration(seconds: 8));
        } catch (_) {
          result['error'] ??= 'dispose_failed';
        }
      }
      if (tester.takeException() != null) result['error'] ??= 'widget_failed';
      result['ok'] = result['error'] == null;
      if (result['ok'] == false) session?.failed = true;
    }
  }

  Future<void> _play(
    PlaybackLine line,
    RulePlaybackResolver resolver,
    int seconds,
    int? seekPercent,
  ) async {
    _stage = 'initialize';
    final shared = session;
    final old = shared?.video;
    final video = _controller =
        old ??
        NativeVideoController(
          readOpenSerial: () =>
              shared?.currentSerial ?? (_active ? serial : -1),
        );
    final player = video.player;
    var resume = Duration.zero;
    final switching = Stopwatch();
    if (old == null) {
      if (shared != null && serial != 1) {
        throw const _Failure('controller_lost');
      }
      shared?.video = video;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Video(
              controller: video.surfaceController,
              controls: NoVideoControls,
            ),
          ),
        ),
      );
    } else {
      _stage = 'switch';
      // Probe the destination first. Take the live, outgoing clock immediately
      // before retiring its open, including progress during the network probe.
      if (shared!.currentSerial != serial - 1) {
        throw const _Failure('switch_sequence');
      }
      _checkOwnership(video, expectedSerial: serial - 1);
      final outgoing = player.state;
      if (!outgoing.playing ||
          outgoing.buffering ||
          outgoing.position <= Duration.zero ||
          video.resumeSeek.isPending) {
        throw const _Failure('switch_previous_not_ready');
      }
      resume = outgoing.position;
      result['seekTargetMs'] = resume.inMilliseconds;
      switching.start();
      video.cancelFirstFrameWatchdog();
      video.resumeSeek.cancel();
      video.events.invalidate();
      await video.stopForSwitch().timeout(const Duration(seconds: 8));
    }
    shared?.currentSerial = serial;
    await player.setVolume(0).timeout(const Duration(seconds: 5));
    if (player.platform is! NativePlayer) {
      throw const _Failure('no_native_player');
    }
    var previous = Duration.zero;
    video.track(
      player.stream.position.listen((position) {
        if (!_active) return;
        if (shared != null &&
            !video.events.isCurrent(
              currentOpenSerial: serial,
              playerMediaUri: NativeMediaEventGuard.currentUri(player.state),
            )) {
          return;
        }
        video.resumeSeek.handleProgress(position);
        video.handlePlaybackProgress(
          previousPosition: previous,
          currentPosition: position,
        );
        previous = position;
      }),
    );
    var timedOut = false;
    _stage = 'open';
    final clock = Stopwatch()..start();
    video.startFirstFrameWatchdog(
      isCurrent: () => _active,
      resumePosition: resume,
      readSnapshot: () => video.events.readStartupSnapshot(
        currentOpenSerial: serial,
        playerState: player.state,
        hasAlternative: false,
        decodedFrame: video.hasDecodedFrame,
        receivingMedia: video.receivingMedia,
      ),
      onTimeout: (_) => timedOut = true,
      onFirstFrame: (_) => result['firstFrameMs'] ??= clock.elapsedMilliseconds,
    );
    final opened = await video
        .openRequest(
          NativePlaybackRequest(
            url: line.url!,
            headers: line.headers,
            format: line.format,
            publicHttpOnly: line.publicHttpOnly,
            adaptiveVod: line.adaptive,
            serverVerified:
                line.serverVerified || line.sourceInventoryId.isNotEmpty,
            verifiedVod: resolver.vodForNativeOpen(line),
            resumePosition: resume,
          ),
          serial: serial,
          isCurrent: () => _active,
          canPlay: () => _active,
          onDispatched: () {},
        )
        .timeout(const Duration(seconds: 30));
    if (!opened) throw const _Failure('open_rejected');
    _stage = 'first_frame';
    while (!video.hasDecodedFrame || result['firstFrameMs'] == null) {
      if (timedOut || clock.elapsed.inSeconds >= 35) {
        throw const _Failure('first_frame_timeout');
      }
      await tester.pump(_tick);
    }
    if (resume > Duration.zero) {
      _stage = 'resume';
      await _verifyLanding(video, resume.inMilliseconds, switching);
      _stage = 'resume_sustain';
      await _sample(video, seconds, afterSeek: true);
      result['advancedMs'] = result['seekAdvancedMs'];
      result['frameChanges'] = result['seekFrameChanges'];
      result['seekOk'] = true;
      return;
    }
    _stage = 'sustain';
    await _sample(video, seconds, afterSeek: false);
    if (seekPercent != null) {
      _stage = 'seek';
      final duration = player.state.duration.inMilliseconds;
      final target = duration * seekPercent ~/ 100;
      if (target <= 0 || duration - target < 9000) {
        throw const _Failure('seek_duration_unknown_or_short');
      }
      result['seekTargetMs'] = target;
      final timer = Stopwatch()..start();
      await video
          .seekTo(
            Duration(milliseconds: target),
            segmented: const {
              'hls',
              'm3u8',
            }.contains(line.format.toLowerCase()),
            userScrub: true,
          )
          .timeout(const Duration(seconds: 8));
      await _verifyLanding(video, target, timer);
      _stage = 'seek_sustain';
      await _sample(video, 7, afterSeek: true);
      result['seekOk'] = true;
    }
  }

  Future<void> _verifyLanding(
    NativeVideoController video,
    int target,
    Stopwatch timer,
  ) async {
    final player = video.player;
    int? near;
    while (true) {
      await tester.pump(_tick);
      _checkOwnership(video);
      if (timer.elapsed.inSeconds >= 35) throw const _Failure('seek_timeout');
      final state = player.state;
      final ms = state.position.inMilliseconds;
      if (!state.playing ||
          state.buffering ||
          video.resumeSeek.isPending ||
          (ms - target).abs() >= 2500) {
        near = null;
        continue;
      }
      near ??= ms;
      if (ms - near >= 300) break;
    }
    result['seekMs'] = timer.elapsedMilliseconds;
    result['seekErrorMs'] = near - target;
  }

  void _checkOwnership(NativeVideoController video, {int? expectedSerial}) {
    final state = video.player.state;
    final expected = expectedSerial ?? serial;
    if (!_active ||
        (session != null && session!.currentSerial != expected) ||
        !video.hasDecodedFrame ||
        !video.events.isCurrent(
          currentOpenSerial: expected,
          playerMediaUri: NativeMediaEventGuard.currentUri(state),
        )) {
      throw const _Failure('native_open_changed');
    }
    if (state.volume != 0) throw const _Failure('not_muted');
    if (state.completed) throw const _Failure('early_end');
  }

  Future<void> _sample(
    NativeVideoController video,
    int seconds, {
    required bool afterSeek,
  }) async {
    final player = video.player;
    final native = player.platform as NativePlayer;
    final start = player.state.position.inMilliseconds;
    final timer = Stopwatch()..start();
    Digest? previous;
    var changes = 0;
    var nextSample = 0;
    final length = seconds * 1000;
    while (true) {
      _checkOwnership(video);
      final elapsed = timer.elapsedMilliseconds;
      if (elapsed >= nextSample || elapsed >= length) {
        final frame = await native.screenshotWithLayout().timeout(
          const Duration(seconds: 4),
        );
        if (frame == null || frame.bytes.length < 128) {
          throw const _Failure('no_decoded_image');
        }
        // Only compare sampled BGR pixels. Skip alpha and stride padding.
        final digest = sha256.convert([
          for (var y = 0; y < frame.height; y += 4)
            for (var x = 0; x < frame.width * 4; x += 4 * 37)
              for (var c = 0; c < 3; c++) frame.bytes[y * frame.stride + x + c],
        ]);
        if (previous != null && digest != previous) changes++;
        previous = digest;
        result['width'] = frame.width;
        result['height'] = frame.height;
        result['durationMs'] = player.state.duration.inMilliseconds;
        result[afterSeek ? 'seekFrameChanges' : 'frameChanges'] = changes;
        nextSample = elapsed + 2000;
      }
      final advanced = player.state.position.inMilliseconds - start;
      result[afterSeek ? 'seekAdvancedMs' : 'advancedMs'] = advanced;
      if (elapsed >= length) {
        _checkOwnership(video);
        if (!player.state.playing ||
            player.state.buffering ||
            advanced < length * 0.79 ||
            (advanced - timer.elapsedMilliseconds).abs() >
                (afterSeek ? 1500 : 2500)) {
          throw _Failure('${_stage}_clock');
        }
        if (changes == 0) throw _Failure('${_stage}_static');
        return;
      }
      await tester.pump(_tick);
    }
  }
}
