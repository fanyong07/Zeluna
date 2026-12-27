// Build this entrypoint in an isolated Windows copy only. Stock and
// physical-NIC controls share this observer. The application entrypoint and
// network policy remain untouched in the stock control.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/app/desktop_window.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/video/native_video_compatibility.dart';
import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:media_kit/media_kit.dart';

import 'support/live_switch_account.dart';

Future<void> main() async {
  if (!kReleaseMode ||
      !Platform.isWindows ||
      !const bool.fromEnvironment('ZELUNA_NETWORK_OBSERVER')) {
    exit(64);
  }
  const built = String.fromEnvironment('ZELUNA_QA_INPUT');
  if (built.length != 64 || Platform.environment['ZELUNA_QA_INPUT'] != built) {
    exit(67);
  }
  WidgetsFlutterBinding.ensureInitialized();
  final fields = (Platform.environment['ZELUNA_NETWORK_CASE'] ?? '').split('/');
  if (fields.length != 4 ||
      fields.first.isEmpty ||
      !RegExp(r'^(bangumi|tmdb:tv|tmdb:movie):[0-9]+$').hasMatch(fields[1]) ||
      !RegExp(r'^[1-9][0-9]{0,3}$').hasMatch(fields[2]) ||
      !const {'combined', 'server', '1', '2'}.contains(fields.last)) {
    exit(65);
  }
  final root = Directory.systemTemp;
  if (!File('${root.path}/.zeluna-observer').existsSync()) exit(66);
  final evidence = File('${root.path}/playback.ndjson')
    ..createSync(exclusive: true);
  final clock = Stopwatch()..start();
  void emit(String event, Map<String, Object?> data) {
    evidence.writeAsStringSync(
      '${jsonEncode({'event': event, 'ms': clock.elapsedMilliseconds, ...data})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  var errors = 0;
  FlutterError.onError = (_) {
    errors++;
  };
  final abort = Timer(const Duration(minutes: 3), () => exit(124));
  final account = LiveSwitchAccount(
    query: fields.first,
    catalogId: fields[1],
    source: fields.last,
  );
  final container = ProviderContainer(
    overrides: [animeControllerProvider.overrideWith(() => account)],
  );
  var phase = 'init';
  var success = false;
  try {
    emit('init', {
      'release': kReleaseMode,
      'watch_version': 2,
      'inputs': built,
      'selection': sha256.convert(utf8.encode(fields.join('/'))).toString(),
    });
    MediaKit.ensureInitialized();
    await NativeVideoCompatibility.instance.initialize();
    await initializeDesktopWindow();
    Hive.init('${root.path}/hive');
    phase = 'catalog';
    await container
        .read(animeControllerProvider.future)
        .timeout(const Duration(seconds: 45));
    final detail = account.detailBundle;
    // Loading a player can fetch a backdrop before the first frame.
    // This playback-only observer has no artwork traffic budget.
    final metadata = detail.subject.toJson()
      ..['coverUrl'] = null
      ..['bannerUrl'] = null;
    final subject = AnimeSubject.fromJson({
      ...metadata,
      'stableKey': detail.subject.stableKey,
    });
    if (detail.subject.searchAliases.isNotEmpty ||
        jsonEncode(subject.toJson()) != jsonEncode(metadata)) {
      throw StateError('Playback metadata changed');
    }
    final ep = detail.episodes.singleWhere(
      (e) => e.number == int.parse(fields[2]),
    );
    emit('catalog', {
      'episode': ep.number,
      'rules': account.ruleState.enabledIds.length,
    });
    final owner = Completer<NativeVideoController>();
    late int Function() serial;
    final playing = Stopwatch()..start();
    final decoded = Completer<int>();
    account.observeDecoded = (id) {
      if (id == ep.id && !decoded.isCompleted) {
        decoded.complete(playing.elapsedMilliseconds);
      }
    };
    final inventory = <Map<String, Object?>>[];
    account.observe = (row) {
      if (row['target'] == ep.number &&
          row.containsKey('inventory') &&
          inventory.length < 8) {
        inventory.add({
          for (final k in [
            'inventory',
            'animation',
            'family_rows',
            'mirror_count',
            'lookup_ms',
          ])
            k: row[k],
        });
      }
    };
    phase = 'startup';
    runApp(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: PlayerPage(
            request: PlaySessionRequest(
              subject: subject,
              episodes: detail.episodes,
              episode: ep,
            ),
            nativeVideoControllerFactory: (read) {
              serial = read;
              final controller = NativeVideoController(readOpenSerial: read);
              owner.complete(controller);
              return controller;
            },
          ),
        ),
      ),
    );
    final video = await owner.future.timeout(const Duration(seconds: 15));
    final player = video.player;
    final first = await decoded.future.timeout(const Duration(seconds: 75));
    final opened = serial();
    final prior = player.state.position;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final line = account.lastSuccessful;
    final label = line == null ? '' : playbackLineProviderLabel(line);
    final uri = Uri.tryParse(line?.url ?? '');
    if (line == null ||
        line.episodeId != ep.id ||
        !video.hasDecodedFrame ||
        player.state.volume != 0) {
      throw StateError('Wrong playback ownership');
    }
    emit('first', {
      'first_ms': first,
      'opens': opened,
      'height': player.state.videoParams.h,
      'duration_ms': player.state.duration.inMilliseconds,
      'animation_route': line.animeMirror,
      if (line.animeMirror &&
          RegExp(r'^源[A-Za-z](?:-\d{1,3})?$').hasMatch(label))
        'label': label,
      'community': account.ruleState.enabledIds.contains(line.providerId),
      'server_playlist': uri?.path.startsWith('/api/v3/playlist/') == true,
      'format': const {'mp4', 'hls', 'dash'}.contains(line.format.toLowerCase())
          ? line.format.toLowerCase()
          : 'other',
      'inventory': inventory,
    });
    phase = 'decode';
    int? litSample;
    int pictures = 0;
    int changes = 0;
    Digest? previous;
    Future<void> samplePicture() async {
      final image = await (player.platform as NativePlayer)
          .screenshotWithLayout()
          .timeout(const Duration(seconds: 6));
      if (image == null || image.width < 16 || image.height < 16) {
        throw StateError('no frame');
      }
      final sampledAt = playing.elapsedMilliseconds;
      final pixels = [
        for (int y = 0; y < image.height; y += 7)
          for (int x = 0; x < image.width; x += 13)
            for (int c = 0; c < 3; c++)
              image.bytes[y * image.stride + x * 4 + c],
      ];
      // Upper bound on a non-dark sample. Titles and credits also qualify.
      // Never save the pixels, addresses, or even the digest to the receipt.
      if (litSample == null &&
          pixels.where((v) => v >= 32).length * 100 >= pixels.length) {
        litSample = sampledAt;
      }
      final digest = sha256.convert(pixels);
      if (previous != null && digest != previous) changes++;
      previous = digest;
      pictures++;
    }

    await samplePicture();
    final start = player.state.position;
    var stalls = Duration.zero;
    final sample = Stopwatch()..start();
    var last = 0;
    var lastProgress = 0;
    var position = start;
    var maxTick = 0;
    var maxFrozen = 0;
    const samples = [750, 2000, 5000, 10000, 15000];
    while (player.state.position - start < const Duration(seconds: 20) &&
        sample.elapsed < const Duration(seconds: 50)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (serial() != opened || video.isDisposed || account.conflictingMedia) {
        throw StateError('lost ownership');
      }
      final now = sample.elapsedMilliseconds;
      if (now - last > maxTick) maxTick = now - last;
      if (player.state.buffering) stalls += Duration(milliseconds: now - last);
      last = now;
      if (now - lastProgress > maxFrozen) maxFrozen = now - lastProgress;
      if (player.state.position > position) {
        position = player.state.position;
        lastProgress = now;
      }
      if (pictures <= samples.length && now >= samples[pictures - 1]) {
        await samplePicture();
      }
    }
    await samplePicture();
    final changed = changes > 0;
    final state = player.state;
    final progress = state.position - start;
    final saved = account.library.snapshot.history.firstOrNull
        ?.checkpointFor(ep)
        ?.position;
    success =
        changed &&
        progress >= const Duration(seconds: 20) &&
        state.position > prior &&
        state.playing &&
        !state.buffering &&
        serial() == opened &&
        account.unexpectedMirrors == 0 &&
        errors == 0 &&
        account.decodedEpisodes.length == 1 &&
        account.decodedEpisodes.single == ep.id;
    emit('complete', {
      'passed': success,
      'picture_changed': changed,
      'wall_ms': sample.elapsedMilliseconds,
      'progress_ms': progress.inMilliseconds,
      'stall_ms': stalls.inMilliseconds,
      'framework_errors': errors,
      'media_kib': video.frameDiagnostics['media_kib'],
      'saved_progress': saved != null && saved > 0,
      'saved_s': saved,
      'picture_samples': pictures,
      'picture_changes': changes,
      'lit_sample_ms': litSample,
      'max_tick_ms': maxTick,
      'max_frozen_ms': maxFrozen,
      'unexpected_mirrors': account.unexpectedMirrors,
    });
  } catch (error) {
    emit('failed', {
      'stage': phase,
      'timeout': error is TimeoutException,
      'framework_errors': errors,
    });
  } finally {
    runApp(const SizedBox.shrink());
    await Future<void>.delayed(const Duration(milliseconds: 350));
    container.dispose();
    await Hive.close();
    abort.cancel();
    exit(success ? 0 : 1);
  }
}
