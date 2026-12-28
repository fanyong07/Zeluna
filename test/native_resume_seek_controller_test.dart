import 'dart:async';

import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const wanted = Duration(milliseconds: 2955003);
  const landing = Duration(milliseconds: 2995125);
  const origin = Duration(seconds: 1113);
  test('only a short Windows worker HLS resume avoids the extra socket', () {
    String options({
      int seconds = 6,
      bool worker = true,
      String format = 'HLS',
      bool live = false,
      bool verified = true,
      Uri? private,
    }) => NativePlaybackRequest(
      url: 'https://media.example/stream',
      headers: const {},
      format: format,
      publicHttpOnly: false,
      serverVerified: verified,
      isLive: live,
      privateLibraryOrigin: private,
      resumePosition: Duration(seconds: seconds),
    ).streamOptions(publicWorker: worker);

    expect(options(), contains('http_multiple=0'));
    for (final normal in [
      options(worker: false),
      options(format: 'MP4'),
      options(seconds: 0),
      options(seconds: 352),
      options(live: true),
      options(verified: false),
      options(private: Uri.parse('https://private.example')),
    ]) {
      expect(normal, contains('http_multiple=1'));
    }
  });

  for (final superseded in [false, true]) {
    testWidgets(
      'opening offset belongs to one HLS load, superseded=$superseded',
      (tester) async {
        var serial = 1;
        const target = Duration(seconds: 6);
        final offsets = <Duration>[];
        final control = NativeResumeSeekController(
          readOpenSerial: () => serial,
          seek: (_) async => fail('the first landing is accurate'),
          setPreroll: offsets.add,
        );
        addTearDown(control.dispose);
        control.arm(
          openSerial: serial,
          position: target,
          segmented: true,
          publicVod: true,
          startRequested: true,
          openingPreroll: true,
        );
        control.handleProgress(target);
        expect(offsets, isEmpty);
        if (superseded) serial++;
        control.handleProgress(const Duration(milliseconds: 6052));
        if (!superseded) expect(control.isPending, isFalse);
        control.cancel();
        expect(offsets, superseded ? isEmpty : [Duration.zero]);
      },
    );
  }

  testWidgets('late landing near the start never seeks before the file', (
    tester,
  ) async {
    const target = Duration(seconds: 6);
    final offsets = <Duration>[];
    final seeks = <Duration>[];
    final control = NativeResumeSeekController(
      readOpenSerial: () => 1,
      seek: (time) async => seeks.add(time),
      setPreroll: offsets.add,
    );
    addTearDown(control.dispose);
    control.arm(
      openSerial: 1,
      position: target,
      segmented: true,
      publicVod: true,
      startRequested: true,
    );
    control.handleProgress(target);
    control.handleProgress(const Duration(milliseconds: 15770));
    await tester.pump(const Duration(milliseconds: 10));
    expect(seeks, [target]);
    expect(offsets.single, const Duration(milliseconds: 5900));
    control.handleProgress(target);
    expect(control.isPending, isTrue);
    control.handleProgress(const Duration(milliseconds: 6052));
    expect(control.isPending, isFalse);
    expect(offsets.last, Duration.zero);
    await tester.pump(const Duration(seconds: 12));
    expect(seeks, [target]);
  });

  testWidgets('a manual correction cannot demux before the first frame', (
    tester,
  ) async {
    const target = Duration(seconds: 10);
    final offsets = <Duration>[];
    final seeks = <Duration>[];
    final control = NativeResumeSeekController(
      readOpenSerial: () => 1,
      seek: (time) async => seeks.add(time),
      setPreroll: offsets.add,
    );
    addTearDown(control.dispose);
    control.arm(
      openSerial: 1,
      position: target,
      segmented: true,
      startRequested: true,
      scrubFrom: const Duration(minutes: 1),
    );
    control.handleProgress(target);
    control.handleProgress(const Duration(milliseconds: 15770));
    await tester.pump(const Duration(milliseconds: 25));
    expect(seeks, [target]);
    expect(offsets.single, const Duration(milliseconds: 9900));
    control.handleProgress(target + const Duration(milliseconds: 20));
    expect(offsets.last, Duration.zero);
    expect(control.isPending, isFalse);
  });

  testWidgets('public HLS corrects the observed 1189 ms late landing once', (
    tester,
  ) async {
    const target = Duration(milliseconds: 128478);
    final offsets = <Duration>[];
    final seeks = <Duration>[];
    final control = NativeResumeSeekController(
      readOpenSerial: () => 1,
      seek: (p) async => seeks.add(p),
      setPreroll: offsets.add,
    );
    addTearDown(control.dispose);
    control.arm(
      openSerial: 1,
      position: target,
      startRequested: true,
      segmented: true,
      scrubFrom: const Duration(seconds: 15),
    );
    control.handleProgress(target);
    control.handleProgress(const Duration(milliseconds: 129667));
    await tester.pump(const Duration(milliseconds: 25));
    expect(seeks, [target]);
    expect(offsets, [const Duration(milliseconds: 8189)]);
    control.handleProgress(target);
    control.handleProgress(target + const Duration(milliseconds: 42));
    expect(offsets.last, Duration.zero);
    expect(control.isPending, isFalse);
  });

  testWidgets(
    'a private segmented resume never inherits public demux options',
    (tester) async {
      final offsets = <Duration>[];
      final seeks = <Duration>[];
      final control = NativeResumeSeekController(
        readOpenSerial: () => 1,
        seek: (p) async => seeks.add(p),
        setPreroll: offsets.add,
      );
      addTearDown(control.dispose);
      control.arm(
        openSerial: 1,
        position: wanted,
        segmented: true,
        startRequested: true,
      );
      control.handleProgress(landing);
      await tester.pump(const Duration(milliseconds: 25));
      expect(seeks, [wanted]);
      expect(offsets, isEmpty);
      expect(control.correctingOvershoot, isFalse);
      control.cancel();
    },
  );

  for (final manual in [true, false]) {
    testWidgets(
      'overshoot keeps the same target and reads earlier once, scrub=$manual',
      (tester) async {
        final offsets = <Duration>[];
        final seeks = <Duration>[];
        final c = NativeResumeSeekController(
          readOpenSerial: () => 1,
          seek: (time) async => seeks.add(time),
          setPreroll: offsets.add,
        );
        addTearDown(c.dispose);
        c.arm(
          openSerial: 1,
          position: wanted,
          startRequested: true,
          segmented: true,
          publicVod: true,
          scrubFrom: manual ? origin : null,
        );
        if (manual) c.handleProgress(origin + const Duration(milliseconds: 50));
        c.handleProgress(wanted);
        c.handleProgress(landing);
        await tester.pump(const Duration(milliseconds: 10));
        expect(seeks, [wanted]);
        expect(offsets.single, greaterThan(landing - wanted));
        expect(
          offsets.single,
          lessThan(landing - wanted + const Duration(seconds: 16)),
        );
        expect(c.recoveryPosition(landing), wanted);
        c.handleProgress(wanted);
        expect(
          offsets,
          hasLength(1),
          reason: 'seek commands echo even before demuxing',
        );
        c.handleProgress(wanted + const Duration(milliseconds: 65));
        expect(offsets.last, Duration.zero);
        expect(c.isPending, isFalse);
        await tester.pump(const Duration(seconds: 12));
        expect(seeks, [wanted]);
      },
    );
  }
  for (final action in [
    'normal',
    'late old value',
    'far',
    'superseded',
    'expired',
    'undershoot',
    'reopen',
    'repeat gap',
    'hang',
  ]) {
    testWidgets('public seek correction is scoped and bounded: $action', (
      tester,
    ) async {
      final offsets = <Duration>[];
      final seeks = <Duration>[];
      final hold = Completer<void>();
      var serial = 2;
      final c = NativeResumeSeekController(
        readOpenSerial: () => serial,
        seek: (time) async {
          seeks.add(time);
          if (action == 'hang') await hold.future;
        },
        setPreroll: offsets.add,
      );
      addTearDown(c.dispose);
      c.arm(
        openSerial: 2,
        position: wanted,
        startRequested: true,
        segmented: true,
        scrubFrom: landing,
      );
      c.handleProgress(landing + const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 20));
      expect(seeks, isEmpty);
      if (action == 'expired') await tester.pump(const Duration(seconds: 12));
      if (action == 'reopen') serial++;
      if (action != 'late old value') c.handleProgress(wanted);
      switch (action) {
        case 'normal':
          c.handleProgress(wanted + const Duration(milliseconds: 65));
        case 'late old value':
          c.handleProgress(landing + const Duration(milliseconds: 350));
        case 'far':
          c.handleProgress(wanted + const Duration(minutes: 6));
        case 'undershoot':
          c.handleProgress(origin);
        default:
          c.handleProgress(landing);
      }
      if (action == 'superseded') c.cancel();
      await tester.pump(const Duration(milliseconds: 15));
      if (action == 'repeat gap') {
        c.handleProgress(landing);
        c.handleProgress(landing + const Duration(milliseconds: 850));
        expect(c.blocksStallRecovery || c.isPending, isFalse);
      }
      await tester.pump(const Duration(seconds: 15));
      hold.complete();
      await tester.pump();
      expect(
        seeks,
        ['repeat gap', 'hang'].contains(action) ? [wanted] : isEmpty,
      );
      if (offsets.isNotEmpty) expect(offsets.last, Duration.zero);
      if (action != 'reopen') expect(c.blocksStallRecovery, isFalse);
    });
  }

  testWidgets('an echoed native position cannot block stall recovery forever', (
    tester,
  ) async {
    final seeks = <Duration>[];
    const target = Duration(minutes: 9);
    final controller = NativeResumeSeekController(
      readOpenSerial: () => 7,
      seek: (position) async => seeks.add(position),
    );
    addTearDown(controller.dispose);
    controller.arm(openSerial: 7, position: target, startRequested: true);
    controller.handleProgress(target);
    await tester.pump(const Duration(seconds: 4));
    expect(controller.blocksStallRecovery, isTrue);
    controller.handleProgress(target);
    await tester.pump(const Duration(seconds: 7));
    expect(controller.blocksStallRecovery, isFalse);
    expect(controller.recoveryPosition(Duration.zero), target);
    expect(seeks, isEmpty);
    // A slow connection may still yield a real tick after the grace period.
    controller.handleProgress(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(seeks, [target]);
    controller.handleProgress(target);
    expect(controller.isPending, isFalse);
  });

  for (final honored in [true, false]) {
    testWidgets(
      'native start waits for real progress before issuing any fallback seek (honored: $honored)',
      (tester) async {
        final seeks = <Duration>[];
        const target = Duration(seconds: 42);
        final controller = NativeResumeSeekController(
          readOpenSerial: () => 2,
          seek: (position) async => seeks.add(position),
        );
        addTearDown(controller.dispose);
        controller.arm(openSerial: 2, position: target, startRequested: true);
        controller.nudge(mediaReady: true);
        await tester.pump(const Duration(seconds: 4));
        expect(seeks, isEmpty);
        expect(controller.recoveryPosition(Duration.zero), target);
        controller.handleProgress(
          honored ? target : const Duration(milliseconds: 120),
        );
        await tester.pump(const Duration(milliseconds: 1));
        expect(seeks, [if (!honored) target]);
        controller.handleProgress(target);
        if (honored) {
          expect(
            controller.isPending,
            isTrue,
            reason: 'a target echo is not a real playback tick',
          );
          controller.handleProgress(target + const Duration(milliseconds: 80));
        }
        await tester.pump(const Duration(seconds: 5));
        expect(controller.isPending, isFalse);
        expect(seeks, [if (!honored) target]);
      },
    );
  }
  testWidgets(
    'a delayed first position on a progressive file never rewinds playback',
    (tester) async {
      final seeks = <Duration>[];
      final controller = NativeResumeSeekController(
        readOpenSerial: () => 1,
        seek: (position) async => seeks.add(position),
      );
      addTearDown(controller.dispose);
      controller.arm(
        openSerial: 1,
        position: const Duration(seconds: 15),
        startRequested: true,
      );
      controller.handleProgress(const Duration(seconds: 20));
      await tester.pump(const Duration(seconds: 3));
      expect(seeks, isEmpty);
      expect(controller.isPending, isFalse);
    },
  );
  testWidgets(
    'an echoed native start followed by a late keyframe is corrected only once',
    (tester) async {
      final seeks = <Duration>[];
      const target = Duration(milliseconds: 31983);
      final controller = NativeResumeSeekController(
        readOpenSerial: () => 2,
        seek: (position) async => seeks.add(position),
      );
      addTearDown(controller.dispose);
      controller.arm(
        openSerial: 2,
        position: target,
        startRequested: true,
        segmented: true,
      );
      controller.handleProgress(target);
      controller.handleProgress(target + const Duration(seconds: 9));
      controller.handleProgress(target + const Duration(seconds: 10));
      await tester.pump(const Duration(milliseconds: 5));
      expect(seeks, [target]);
      controller.nudge(mediaReady: true);
      await tester.pump(const Duration(milliseconds: 5));
      expect(seeks, [target]);
      controller.handleProgress(target + const Duration(seconds: 9));
      await tester.pump(const Duration(seconds: 4));
      expect(seeks, [target]);
      expect(controller.isPending, isFalse);
    },
  );
  test('resume seek retries until playback reaches the target', () async {
    var openSerial = 4;
    final seeks = <Duration>[];
    final controller = NativeResumeSeekController(
      readOpenSerial: () => openSerial,
      seek: (position) async => seeks.add(position),
      initialDelay: Duration.zero,
      retryDelay: const Duration(milliseconds: 5),
      maxAttempts: 3,
    );
    addTearDown(controller.dispose);

    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 8),
    );
    await Future<void>.delayed(const Duration(milliseconds: 12));
    expect(seeks, isNotEmpty);
    expect(seeks.every((value) => value == const Duration(minutes: 8)), isTrue);
    expect(controller.isPending, isTrue);

    controller.handleProgress(const Duration(minutes: 7, seconds: 59));
    expect(controller.isPending, isFalse);
    final seekCount = seeks.length;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(seeks, hasLength(seekCount));
    openSerial++;
  });

  testWidgets('exhausted resume releases stall recovery but preserves target', (
    tester,
  ) async {
    final controller = NativeResumeSeekController(
      readOpenSerial: () => 1,
      seek: (_) async {},
      initialDelay: Duration.zero,
      retryDelay: const Duration(seconds: 2),
      maxAttempts: 2,
    );
    addTearDown(controller.dispose);
    controller.arm(openSerial: 1, position: const Duration(minutes: 5));
    expect(controller.blocksStallRecovery, isTrue);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(controller.attempts, 2);
    expect(controller.blocksStallRecovery, isFalse);
    expect(
      controller.recoveryPosition(const Duration(minutes: 1)),
      const Duration(minutes: 5),
    );
    controller.nudge(mediaReady: true);
    expect(controller.blocksStallRecovery, isTrue);
    controller.dispose();
  });

  testWidgets(
    'hung native seek releases recovery without overlapping retries',
    (tester) async {
      final pendingSeek = Completer<void>();
      var calls = 0;
      final controller = NativeResumeSeekController(
        readOpenSerial: () => 1,
        seek: (_) {
          calls++;
          return pendingSeek.future;
        },
        initialDelay: Duration.zero,
      );
      addTearDown(controller.dispose);
      controller.arm(openSerial: 1, position: const Duration(minutes: 5));
      await tester.pump();
      expect(controller.blocksStallRecovery, isTrue);
      await tester.pump(const Duration(seconds: 10));
      expect(controller.blocksStallRecovery, isFalse);
      expect(controller.isSeeking, isFalse);
      expect(
        controller.recoveryPosition(Duration.zero),
        const Duration(minutes: 5),
      );
      controller.nudge(mediaReady: true);
      await tester.pump(const Duration(seconds: 30));
      expect(
        calls,
        1,
        reason: 'Do not queue commands behind the hung backend seek.',
      );
      expect(controller.blocksStallRecovery, isFalse);
      pendingSeek.complete();
      await tester.pump(const Duration(seconds: 10));
      expect(calls, 1);
      expect(controller.blocksStallRecovery, isFalse);
    },
  );

  testWidgets('old seek deadlines and completion cannot change a newer open', (
    tester,
  ) async {
    final oldSeek = Completer<void>();
    final newSeek = Completer<void>();
    var serial = 1;
    var calls = 0;
    final controller = NativeResumeSeekController(
      readOpenSerial: () => serial,
      seek: (_) => ++calls == 1 ? oldSeek.future : newSeek.future,
      initialDelay: Duration.zero,
      retryDelay: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    controller.arm(openSerial: serial, position: const Duration(minutes: 1));
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    controller.arm(openSerial: ++serial, position: const Duration(minutes: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(controller.isSeeking, isTrue);
    expect(controller.blocksStallRecovery, isTrue);
    oldSeek.completeError(StateError('old native seek failed'));
    await tester.pump();
    expect(controller.isSeeking, isTrue);
    expect(controller.target, const Duration(minutes: 2));
    newSeek.complete();
    await tester.pump();
    controller.handleProgress(const Duration(minutes: 2));
    expect(controller.isPending, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(calls, 2);
  });

  test('stale opens and disposal reject delayed seek callbacks', () async {
    var openSerial = 1;
    var seeks = 0;
    final controller = NativeResumeSeekController(
      readOpenSerial: () => openSerial,
      seek: (_) async => seeks++,
      initialDelay: const Duration(milliseconds: 10),
    );

    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 2),
    );
    openSerial++;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(seeks, 0);

    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 3),
    );
    controller.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(controller.isDisposed, isTrue);
    expect(seeks, 0);
  });

  test('recovery position preserves a pending native target', () {
    var openSerial = 2;
    final controller = NativeResumeSeekController(
      readOpenSerial: () => openSerial,
      seek: (_) async {},
      initialDelay: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);

    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 5),
    );
    expect(
      controller.recoveryPosition(const Duration(minutes: 1)),
      const Duration(minutes: 5),
    );
    expect(
      controller.recoveryPosition(const Duration(minutes: 7)),
      const Duration(minutes: 7),
    );
    openSerial++;
  });

  test('a cancelled seek cannot disturb a newer target', () async {
    const openSerial = 9;
    final firstSeek = Completer<void>();
    var calls = 0;
    final controller = NativeResumeSeekController(
      readOpenSerial: () => openSerial,
      seek: (_) {
        calls++;
        return calls == 1 ? firstSeek.future : Future<void>.value();
      },
      initialDelay: Duration.zero,
      retryDelay: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);

    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 2),
    );
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);

    controller.cancel();
    controller.arm(
      openSerial: openSerial,
      position: const Duration(minutes: 3),
    );
    await Future<void>.delayed(Duration.zero);
    expect(calls, 2);
    firstSeek.complete();
    await Future<void>.delayed(Duration.zero);

    expect(controller.target, const Duration(minutes: 3));
    expect(controller.isPending, isTrue);
  });
}
