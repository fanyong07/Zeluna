import 'dart:async';
import 'dart:convert';

import 'package:media_kit/media_kit.dart';
import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('one direct request only starts a prepared public Android VOD', () {
    String options({
      bool ready = true,
      bool adaptive = true,
      bool live = false,
      bool public = true,
      bool private = false,
      String format = 'HLS',
      int resume = 0,
    }) => NativePlaybackRequest(
      url: 'https://video.example.test/episode.m3u8',
      headers: const {},
      format: format,
      publicHttpOnly: public,
      adaptiveVod: adaptive,
      isLive: live,
      resumePosition: Duration(seconds: resume),
      privateLibraryOrigin: private ? Uri.https('video.example.test') : null,
    ).streamOptions(publicWorker: false, preparedHls: ready);

    expect(options(), contains('http_multiple=0,rw_timeout=8000000'));
    for (final stream in [
      options(ready: false),
      options(adaptive: false),
      options(live: true),
      options(public: false),
      options(private: true),
      options(resume: 8),
      options(format: 'mp4'),
    ]) {
      expect(stream, NativePlaybackRequest.directStreamOptions);
    }
  });

  test('only public adaptive HLS lets the worker own segment read-ahead', () {
    NativePlaybackRequest request({
      String format = 'HLS',
      bool adaptive = true,
      bool library = false,
    }) => NativePlaybackRequest(
      url: 'https://media.example.test/show.m3u8',
      headers: const {},
      format: format,
      publicHttpOnly: false,
      adaptiveVod: adaptive,
      privateLibraryOrigin: library ? Uri.https('media.example.test') : null,
    );
    final direct = request().streamOptions(publicWorker: false);
    expect(direct, contains('http_multiple=1,rw_timeout=8000000'));
    expect(request(library: true).streamOptions(publicWorker: true), direct);
    for (final other in [request(adaptive: false), request(format: 'mp4')]) {
      expect(
        other.streamOptions(publicWorker: true),
        contains('http_multiple=1,rw_timeout=24000000'),
      );
    }
    expect(
      request().streamOptions(publicWorker: true),
      contains('http_multiple=0,rw_timeout=24000000'),
    );
  });

  testWidgets(
    'a resume filling the target segment is not a frozen video clock',
    (tester) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      // Observed during a public HLS switch. The clock echoed the requested
      // position while the decoder was still reading the previous keyframe.
      var buffer = Duration.zero;
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => NativePlaybackStartupSnapshot(
          playing: true,
          position: const Duration(milliseconds: 312280),
          buffer: buffer,
          buffering: false,
          receivingMedia: true,
          hasAlternative: true,
          hasVerifiedAlternative: true,
          hasVideoMetadata: true,
        ),
        onTimeout: events.add,
      );
      await tester.pump(const Duration(seconds: 10));
      buffer = const Duration(milliseconds: 310406);
      await tester.pump(const Duration(seconds: 3));
      expect(events, isEmpty);
      buffer = const Duration(milliseconds: 310806);
      await tester.pump(const Duration(seconds: 1));
      expect(events, isEmpty);
      await tester.pump(const Duration(seconds: 3));
      expect(events.single.phase, NativeStartupTimeoutPhase.soft);
    },
  );

  for (final receiving in [false, true]) {
    testWidgets(
      'a resume waits once for a demanded segment (receiving: $receiving)',
      (tester) async {
        final watchdog = NativeFirstFrameWatchdog();
        addTearDown(watchdog.dispose);
        final events = <NativeStartupTimeoutEvent>[];
        watchdog.start(
          isCurrent: () => true,
          readSnapshot: () => NativePlaybackStartupSnapshot(
            playing: true,
            position: const Duration(milliseconds: 125263),
            buffer: Duration.zero,
            buffering: false,
            receivingMedia: receiving,
            hasAlternative: true,
            hasVerifiedAlternative: true,
            hasVideoMetadata: true,
          ),
          onTimeout: events.add,
        );
        await tester.pump(const Duration(seconds: 10));
        expect(events.length, receiving ? 0 : 1);
        await tester.pump(const Duration(seconds: 3));
        expect(events.single.phase, NativeStartupTimeoutPhase.soft);
      },
    );
  }
  testWidgets(
    'a late media identity starts its own stalled-buffer observation window',
    (tester) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      final media = Media('https://media.test/episode.mp4');
      final guard = NativeMediaEventGuard()
        ..beginOpen(openSerial: 2, mediaUri: media.uri);
      final state = PlayerState().copyWith(
        playlist: Playlist([media]),
        playing: true,
        buffering: true,
      );
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => guard.readStartupSnapshot(
          currentOpenSerial: 2,
          playerState: state,
          hasAlternative: true,
          hasVerifiedAlternative: true,
        ),
        onTimeout: events.add,
      );
      await tester.pump(const Duration(seconds: 10));
      expect(events, isEmpty);
      guard.finishOpen(openSerial: 2);
      await tester.pump(const Duration(seconds: 1));
      expect(events, isEmpty, reason: 'No samples for this media yet');
      await tester.pump(const Duration(seconds: 3));
      expect(events.single.phase, NativeStartupTimeoutPhase.soft);
    },
  );

  for (final initial in [Duration.zero, const Duration(seconds: 2)]) {
    testWidgets('frozen startup buffer $initial yields to a verified backup', (
      tester,
    ) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      var buffer = initial;
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => NativePlaybackStartupSnapshot(
          playing: true,
          position: Duration.zero,
          buffering: true,
          buffer: buffer,
          hasAlternative: true,
          hasVerifiedAlternative: true,
          hasVideoMetadata: true,
        ),
        onTimeout: events.add,
      );
      await tester.pump(const Duration(seconds: 7));
      expect(
        events,
        isEmpty,
        reason: 'A single buffering sample proves nothing',
      );
      if (initial > Duration.zero) {
        for (var i = 0; i < 4; i++) {
          buffer += const Duration(seconds: 1);
          await tester.pump(const Duration(seconds: 1));
          expect(events, isEmpty, reason: 'Still downloading');
        }
      }
      await tester.pump(const Duration(seconds: 2));
      expect(events, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      expect(events.single.phase, NativeStartupTimeoutPhase.soft);
      await tester.pump(const Duration(seconds: 30));
      expect(events, hasLength(1));
    });
  }

  testWidgets('unverified backup cannot interrupt an idle buffering startup', (
    tester,
  ) async {
    final watchdog = NativeFirstFrameWatchdog();
    addTearDown(watchdog.dispose);
    final events = <NativeStartupTimeoutEvent>[];
    watchdog.start(
      isCurrent: () => true,
      readSnapshot: () => const NativePlaybackStartupSnapshot(
        playing: true,
        position: Duration.zero,
        buffering: true,
        buffer: Duration.zero,
        hasAlternative: true,
      ),
      onTimeout: events.add,
    );
    await tester.pump(const Duration(seconds: 24));
    expect(events, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(events.single.phase, NativeStartupTimeoutPhase.hard);
  });

  for (final mode in [
    'silent',
    'echo',
    'resume',
    'payload',
    'buffer',
    'metadata',
    'clock',
    'unverified',
    'different cut',
    'suspended',
    'retired',
    'paused',
  ]) {
    testWidgets('empty automatic recovery checks its own open twice: $mode', (
      tester,
    ) async {
      final watch = NativeFirstFrameWatchdog();
      addTearDown(watch.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      const point = Duration(seconds: 604);
      bool lateCheck = false;
      watch.start(
        isCurrent: () => true,
        recoveryTarget: mode == 'resume' ? null : point,
        canSwitchSlow: () => !lateCheck || mode != 'different cut',
        readSnapshot: () => NativePlaybackStartupSnapshot(
          matchesCurrentOpen: !lateCheck || mode != 'retired',
          playing: !lateCheck || mode != 'paused',
          position: mode == 'echo' || (lateCheck && mode == 'clock')
              ? point
              : Duration.zero,
          buffer: lateCheck && mode == 'buffer'
              ? const Duration(milliseconds: 60)
              : Duration.zero,
          buffering: true,
          hasAlternative: true,
          receivingMedia: lateCheck && mode == 'payload',
          hasVideoMetadata: lateCheck && mode == 'metadata',
          hasVerifiedAlternative: !lateCheck || mode != 'unverified',
        ),
        onTimeout: events.add,
      );
      await tester.pump(const Duration(milliseconds: 1200));
      expect(events, isEmpty);
      lateCheck = true;
      if (mode == 'suspended') {
        watch.setSuspended(true);
        watch.setSuspended(false);
      }
      await tester.pump(const Duration(milliseconds: 2300));
      if (mode == 'silent' || mode == 'echo') {
        expect(events.single.silentRecovery, isTrue);
        expect(watch.isActive, isFalse);
      } else {
        expect(events, isEmpty);
        expect(watch.isActive, isTrue);
      }
      watch.dispose();
    });
  }

  for (final mode in [
    'starving',
    'normal growth',
    'late burst',
    'no native underflow',
    'cached ending',
    'manual open',
    'other media',
    'unknown ownership',
    'unverified spare',
    'lost spare',
    'lost same cut',
    'suspended',
    'network reset',
    'frame arrived',
  ]) {
    testWidgets('native startup trickle after the soft deadline: $mode', (
      tester,
    ) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      var bufferMs = 400;
      var verified = mode != 'unverified spare';
      var matched = true;
      var reads = 0;
      final lastRead = Completer<void>();
      watchdog.start(
        isCurrent: () => true,
        prepareSilentOpen: mode != 'manual open',
        watchSlowStart: mode != 'other media',
        canSwitchSlow: () => matched,
        readSnapshot: () => NativePlaybackStartupSnapshot(
          matchesCurrentOpen: mode != 'unknown ownership',
          playing: true,
          position: Duration.zero,
          buffer: Duration(milliseconds: bufferMs),
          buffering: true,
          receivingMedia: true,
          hasVideoMetadata: true,
          hasAlternative: true,
          hasVerifiedAlternative: verified,
        ),
        readCache: () async {
          reads++;
          if (reads == 11) await lastRead.future;
          return jsonEncode({
            'underrun': mode != 'no native underflow',
            'idle': false,
            'eof': false,
            'eof-cached': mode == 'cached ending',
            'fw-bytes': 2500 + reads * 1024,
            'cache-duration': (bufferMs - 100) / 1000,
            'total-bytes': 60000 + reads * 32768,
            'cache-end': bufferMs / 1000,
            'reader-pts': 0.1,
          });
        },
        onTimeout: events.add,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(reads, 0);
      for (var i = 0; i <= 10; i++) {
        bufferMs += mode == 'normal growth' ? 100 : 25;
        if (mode == 'late burst' && i == 10) bufferMs += 250;
        await tester.pump(const Duration(seconds: 1));
        expect(events, isEmpty);
      }
      if (const {
        'manual open',
        'other media',
        'unknown ownership',
        'unverified spare',
      }.contains(mode)) {
        expect(reads, 0);
      } else {
        expect(reads, 11);
      }
      if (mode == 'lost spare') verified = false;
      if (mode == 'lost same cut') matched = false;
      if (mode == 'network reset') watchdog.clearSlowStart();
      if (mode == 'suspended') {
        watchdog.setSuspended(true);
        watchdog.setSuspended(false);
      }
      if (mode == 'frame arrived') {
        expect(
          watchdog.handleProgress(
            previousPosition: Duration.zero,
            currentPosition: const Duration(milliseconds: 125),
            decodedFrame: true,
          ),
          isTrue,
        );
      }
      lastRead.complete();
      await tester.pump();
      if (mode == 'starving') {
        expect(events.single.phase, NativeStartupTimeoutPhase.soft);
        expect(events.single.slowPackets, isTrue);
        expect(watchdog.isActive, isFalse);
      } else {
        expect(events, isEmpty);
      }
      if (mode == 'suspended') {
        watchdog.cancel();
        return;
      }
      for (var i = 0; i < 8; i++) {
        bufferMs += 25;
        await tester.pump(const Duration(seconds: 1));
      }
      if (mode == 'frame arrived') {
        expect(events, isEmpty);
      } else if (mode == 'starving') {
        expect(events, hasLength(1));
      } else {
        expect(events.single.phase, NativeStartupTimeoutPhase.hard);
        expect(events.single.slowPackets, isFalse);
      }
    });
  }

  for (final advancing in [false, true]) {
    testWidgets(
      'seek or audio timestamps without video yield to a verified route (advancing: $advancing)',
      (tester) async {
        final watchdog = NativeFirstFrameWatchdog();
        addTearDown(watchdog.dispose);
        final events = <NativeStartupTimeoutEvent>[];
        var seconds = 21;
        watchdog.start(
          isCurrent: () => true,
          readSnapshot: () => NativePlaybackStartupSnapshot(
            playing: true,
            position: Duration(seconds: advancing ? seconds++ : seconds),
            buffer: Duration(seconds: seconds + 3),
            buffering: !advancing,
            hasAlternative: true,
            hasVerifiedAlternative: true,
            hasVideoMetadata: true,
          ),
          onTimeout: events.add,
        );
        await tester.pump(const Duration(seconds: 9));
        expect(events, isEmpty, reason: 'A resume seek needs decoder grace');
        await tester.pump(const Duration(seconds: 2));
        expect(events.single.phase, NativeStartupTimeoutPhase.soft);
      },
    );
  }

  for (final mode in [
    'slow',
    'accelerating',
    'stable after grace',
    'surge during grace',
    'late acceleration',
    'probe throws',
    'near end',
    'fast index',
    'small',
    'position',
    'buffer',
    'metadata',
    'decoded',
    'blocked',
    'unknown',
    'manual',
    'no spare',
    'stale',
    'not approved',
  ]) {
    testWidgets('pending MP4 index rechecks only an eligible spare: $mode', (
      tester,
    ) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      var left = mode == 'small'
          ? 2047
          : mode == 'fast index'
          ? 9000
          : 3500;
      var checks = 0;
      var verified = false;
      var current = true;
      watchdog.start(
        isCurrent: () => current,
        prepareSilentOpen: mode != 'manual',
        readSnapshot: () => NativePlaybackStartupSnapshot(
          matchesCurrentOpen: mode != 'unknown',
          playing: true,
          buffering: true,
          hasAlternative: mode != 'no spare',
          hasVerifiedAlternative: verified,
          hasVideoMetadata: mode == 'metadata',
          decodedFrame: mode == 'decoded',
          position: Duration(seconds: mode == 'position' ? 1 : 0),
          buffer: Duration(seconds: mode == 'buffer' ? 1 : 0),
          receivingMedia: true,
        ),
        pendingIndexKiB: () => left,
        onNeedsBackup: () {},
        onSlowIndex: () {
          if (mode == 'blocked') return null;
          checks++;
          if (mode == 'probe throws') {
            return Future<void>.error(StateError('offline'));
          }
          verified = mode != 'not approved';
          return Future<void>.value();
        },
        onTimeout: events.add,
      );
      await tester.pump(const Duration(seconds: 7));
      for (var i = 0; i < 8; i++) {
        expect(checks, 0);
        if (mode == 'stale') current = false;
        left -= mode == 'fast index' ? 224 : 100;
        await tester.pump(const Duration(seconds: 1));
      }
      final retry = {
        'slow',
        'accelerating',
        'near end',
        'stable after grace',
        'surge during grace',
        'late acceleration',
        'probe throws',
        'not approved',
      }.contains(mode);
      expect(checks, retry ? 1 : 0);
      expect(events, isEmpty);
      // A recovered primary retains its full opening budget.
      if (mode == 'accelerating') left = 2400;
      if (mode == 'near end' || mode == 'fast index') left = 256;
      if (mode == 'blocked') verified = true;
      await tester.pump(const Duration(seconds: 1));

      if (mode == 'surge during grace' || mode == 'blocked') left -= 800;
      for (var i = 0; i < 5; i++) {
        if (mode == 'stable after grace' && i < 3) left -= 100;
        if (mode == 'late acceleration' && i == 2) left -= 420;
        await tester.pump(const Duration(seconds: 1));
      }
      if (mode == 'slow' || mode == 'stable after grace' || mode == 'blocked') {
        expect(events.single.phase, NativeStartupTimeoutPhase.soft);
      } else {
        expect(events, isEmpty);
      }
      await tester.pump(const Duration(seconds: 4));
      expect(checks, retry ? 1 : 0);
      if (mode == 'stale') {
        expect(events, isEmpty);
      } else {
        expect(events, hasLength(1));
      }
    });
  }

  test('delayed polling does not extend the native startup deadline', () async {
    final watchdog = NativeFirstFrameWatchdog();
    addTearDown(watchdog.dispose);
    final events = <NativeStartupTimeoutEvent>[];
    watchdog.start(
      isCurrent: () => true,
      readSnapshot: () =>
          _snapshot(buffer: const Duration(seconds: 2), hasAlternative: true),
      onTimeout: events.add,
      softTimeout: const Duration(milliseconds: 5),
      hardTimeout: const Duration(milliseconds: 20),
      pollInterval: const Duration(milliseconds: 5),
    );
    // Reproduce a busy UI isolate: the first poll cannot run until after the
    // hard deadline. It must not start a fresh series of relative waits.
    final busy = Stopwatch()..start();
    while (busy.elapsed < const Duration(milliseconds: 50)) {}
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(1));
    expect(events.single.phase, NativeStartupTimeoutPhase.hard);
    expect(watchdog.isActive, isFalse);
  });

  for (final change in ['clock reset', 'ownership lost', 'resume echo']) {
    testWidgets('check frame eligibility again after $change', (tester) async {
      final monitor = NativeDecodedFrameMonitor();
      addTearDown(monitor.dispose);
      final pending = Completer<bool>();
      final media = Media('https://media.test/episode.mp4');
      final guard = NativeMediaEventGuard()
        ..beginOpen(openSerial: 2, mediaUri: media.uri)
        ..finishOpen(openSerial: 2);
      const target = Duration(seconds: 20);
      final moving = PlayerState().copyWith(
        playlist: Playlist([media]),
        playing: true,
        position: const Duration(seconds: 21),
      );
      var state = moving;
      final probes = <String>[];
      var reads = 0;
      var frames = 0;
      monitor.start(
        isCurrent: () => true,
        canRead: () {
          final sample = guard.readStartupSnapshot(
            currentOpenSerial: 2,
            playerState: state,
            hasAlternative: true,
          );
          return sample.position > Duration.zero && sample.position != target;
        },
        readFrame: () => ++reads == 1 ? pending.future : Future.value(true),
        onFrame: () => frames++,
        onProbe: probes.add,
      );
      monitor.onProgress();
      expect(reads, 1);
      state = switch (change) {
        'clock reset' => moving.copyWith(position: Duration.zero),
        'ownership lost' => moving.copyWith(playlist: Playlist([])),
        _ => moving.copyWith(position: target),
      };
      pending.complete(true);
      await tester.pump();
      expect(frames, 0);
      expect(probes, isEmpty);
      await tester.pump(const Duration(milliseconds: 400));
      expect(reads, 1);
      state = moving;
      await tester.pump(const Duration(milliseconds: 400));
      expect(reads, 2);
      expect(frames, 1);
      expect(probes, ['frame_available']);
    });
  }

  testWidgets(
    'decoded-frame sample from a replaced open cannot confirm the new open',
    (tester) async {
      final monitor = NativeDecodedFrameMonitor();
      addTearDown(monitor.dispose);
      final old = Completer<bool>();
      var frames = 0;
      monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () => old.future,
        onFrame: () => frames += 10,
      );
      await tester.pump(const Duration(milliseconds: 400));
      monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () async => true,
        onFrame: () => frames++,
      );
      old.complete(true);
      await tester.pump();
      expect(frames, 0);
      await tester.pump(const Duration(milliseconds: 400));
      expect(frames, 1);
    },
  );

  testWidgets('plugin takeover restores the slower screenshot cadence', (
    tester,
  ) async {
    final monitor = NativeDecodedFrameMonitor();
    addTearDown(monitor.dispose);
    var counter = true;
    var reads = 0;
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      usesTextureCounter: () => counter,
      readFrame: () async {
        reads++;
        return false;
      },
      onFrame: () => fail('no image'),
    );
    await tester.pump(const Duration(milliseconds: 80));
    expect(reads, 1);
    counter = false;
    await tester.pump(const Duration(milliseconds: 80));
    expect(reads, 2);
    await tester.pump(const Duration(milliseconds: 399));
    expect(reads, 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(reads, 3);
    monitor.cancel();
  });

  testWidgets('hung probe from old open does not starve replacement', (
    tester,
  ) async {
    final monitor = NativeDecodedFrameMonitor();
    addTearDown(monitor.dispose);
    final old = Completer<bool>();
    var frames = 0;
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      readFrame: () => old.future,
      onFrame: () => frames += 100,
    );
    await tester.pump(const Duration(milliseconds: 400));
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      readFrame: () async => true,
      onFrame: () => frames++,
    );
    // Do not finish the old read until the new open has proved its own image.
    await tester.pump(const Duration(milliseconds: 400));
    expect(frames, 1);
    old.complete(true);
    await tester.pump();
    expect(frames, 1);
  });

  testWidgets('stale finally cannot unlock an in-flight replacement probe', (
    tester,
  ) async {
    final monitor = NativeDecodedFrameMonitor();
    addTearDown(monitor.dispose);
    final old = Completer<bool>();
    final current = Completer<bool>();
    var reads = 0;
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      readFrame: () => old.future,
      onFrame: () {},
    );
    await tester.pump(const Duration(milliseconds: 400));
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      readFrame: () {
        reads++;
        return current.future;
      },
      onFrame: () {},
    );
    await tester.pump(const Duration(milliseconds: 400));
    old.complete(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(reads, 1, reason: 'the new probe remains single-flight');
    current.complete(false);
    await tester.pump();
    monitor.dispose();
  });

  testWidgets(
    'timed-out image probe reports reason without cancelling deadline',
    (tester) async {
      final monitor = NativeDecodedFrameMonitor();
      addTearDown(monitor.dispose);
      final pending = Completer<bool>();
      final reasons = <String>[];
      var frames = 0;
      monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () => pending.future,
        onFrame: () => frames++,
        onProbe: reasons.add,
        readTimeout: const Duration(seconds: 1),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(reasons, ['probe_timeout']);
      expect(frames, 0);
      pending.complete(false);
      await tester.pump();
      monitor.dispose();
    },
  );

  testWidgets(
    'timed-out native work is not requeued and hard startup deadline survives',
    (tester) async {
      final monitor = NativeDecodedFrameMonitor();
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(monitor.dispose);
      addTearDown(watchdog.dispose);
      final pending = Completer<bool>();
      var reads = 0;
      var frames = 0;
      final probes = <String>[];
      final deadlines = <NativeStartupTimeoutEvent>[];
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => _snapshot(buffer: const Duration(seconds: 5)),
        onTimeout: (event) {
          // The owner retires the sampler at the independent hard deadline.
          monitor.cancel();
          deadlines.add(event);
        },
        softTimeout: const Duration(seconds: 4),
        hardTimeout: const Duration(seconds: 4),
      );
      monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () {
          reads++;
          return pending.future;
        },
        onFrame: () => frames++,
        onProbe: probes.add,
        readTimeout: const Duration(seconds: 1),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(reads, 1, reason: 'timeout must not queue native work repeatedly');
      expect(probes, ['probe_timeout']);
      expect(deadlines, hasLength(1));
      expect(deadlines.single.phase, NativeStartupTimeoutPhase.hard);
      pending.complete(true);
      await tester.pump(const Duration(seconds: 1));
      expect(reads, 1);
      expect(frames, 0, reason: 'late image is not a confirmed first frame');
    },
  );

  testWidgets('timeout callback may start a fresh probe generation', (
    tester,
  ) async {
    final monitor = NativeDecodedFrameMonitor();
    addTearDown(monitor.dispose);
    final old = Completer<bool>();
    var frames = 0;
    monitor.start(
      isCurrent: () => true,
      canRead: () => true,
      readFrame: () => old.future,
      onFrame: () => frames += 100,
      readTimeout: const Duration(seconds: 1),
      onProbe: (_) => monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () async => true,
        onFrame: () => frames++,
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 400));
    expect(frames, 1);
    old.completeError(StateError('late native failure'));
    await tester.pump();
    expect(frames, 1);
  });

  testWidgets(
    'a slow image command can be followed by a fresh frame before the startup deadline',
    (tester) async {
      final monitor = NativeDecodedFrameMonitor();
      addTearDown(monitor.dispose);
      final pending = Completer<bool>();
      var reads = 0;
      var frames = 0;
      monitor.start(
        isCurrent: () => true,
        canRead: () => true,
        readFrame: () => ++reads == 1 ? pending.future : Future.value(true),
        onFrame: () => frames++,
      );
      await tester.pump(const Duration(seconds: 4));
      expect(reads, 1);
      pending.complete(true);
      await tester.pump();
      expect(frames, 0, reason: 'Never trust the stale image itself');
      await tester.pump(const Duration(milliseconds: 500));
      expect(reads, 2);
      expect(frames, 1);
    },
  );

  testWidgets(
    'advancing audio clock without decoded video is not a first frame',
    (tester) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      var frames = 0;
      var timeouts = 0;
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => const NativePlaybackStartupSnapshot(
          playing: true,
          position: Duration(seconds: 3),
          buffer: Duration(seconds: 10),
          buffering: false,
          hasAlternative: true,
        ),
        onFirstFrame: (_) => frames++,
        onTimeout: (_) => timeouts++,
        softTimeout: const Duration(seconds: 1),
        hardTimeout: const Duration(seconds: 2),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(frames, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(timeouts, 1);
    },
  );

  test('native media events stay blocked across stop and open transitions', () {
    final guard = NativeMediaEventGuard();
    guard.beginOpen(openSerial: 4, mediaUri: 'https://media.test/ep2.mp4');

    expect(guard.isTransitioning, isTrue);
    expect(
      guard.acceptsValue(
        currentOpenSerial: 4,
        playerMediaUri: 'https://media.test/ep2.mp4',
        eventValue: true,
        playerStateValue: true,
      ),
      isFalse,
    );

    guard.finishOpen(openSerial: 4);
    expect(guard.isTransitioning, isFalse);
    expect(
      guard.acceptsValue(
        currentOpenSerial: 4,
        playerMediaUri: 'https://media.test/ep2.mp4',
        eventValue: const Duration(seconds: 1),
        playerStateValue: const Duration(seconds: 1),
      ),
      isTrue,
    );
  });

  test('native media events reject stale serial, uri, and state values', () {
    final guard = NativeMediaEventGuard()
      ..beginOpen(openSerial: 8, mediaUri: 'https://media.test/ep2.mp4')
      ..finishOpen(openSerial: 8);

    expect(
      guard.acceptsValue(
        currentOpenSerial: 9,
        playerMediaUri: 'https://media.test/ep2.mp4',
        eventValue: true,
        playerStateValue: true,
      ),
      isFalse,
    );
    expect(
      guard.acceptsValue(
        currentOpenSerial: 8,
        playerMediaUri: 'https://media.test/ep1.mp4',
        eventValue: true,
        playerStateValue: true,
      ),
      isFalse,
    );
    expect(
      guard.acceptsValue(
        currentOpenSerial: 8,
        playerMediaUri: 'https://media.test/ep2.mp4',
        eventValue: true,
        playerStateValue: false,
      ),
      isFalse,
    );
    expect(
      guard.acceptsValue(
        currentOpenSerial: 8,
        playerMediaUri: 'https://media.test/ep2.mp4',
        eventValue: const Duration(minutes: 22),
        playerStateValue: Duration.zero,
      ),
      isFalse,
    );
  });

  testWidgets(
    'startup samples current backend buffering after early events were rejected',
    (tester) async {
      final media = Media('https://media.test/episode.m3u8');
      final guard = NativeMediaEventGuard()
        ..beginOpen(openSerial: 2, mediaUri: media.uri);
      // Buffering can arrive before the playlist confirms the media identity.
      expect(
        guard.acceptsValue(
          currentOpenSerial: 2,
          playerMediaUri: null,
          eventValue: true,
          playerStateValue: true,
        ),
        isFalse,
      );
      guard.finishOpen(openSerial: 2);
      final backend = PlayerState().copyWith(
        playlist: Playlist([media]),
        playing: true,
        buffering: true,
      );
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => guard.readStartupSnapshot(
          currentOpenSerial: 2,
          playerState: backend,
          hasAlternative: true,
          decodedFrame: true,
        ),
        onTimeout: events.add,
        softTimeout: const Duration(seconds: 7),
        hardTimeout: const Duration(seconds: 25),
      );
      await tester.pump(const Duration(seconds: 7));
      expect(
        events,
        isEmpty,
        reason:
            'Do not switch a still-buffering live stream using stale UI state.',
      );
      await tester.pump(const Duration(seconds: 18));
      expect(events.single.phase, NativeStartupTimeoutPhase.hard);
    },
  );

  test(
    'startup snapshot never attributes old media progress to a new open',
    () {
      final guard = NativeMediaEventGuard()
        ..beginOpen(openSerial: 3, mediaUri: 'https://media.test/new.mp4');
      final old = PlayerState().copyWith(
        playlist: Playlist([Media('https://media.test/old.mp4')]),
        position: const Duration(seconds: 42),
        playing: true,
      );
      for (final ready in [false, true]) {
        if (ready) guard.finishOpen(openSerial: 3);
        final snapshot = guard.readStartupSnapshot(
          currentOpenSerial: 3,
          playerState: old,
          hasAlternative: true,
        );
        expect(snapshot.position, Duration.zero);
        expect(snapshot.buffering, isTrue);
      }
    },
  );

  testWidgets(
    'sampled first frame confirms startup after early progress was rejected',
    (tester) async {
      final media = Media('https://media.test/episode.m3u8');
      final guard = NativeMediaEventGuard()
        ..beginOpen(openSerial: 2, mediaUri: media.uri);
      expect(
        guard.acceptsValue(
          currentOpenSerial: 2,
          playerMediaUri: null,
          eventValue: const Duration(seconds: 3),
          playerStateValue: const Duration(seconds: 3),
        ),
        isFalse,
      );
      guard.finishOpen(openSerial: 2);
      final backend = PlayerState().copyWith(
        playlist: Playlist([media]),
        playing: true,
        position: const Duration(seconds: 3),
      );
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final frames = <NativePlaybackStartupSnapshot>[];
      final errors = <NativeStartupTimeoutEvent>[];
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => guard.readStartupSnapshot(
          currentOpenSerial: 2,
          playerState: backend,
          hasAlternative: true,
          decodedFrame: true,
        ),
        onFirstFrame: frames.add,
        onTimeout: errors.add,
      );
      await tester.pump(const Duration(seconds: 7));
      expect(frames, hasLength(1));
      expect(frames.single.position, const Duration(seconds: 3));
      expect(watchdog.isActive, isFalse);
      expect(
        watchdog.handleProgress(
          previousPosition: Duration.zero,
          currentPosition: const Duration(seconds: 4),
        ),
        isFalse,
        reason: 'A later stream event must not confirm the same frame twice.',
      );
      await tester.pump(const Duration(seconds: 30));
      expect(frames, hasLength(1));
      expect(errors, isEmpty);
    },
  );

  for (final end in ['cancel', 'dispose', 'stale', 'replace']) {
    testWidgets('sampled first frame respects $end lifecycle', (tester) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      var current = true;
      var oldFrames = 0;
      var newFrames = 0;
      var errors = 0;
      watchdog.start(
        isCurrent: () => current,
        readSnapshot: () => _snapshot(position: const Duration(seconds: 1)),
        onFirstFrame: (_) => oldFrames++,
        onTimeout: (_) => errors++,
      );
      switch (end) {
        case 'cancel':
          watchdog.cancel();
        case 'dispose':
          watchdog.dispose();
        case 'stale':
          current = false;
        case 'replace':
          watchdog.start(
            isCurrent: () => true,
            readSnapshot: () => _snapshot(position: const Duration(seconds: 2)),
            onFirstFrame: (_) => newFrames++,
            onTimeout: (_) => errors++,
          );
      }
      await tester.pump(const Duration(seconds: 30));
      expect(oldFrames, 0);
      expect(newFrames, end == 'replace' ? 1 : 0);
      expect(errors, 0);
      expect(watchdog.isActive, isFalse);
    });
  }

  testWidgets(
    'decoded video with progress confirms first frame and cancels timeout',
    (tester) async {
      final watchdog = NativeFirstFrameWatchdog();
      addTearDown(watchdog.dispose);
      final events = <NativeStartupTimeoutEvent>[];
      watchdog.start(
        isCurrent: () => true,
        readSnapshot: () => _snapshot(hasAlternative: true),
        onTimeout: events.add,
        softTimeout: const Duration(milliseconds: 15),
        hardTimeout: const Duration(milliseconds: 35),
        pollInterval: const Duration(milliseconds: 5),
      );

      expect(
        watchdog.handleProgress(
          previousPosition: Duration.zero,
          currentPosition: const Duration(milliseconds: 1),
          decodedFrame: true,
        ),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 30));

      expect(watchdog.isActive, isFalse);
      expect(events, isEmpty);
    },
  );

  for (final completes in [true, false]) {
    testWidgets(
      'metadata just before the first picture gets one grace period ($completes)',
      (tester) async {
        final watchdog = NativeFirstFrameWatchdog();
        addTearDown(watchdog.dispose);
        final events = <NativeStartupTimeoutEvent>[];
        var frames = 0;
        var decoded = false;
        watchdog.start(
          isCurrent: () => true,
          readSnapshot: () => NativePlaybackStartupSnapshot(
            playing: true,
            position: decoded
                ? const Duration(milliseconds: 250)
                : Duration.zero,
            buffer: Duration.zero,
            buffering: false,
            hasAlternative: true,
            hasVideoMetadata: true,
            decodedFrame: decoded,
          ),
          onFirstFrame: (_) => frames++,
          onTimeout: events.add,
        );
        await tester.pump(const Duration(seconds: 7));
        expect(events, isEmpty);
        expect(frames, 0, reason: 'metadata is not a decoded picture');
        decoded = completes;
        await tester.pump(const Duration(seconds: 3));
        if (completes) {
          expect(frames, 1);
          expect(events, isEmpty);
        } else {
          expect(frames, 0);
          expect(events.single.phase, NativeStartupTimeoutPhase.soft);
        }
        expect(watchdog.isActive, isFalse);
      },
    );
  }

  for (final cancelled in [false, true]) {
    testWidgets(
      'hidden output freezes startup until resumed, cancel=$cancelled',
      (tester) async {
        final watchdog = NativeFirstFrameWatchdog();
        addTearDown(watchdog.dispose);
        final events = <NativeStartupTimeoutEvent>[];
        var reads = 0;
        watchdog.start(
          isCurrent: () => true,
          readSnapshot: () {
            reads++;
            return _snapshot(hasAlternative: true);
          },
          onTimeout: events.add,
        );
        await tester.pump(const Duration(milliseconds: 300));
        watchdog.setSuspended(true);
        final before = reads;
        await tester.pump(const Duration(seconds: 30));
        expect(events, isEmpty);
        expect(reads, before);
        if (cancelled) watchdog.cancel();
        watchdog.setSuspended(false);
        await tester.pump(const Duration(seconds: 30));
        if (cancelled) {
          expect(reads, before);
          expect(events, isEmpty);
        } else {
          expect(events.single.phase, NativeStartupTimeoutPhase.soft);
        }
      },
    );
  }

  testWidgets('native startup emits a soft timeout when a fallback is ready', (
    tester,
  ) async {
    final watchdog = NativeFirstFrameWatchdog();
    addTearDown(watchdog.dispose);
    final events = <NativeStartupTimeoutEvent>[];
    watchdog.start(
      isCurrent: () => true,
      readSnapshot: () => _snapshot(hasAlternative: true),
      onTimeout: events.add,
      softTimeout: const Duration(milliseconds: 10),
      hardTimeout: const Duration(milliseconds: 40),
      pollInterval: const Duration(milliseconds: 5),
    );
    await tester.pump(const Duration(milliseconds: 25));

    expect(events, hasLength(1));
    expect(events.single.phase, NativeStartupTimeoutPhase.soft);
    expect(events.single.hasAlternative, isTrue);
  });

  testWidgets('native buffer progress defers recovery until the hard timeout', (
    tester,
  ) async {
    final watchdog = NativeFirstFrameWatchdog();
    addTearDown(watchdog.dispose);
    final events = <NativeStartupTimeoutEvent>[];
    watchdog.start(
      isCurrent: () => true,
      readSnapshot: () =>
          _snapshot(buffer: const Duration(seconds: 2), hasAlternative: true),
      onTimeout: events.add,
      softTimeout: const Duration(milliseconds: 5),
      hardTimeout: const Duration(milliseconds: 25),
      pollInterval: const Duration(milliseconds: 5),
    );
    await tester.pump(const Duration(milliseconds: 45));

    expect(events, hasLength(1));
    expect(events.single.phase, NativeStartupTimeoutPhase.hard);
  });

  testWidgets('dispose prevents native first-frame timeout callbacks', (
    tester,
  ) async {
    final watchdog = NativeFirstFrameWatchdog();
    var callbacks = 0;
    watchdog.start(
      isCurrent: () => true,
      readSnapshot: () => _snapshot(hasAlternative: true),
      onTimeout: (_) => callbacks++,
      softTimeout: const Duration(milliseconds: 10),
      hardTimeout: const Duration(milliseconds: 20),
      pollInterval: const Duration(milliseconds: 5),
    );
    watchdog.dispose();
    await tester.pump(const Duration(milliseconds: 25));

    expect(watchdog.isDisposed, isTrue);
    expect(watchdog.isActive, isFalse);
    expect(callbacks, 0);
  });
}

NativePlaybackStartupSnapshot _snapshot({
  Duration position = Duration.zero,
  Duration buffer = Duration.zero,
  bool hasAlternative = false,
}) {
  return NativePlaybackStartupSnapshot(
    playing: true,
    position: position,
    buffer: buffer,
    buffering: false,
    hasAlternative: hasAlternative,
    decodedFrame: position > Duration.zero,
  );
}
