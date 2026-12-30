import 'dart:async';
import 'dart:convert';

import 'package:anime/src/player/lines/playback_recovery_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('native packet starvation after the first frame', () {
    const drained =
        '{"underrun":true,"idle":false,"eof":false,'
        '"fw-bytes":0,"cache-duration":0.0,"reader-pts":9.3,'
        '"cache-end":9.3,"total-bytes":701408,"raw-input-rate":12693}';
    var now = DateTime.utc(2026);
    late PlaybackRecoveryController c;
    setUp(() {
      c = PlaybackRecoveryController(now: () => now)..noteNativeFrame();
      now = now.add(const Duration(seconds: 8));
      addTearDown(c.dispose);
    });
    Future<bool> tick({String state = drained, int moved = 0, int grew = 0}) {
      now = now.add(const Duration(seconds: 1));
      return c.observeNativeUnderrun(
        position: Duration(milliseconds: 9200 + moved),
        buffer: Duration(milliseconds: 9300 + grew),
        readCache: () async => state,
      );
    }

    // A blocked MP4 read can keep a few audio packets in the demuxer.
    // Captured on a local, throttled, fixed-length 1080p file.
    const residual =
        '{"underrun":true,"idle":false,"eof":false,"eof-cached":false,'
        '"fw-bytes":2176,"cache-duration":0.09288,"total-bytes":947584,'
        '"cache-end":4.736871,"reader-pts":4.643991,"raw-input-rate":179685}';
    Future<bool> residualTick({
      String sample = residual,
      bool enabled = true,
      int moved = 0,
      int grew = 0,
    }) {
      now = now.add(const Duration(seconds: 1));
      return c.observeNativeUnderrun(
        position: Duration(milliseconds: 4250 + moved),
        buffer: Duration(milliseconds: 4736 + grew),
        readCache: () async => sample,
        allowFrozenPackets: enabled,
      );
    }

    test('frozen packets require opt-in and five continuous seconds', () async {
      for (var i = 0; i < 7; i++) {
        expect(await residualTick(enabled: false), isFalse);
      }
      for (var i = 0; i <= 5; i++) {
        expect(await residualTick(), i == 5);
      }
    });

    group('checked MP4 with a trickle of media', () {
      int reads = 0;
      setUp(() {
        reads = 0;
      });

      Future<NativeStallEvidence?> sample(
        int i, {
        int? bufferMs,
        int? positionMs,
        bool enabled = true,
        Map<String, Object?> changes = const {},
        Future<String> Function()? read,
      }) {
        now = now.add(const Duration(seconds: 1));
        final end = bufferMs ?? 1000 + i * 25;
        // Real buffer notifications cancel the fast, exact-match check.
        c.clearNativeUnderrun(preserveSlowPackets: true);
        return c.observeNativeStall(
          position: Duration(milliseconds: positionMs ?? 125 + i),
          buffer: Duration(milliseconds: end),
          starved: false,
          allowFrozenPackets: true,
          allowSlowPackets: enabled,
          readCache:
              read ??
              () async {
                reads++;
                return jsonEncode({
                  'underrun': true,
                  'idle': false,
                  'eof': false,
                  'eof-cached': false,
                  'fw-bytes': 24000 + i * 256,
                  'cache-duration': (end - 500) / 1000,
                  'total-bytes': 940000 + i * 32768,
                  'cache-end': end / 1000,
                  'reader-pts': 0.5,
                  ...changes,
                });
              },
        );
      }

      Future<void> almostThere() async {
        for (var i = 0; i < 10; i++) {
          expect(await sample(i), isNull);
        }
        expect(c.confirmingNativeUnderrun, isTrue);
      }

      test(
        'near the first frame, require ten full seconds of underflow',
        () async {
          c.noteNativeFrame();
          await almostThere();
          c.resetStallWatchdog(
            position: const Duration(milliseconds: 125),
            grace: const Duration(seconds: 20),
          );
          expect(await sample(10), NativeStallEvidence.slowPackets);
          expect(c.confirmingNativeUnderrun, isFalse);
          expect(reads, 11);
        },
      );

      test(
        'the original five-second check still wins with one read per tick',
        () async {
          for (var i = 0; i <= 5; i++) {
            now = now.add(const Duration(seconds: 1));
            final result = await c.observeNativeStall(
              position: const Duration(milliseconds: 4250),
              buffer: const Duration(milliseconds: 4736),
              starved: true,
              allowFrozenPackets: true,
              allowSlowPackets: true,
              readCache: () async {
                reads++;
                return residual;
              },
            );
            expect(result, i == 5 ? NativeStallEvidence.underrun : null);
          }
          expect(reads, 6);
        },
      );

      test(
        'no spare, missing evidence, end of file or a late read break the window',
        () async {
          for (final changes in <Map<String, Object?>>[
            {'underrun': false},
            {'eof-cached': true},
            {'eof-cached': null},
            {'eof': true},
            {'idle': true},
            {'reader-pts': 0.1},
            {'cache-end': 1.8, 'cache-duration': 1.3},
            {'fw-bytes': 0},
            {'total-bytes': 1},
          ]) {
            await almostThere();
            expect(
              await sample(10, changes: changes),
              isNull,
              reason: '$changes',
            );
            expect(c.confirmingNativeUnderrun, isFalse);
          }
          await almostThere();
          final previous = reads;
          expect(await sample(10, enabled: false), isNull);
          expect(reads, previous);
          await almostThere();
          expect(await sample(10, read: () async => '{'), isNull);
          await almostThere();
          now = now.add(const Duration(seconds: 1));
          expect(await sample(10), isNull);
        },
      );

      test(
        'a growing cache, late burst, moving clock or rewind gets a new window',
        () async {
          for (var i = 0; i <= 10; i++) {
            expect(await sample(i, bufferMs: 1000 + i * 100), isNull);
          }
          await almostThere();
          expect(await sample(10, bufferMs: 1550), isNull);
          await almostThere();
          expect(await sample(10, positionMs: 375), isNull);
          await almostThere();
          expect(await sample(10, positionMs: 100), isNull);
          await almostThere();
          expect(await sample(10, bufferMs: 950), isNull);
        },
      );

      test(
        'a pause, network change, seek or new open invalidates a late result',
        () async {
          await almostThere();
          c.clearNativeUnderrun();
          expect(await sample(10), isNull);
          for (final reset in <void Function()>[
            () => c.clearNativeUnderrun(),
            c.clearMediaLoss,
            c.noteNativeFrame,
            () => c.expectNativeSeek(const Duration(seconds: 30)),
          ]) {
            await almostThere();
            final pending = sample(10);
            reset();
            expect(await pending, isNull);
            expect(c.confirmingNativeUnderrun, isFalse);
          }
          for (var i = 0; i < 12; i++) {
            expect(await sample(i), isNull);
          }
        },
      );
    });

    test('frozen packets match the Android demuxer clock too', () async {
      const android =
          '{"underrun":true,"idle":false,"eof":false,"eof-cached":false,'
          '"fw-bytes":5984,"cache-duration":0.12271,"total-bytes":1031232,'
          '"cache-end":5.24771,"reader-pts":5.125}';
      for (var i = 0; i <= 5; i++) {
        expect(
          await residualTick(sample: android, moved: 500, grew: 511),
          i == 5,
        );
      }
    });

    test(
      'frozen packets reject inconsistent, growing or finished samples',
      () async {
        for (final sample in [
          residual.replaceFirst('2176', '99999'),
          residual.replaceFirst('2176', '0'),
          residual.replaceFirst('0.09288', '0'),
          residual.replaceFirst('0.09288', '0.8'),
          residual.replaceFirst('4.643991', '4.123456'),
          residual.replaceFirst('4.643991', '4.743991'),
          residual.replaceFirst('947584', '2176'),
          residual.replaceFirst('"eof-cached":false,', ''),
          residual.replaceFirst('"eof-cached":false', '"eof-cached":true'),
          residual.replaceFirst('"underrun":true', '"underrun":false'),
        ]) {
          for (var i = 0; i < 7; i++) {
            expect(await residualTick(sample: sample), isFalse, reason: sample);
          }
        }
        for (var i = 0; i < 7; i++) {
          expect(await residualTick(grew: 1000), isFalse);
        }
        for (var i = 0; i < 7; i++) {
          expect(await residualTick(moved: 1000), isFalse);
        }
        for (final sample in [
          '',
          residual.replaceFirst('2176', '2177'),
          residual.replaceFirst('947584', '947585'),
          residual.replaceFirst('0.09288', '0.09289'),
        ]) {
          for (var i = 0; i < 5; i++) {
            expect(await residualTick(), isFalse);
          }
          expect(await residualTick(sample: sample), isFalse);
        }
        for (var i = 0; i < 5; i++) {
          expect(await residualTick(), isFalse);
        }
        final pending = residualTick();
        c.clearMediaLoss();
        expect(await pending, isFalse);
        c.expectNativeSeek(const Duration(seconds: 10));
        for (var i = 0; i < 7; i++) {
          expect(await residualTick(), isFalse);
        }
      },
    );

    Future<void> shortPause() async {
      for (var i = 0; i < 5; i++) {
        expect(await tick(), isFalse);
      }
    }

    test(
      'a frozen reader can retain a positive rate and a stale hint',
      () async {
        await shortPause();
        c.resetStallWatchdog(
          position: const Duration(milliseconds: 9200),
          grace: const Duration(seconds: 20),
        );
        expect(await tick(), isTrue);
        c.noteNativeFrame();
        for (var i = 0; i < 7; i++) {
          expect(await tick(), isFalse);
        }
        expect(await tick(), isTrue);
      },
    );
    test('a periodic tick cannot supersede the deadline sample', () async {
      await shortPause();
      final pending = tick();
      var duplicate = false;
      final second = await c.observeNativeUnderrun(
        position: const Duration(milliseconds: 9200),
        buffer: const Duration(milliseconds: 9300),
        readCache: () async {
          duplicate = true;
          return drained;
        },
      );
      expect(second, isFalse);
      expect(duplicate, isFalse);
      expect(await pending, isTrue);
    });
    test('a seek echo cannot confirm starvation on the old clock', () async {
      const target = Duration(milliseconds: 39200);
      c.expectNativeSeek(target);
      expect(
        c.acceptNativePosition(
          previous: const Duration(milliseconds: 9200),
          incoming: target,
        ),
        isTrue,
      );
      for (var i = 0; i < 8; i++) {
        expect(await tick(moved: 30000), isFalse);
      }
      // HLS may use an unrelated transport timestamp origin.
      expect(
        c.acceptNativePosition(
          previous: target,
          incoming: const Duration(milliseconds: 39500),
        ),
        isTrue,
      );
      for (var i = 0; i < 6; i++) {
        expect(
          await tick(
            moved: 30300,
            grew: 30300,
            state: drained.replaceAll('9.3', '8039.6'),
          ),
          i == 5,
        );
      }
    });
    test(
      'any packet, movement or incomplete sample breaks the streak',
      () async {
        for (final state in [
          '',
          '{',
          '{}',
          drained.replaceFirst('"fw-bytes":0', '"fw-bytes":1'),
          drained.replaceFirst('701408', '701409'),
          drained.replaceFirst('9.3', '9.301'),
          drained.replaceFirst('true', 'false'),
          drained.replaceFirst('"idle":false', '"idle":true'),
          drained.replaceFirst('"eof":false', '"eof":true'),
        ]) {
          await shortPause();
          expect(await tick(state: state), isFalse);
        }
        await shortPause();
        expect(await tick(moved: 1), isFalse);
        await shortPause();
        expect(await tick(grew: 1), isFalse);
        await shortPause();
        now = now.add(const Duration(seconds: 1));
        expect(await tick(), isFalse);
      },
    );
    test(
      'a paused, seeking or retired open cannot finish a pending check',
      () async {
        await shortPause();
        final pending = tick();
        c.clearMediaLoss();
        expect(await pending, isFalse);
        await shortPause();
        c.expectNativeSeek(const Duration(seconds: 30));
        for (var i = 0; i < 6; i++) {
          expect(await tick(), isFalse);
        }
        c.resetNativeTimeline();
        await shortPause();
        final retired = tick();
        c.dispose();
        expect(await retired, isFalse);
      },
    );
  });

  group('an empty drain lookup keeps one device check', () {
    test('a late reserve is checked once if loss is still confirmed', () {
      var now = DateTime.utc(2026);
      final c = PlaybackRecoveryController(now: () => now);
      addTearDown(c.dispose);
      const position = Duration(seconds: 61);
      var pending = true;
      bool tick({bool active = false}) {
        now = now.add(const Duration(seconds: 1));
        final lost = c.mediaUnavailable(starved: !active, position: position);
        return c.claimBackupRefresh(
          needsLookup: () => pending,
          readyAfterLookup: () => lost && !pending,
          position: position,
          buffer: position,
          receivingMedia: active,
        );
      }

      c.noteReadFailure(blocked: true);
      expect(tick(), isTrue); // Start or join discovery.
      expect(tick(), isFalse); // A slow response must not restart it.
      pending = false;
      expect(tick(active: true), isFalse);
      expect(tick(), isFalse);
      expect(tick(), isTrue); // First actual device check.
      c.noteReadFailure(blocked: true);
      expect(tick(), isFalse);
      c.expectNativeSeek(const Duration(seconds: 90));
      expect(tick(), isFalse);
      c.noteReadFailure();
      expect(tick(), isTrue);
      expect(tick(), isFalse);
    });

    for (final reason in ['pause', 'progress', 'expiry', 'single loss']) {
      test('a late result cannot override $reason', () {
        var now = DateTime.utc(2026);
        final c = PlaybackRecoveryController(now: () => now);
        addTearDown(c.dispose);
        c.noteReadFailure(unavailable: true, blocked: reason != 'single loss');
        bool tick(int seconds, {bool pending = false}) {
          final pos = Duration(seconds: seconds);
          final lost = c.mediaUnavailable(starved: true, position: pos);
          return c.claimBackupRefresh(
            position: pos,
            buffer: pos,
            receivingMedia: false,
            needsLookup: () => pending,
            readyAfterLookup: () => lost && !pending,
          );
        }

        expect(tick(61, pending: true), isTrue);
        if (reason == 'pause') {
          c.clearMediaLoss();
        }
        now = now.add(Duration(seconds: reason == 'expiry' ? 9 : 1));
        expect(tick(reason == 'progress' ? 62 : 61), isFalse);
      });
    }
  });

  test('failed media evidence expires and cannot cross seek or open', () {
    var now = DateTime.utc(2026);
    final c = PlaybackRecoveryController(now: () => now);
    addTearDown(c.dispose);
    bool tick(int position, {bool empty = true}) {
      now = now.add(const Duration(seconds: 1));
      return c.mediaUnavailable(
        starved: empty,
        position: Duration(seconds: position),
      );
    }

    c.noteReadFailure(unavailable: true);
    expect(tick(1), isFalse);
    now = now.add(const Duration(seconds: 9));
    c.noteReadFailure(unavailable: true);
    expect(tick(1), isFalse);
    expect(tick(1), isFalse);
    c.noteReadFailure(unavailable: true);
    expect(tick(1), isFalse);
    expect(tick(2), isFalse);
    expect(tick(2, empty: false), isFalse);
    expect(tick(2), isFalse);
    expect(tick(2), isTrue);
    c.expectNativeSeek(const Duration(seconds: 32));
    for (var i = 0; i < 2; i++) {
      expect(tick(32), isFalse);
    }
    c.noteReadFailure(blocked: true);
    expect(tick(32), isFalse);
    c.resetNativeTimeline();
    expect(tick(32), isFalse);
    expect(tick(32), isFalse);
    c.noteReadFailure(blocked: true);
    expect(tick(32), isFalse);
    now = now.add(const Duration(seconds: 9));
    expect(tick(32), isFalse);
  });
  test('an interrupted film prepares a single reserve near buffer drain', () {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    const end = Duration(milliseconds: 2115795);
    // Windows long-play trace: the demuxer reached this point minutes
    // before playback. Checking the backup that early would let it expire.
    bool prepare(int ms, {bool active = false}) =>
        controller.claimBackupRefresh(
          position: Duration(milliseconds: ms),
          buffer: end,
          receivingMedia: active,
        );
    expect(prepare(2108000), isFalse);
    controller.noteReadFailure();
    for (final ms in [1843879, 1904087, 1964295, 2024462, 2084587]) {
      expect(prepare(ms), isFalse);
    }
    expect(prepare(2108000, active: true), isFalse);
    expect(prepare(2108000), isTrue);
    controller.noteReadFailure();
    expect(prepare(2114000), isFalse);
    controller.resetNativeTimeline();
    expect(prepare(2114000), isFalse);
    controller.noteReadFailure();
    expect(prepare(2114000), isTrue);
  });

  group('backup preparation during a failed read', () {
    const position = Duration(minutes: 20);
    late PlaybackRecoveryController controller;
    setUp(() {
      controller = PlaybackRecoveryController();
      addTearDown(controller.dispose);
    });

    for (final rate in [0.5, 1.0, 1.5, 2.0]) {
      test('leaves one full device check at ${rate}x', () {
        final window =
            PlaybackRecoveryController.backupVerificationTimeout +
            PlaybackRecoveryController.stallWatchdogInterval;
        final end = position + window * rate;
        bool claim(Duration at, {bool active = false}) =>
            controller.claimBackupRefresh(
              position: at,
              buffer: end,
              rate: rate,
              receivingMedia: active,
            );

        expect(claim(position), isFalse);
        controller.noteReadFailure();
        expect(claim(position - const Duration(microseconds: 1)), isFalse);
        expect(claim(position, active: true), isFalse);
        expect(claim(position), isTrue);
        expect(claim(end), isFalse);
      });
    }

    test('a speed change adjusts the window without waiting for a timer', () {
      controller.noteReadFailure();
      bool claim(double rate) => controller.claimBackupRefresh(
        position: position,
        buffer: position + const Duration(seconds: 12),
        receivingMedia: false,
        rate: rate,
      );
      expect(claim(double.nan), isFalse);
      expect(claim(1), isFalse);
      expect(claim(2), isTrue);
    });

    test('a growing native buffer defers a probe even without byte stats', () {
      controller.noteReadFailure();
      bool claim(int elapsed, int buffered) => controller.claimBackupRefresh(
        position: position + Duration(seconds: elapsed),
        buffer: position + Duration(seconds: buffered),
        receivingMedia: false,
      );
      expect(claim(0, 9), isFalse);
      expect(claim(2, 10), isFalse);
      expect(claim(3, 11), isFalse);
      expect(claim(4, 11), isTrue);
    });

    test('a fully buffered ending never starts another lookup', () {
      controller.noteReadFailure();
      const end = Duration(minutes: 20, seconds: 4);
      expect(
        controller.claimBackupRefresh(
          position: position,
          buffer: end,
          duration: end,
          receivingMedia: false,
          needsLookup: () => fail('there is nothing left to fetch'),
        ),
        isFalse,
      );
    });
  });

  test('a seek cannot carry an old read failure to another scene', () {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    controller.noteReadFailure();
    controller.expectNativeSeek(const Duration(seconds: 330));
    expect(
      controller.claimBackupRefresh(
        position: const Duration(seconds: 331),
        buffer: const Duration(seconds: 332),
        receivingMedia: false,
      ),
      isFalse,
    );
  });

  for (final verified in [false, true]) {
    test(
      'a growing cache keeps a partial download even with a spare: $verified',
      () {
        var now = DateTime.utc(2026, 12, 16);
        final controller = PlaybackRecoveryController(now: () => now);
        addTearDown(controller.dispose);
        const pos = Duration(milliseconds: 60840);
        controller.resetStallWatchdog(position: pos);
        bool tick(int ahead) {
          now = now.add(const Duration(seconds: 1));
          return controller.shouldRecoverFromStall(
            recoveryBlocked: false,
            hasVerifiedBackup: verified,
            appInForeground: true,
            playing: true,
            buffering: true,
            loading: false,
            playbackFailed: false,
            position: pos,
            duration: const Duration(minutes: 44),
            buffer: pos + Duration(milliseconds: ahead),
          );
        }

        expect(tick(120), isFalse);
        expect(tick(120), isFalse);
        expect(tick(200), isFalse);
        expect(tick(320), isFalse);
        expect(tick(600), isFalse);
        expect(tick(600), isFalse);
        expect(tick(600), isTrue);
      },
    );
  }
  for (final activeUntil in [0, 5, 20]) {
    test('a starved player receives media for $activeUntil seconds', () {
      var now = DateTime.utc(2026, 12, 16);
      final controller = PlaybackRecoveryController(now: () => now);
      addTearDown(controller.dispose);
      const pos = Duration(milliseconds: 125263);
      controller.resetStallWatchdog(position: pos);
      final deadline = (activeUntil + 1).clamp(3, 12);
      for (var second = 1; second <= deadline; second++) {
        now = now.add(const Duration(seconds: 1));
        expect(
          controller.shouldRecoverFromStall(
            recoveryBlocked: false,
            hasVerifiedBackup: true,
            receivingMedia: second <= activeUntil,
            appInForeground: true,
            playing: true,
            buffering: true,
            loading: false,
            playbackFailed: false,
            position: pos,
            duration: const Duration(minutes: 107),
            buffer: pos + const Duration(milliseconds: 120),
          ),
          second == deadline,
        );
      }
    });
  }
  test('a filling public movie gets bounded time to reach mpv resume', () {
    var now = DateTime.utc(2026, 12, 16);
    final controller = PlaybackRecoveryController(now: () => now);
    addTearDown(controller.dispose);
    const pos = Duration(milliseconds: 12700);
    controller.resetStallWatchdog(position: pos);
    // One-second samples from Windows playback, followed by a slow tail
    // to check that the grace period cannot renew itself indefinitely.
    const samples = [
      462,
      700,
      1001,
      1251,
      1486,
      1585,
      1710,
      1827,
      1835,
      1998,
      2044,
      2168,
      2268,
      2368,
      2468,
      2568,
      2668,
      2768,
    ];
    for (final (index, ahead) in samples.indexed) {
      now = now.add(const Duration(seconds: 1));
      expect(
        controller.shouldRecoverFromStall(
          recoveryBlocked: false,
          receivingMedia: true,
          appInForeground: true,
          playing: true,
          buffering: true,
          loading: false,
          playbackFailed: false,
          position: pos,
          duration: const Duration(minutes: 100),
          buffer: pos + Duration(milliseconds: ahead),
        ),
        index == samples.length - 1,
        reason: 'buffered $ahead ms',
      );
    }
  });

  test('continuous cache growth cannot mask a frozen decoder', () {
    var now = DateTime.utc(2026, 12, 16);
    final controller = PlaybackRecoveryController(now: () => now);
    addTearDown(controller.dispose);
    const pos = Duration(seconds: 65);
    controller.resetStallWatchdog(position: pos);
    for (var second = 1; second <= 12; second++) {
      now = now.add(const Duration(seconds: 1));
      expect(
        controller.shouldRecoverFromStall(
          recoveryBlocked: false,
          appInForeground: true,
          playing: true,
          buffering: true,
          loading: false,
          playbackFailed: false,
          position: pos,
          duration: const Duration(minutes: 44),
          buffer: pos + Duration(milliseconds: second * 300),
        ),
        second == 12,
      );
    }
  });

  test(
    'a stitched clip cannot overwrite ten minutes of programme progress',
    () {
      var time = DateTime.utc(2026, 12, 16);
      final controller = PlaybackRecoveryController(now: () => time);
      addTearDown(controller.dispose);
      // Last observed programme clock and subsequent ticks from a public VOD
      // that inserted a separate MPEG-TS timeline at 598.24 seconds.
      const anchor = Duration(milliseconds: 596440);
      controller.resetStallWatchdog(position: anchor);
      bool accept(int ms) => controller.acceptNativePosition(
        previous: anchor,
        incoming: Duration(milliseconds: ms),
      );
      bool recover({bool blocked = false}) => controller.shouldRecoverFromStall(
        recoveryBlocked: blocked,
        appInForeground: true,
        playing: true,
        buffering: false,
        loading: false,
        playbackFailed: false,
        position: anchor,
        duration: const Duration(milliseconds: 2648600),
        buffer: const Duration(milliseconds: 3814),
      );
      expect(accept(0), isFalse);
      expect(recover(), isFalse);
      // A lone out-of-order tick must not cause a restart.
      expect(accept(596480), isTrue);
      expect(accept(25500), isTrue);
      expect(controller.hasTimelineReset, isFalse);
      expect(accept(1480), isFalse);
      time = time.add(const Duration(seconds: 3));
      expect(accept(5000), isFalse);
      expect(recover(blocked: true), isFalse);
      expect(recover(), isFalse);
      time = time.add(const Duration(seconds: 3));
      expect(accept(8240), isFalse);
      expect(recover(), isTrue);
      expect(controller.hasTimelineReset, isTrue);
      expect(recover(), isFalse);
      controller.resetNativeTimeline();
      expect(controller.hasTimelineReset, isFalse);
      expect(accept(596000), isTrue);
    },
  );

  test('a late failure after a seek echo cannot complete the episode', () {
    var time = DateTime.utc(2026);
    final c = PlaybackRecoveryController(now: () => time);
    addTearDown(c.dispose);
    const target = Duration(seconds: 604);
    const end = Duration(seconds: 1420);
    c.expectNativeSeek(target, guardEnd: end);
    expect(
      c.acceptNativePosition(previous: Duration.zero, incoming: target),
      isTrue,
    );
    time = time.add(const Duration(seconds: 21));
    expect(c.failedSeekTarget, isNull);
    c.noteReadFailure(unavailable: true);
    expect(c.failedSeekTarget, target);
    expect(c.acceptNativePosition(previous: target, incoming: end), isFalse);
    bool stalled() =>
        c.mediaUnavailable(starved: true, position: target, singleFile: true);
    expect(c.mediaUnavailable(starved: true, position: target), isFalse);
    expect(stalled(), isFalse);
    time = time.add(const Duration(seconds: 3));
    expect(stalled(), isTrue);
    expect(
      c.acceptNativePosition(
        previous: target,
        incoming: target + const Duration(milliseconds: 600),
      ),
      isTrue,
    );
    expect(c.failedSeekTarget, isNull);
    expect(c.mediaUnavailable(starved: true, position: target), isFalse);
    expect(c.acceptNativePosition(previous: target, incoming: end), isTrue);
  });

  test('a seek failure survives the native echo only until real progress', () {
    var time = DateTime.utc(2026);
    final c = PlaybackRecoveryController(now: () => time);
    addTearDown(c.dispose);
    const target = Duration(minutes: 10);
    const end = Duration(minutes: 24);
    c.expectNativeSeek(target, guardEnd: end);
    c.noteReadFailure(unavailable: true);
    expect(c.failedSeekTarget, target);
    expect(
      c.acceptNativePosition(previous: Duration.zero, incoming: target),
      isTrue,
    );
    expect(c.acceptNativePosition(previous: target, incoming: end), isFalse);
    expect(c.failedSeekTarget, target);
    expect(
      c.acceptNativePosition(
        previous: target,
        incoming: target + const Duration(milliseconds: 300),
      ),
      isTrue,
    );
    expect(c.failedSeekTarget, isNull);
    expect(c.acceptNativePosition(previous: target, incoming: end), isTrue);

    c.expectNativeSeek(target, guardEnd: end);
    c.noteReadFailure();
    expect(c.failedSeekTarget, isNull);
    c.noteReadFailure(blocked: true, trackStarvation: false);
    expect(c.failedSeekTarget, target);
    c.expectNativeSeek(end - const Duration(seconds: 1), guardEnd: end);
    c.noteReadFailure(unavailable: true);
    expect(c.failedSeekTarget, isNull);
    expect(c.acceptNativePosition(previous: target, incoming: end), isTrue);

    c.expectNativeSeek(target, guardEnd: end);
    c.noteReadFailure(unavailable: true);
    time = time.add(const Duration(seconds: 15));
    expect(c.failedSeekTarget, isNull);
    expect(c.acceptNativePosition(previous: target, incoming: end), isTrue);
    c.expectNativeSeek(target, guardEnd: end);
    c.noteReadFailure(unavailable: true);
    c.resetNativeTimeline();
    expect(c.failedSeekTarget, isNull);
  });

  test('key repeats use only the most recent unresolved seek', () {
    var time = DateTime.utc(2026);
    final c = PlaybackRecoveryController(now: () => time);
    addTearDown(c.dispose);
    const from = Duration(seconds: 15);
    const to = Duration(seconds: 25);
    expect(c.hasRecentNativeSeek, isFalse);
    c.expectNativeSeek(to);
    expect(c.hasRecentNativeSeek, isTrue);
    c.acceptNativePosition(previous: from, incoming: to);
    expect(c.hasRecentNativeSeek, isTrue);
    c.acceptNativePosition(
      previous: to,
      incoming: to + const Duration(milliseconds: 250),
    );
    expect(c.hasRecentNativeSeek, isFalse);
    c.expectNativeSeek(to);
    time = time.add(const Duration(seconds: 1));
    expect(c.hasRecentNativeSeek, isFalse);
    c.expectNativeSeek(to);
    c.resetNativeTimeline();
    expect(c.hasRecentNativeSeek, isFalse);
  });

  test(
    'intentional rewinds are accepted without authorising a later reset',
    () {
      var time = DateTime.utc(2026, 12, 16);
      final controller = PlaybackRecoveryController(now: () => time);
      addTearDown(controller.dispose);
      const before = Duration(milliseconds: 596440);
      const target = Duration(seconds: 10);
      bool accept(Duration value) =>
          controller.acceptNativePosition(previous: before, incoming: value);
      controller.expectNativeSeek(target);
      expect(accept(before), isTrue);
      expect(accept(target + const Duration(milliseconds: 360)), isTrue);
      expect(accept(Duration.zero), isFalse);
      controller.expectNativeSeek(Duration.zero);
      expect(accept(Duration.zero), isTrue);
      controller.expectNativeSeek(target);
      time = time.add(const Duration(seconds: 20));
      expect(accept(target), isFalse);
      controller.expectNativeSeek(target);
      controller.resetNativeTimeline();
      expect(accept(target), isFalse);
    },
  );

  for (final verified in [false, true]) {
    test(
      'short starvation bursts use an already verified spare: $verified',
      () {
        var now = DateTime.utc(2026, 12, 16);
        final controller = PlaybackRecoveryController(now: () => now);
        addTearDown(controller.dispose);
        var position = const Duration(seconds: 15);
        controller.resetStallWatchdog(position: position);
        var attempts = 0;
        for (var second = 0; second < 12; second++) {
          now = now.add(const Duration(seconds: 1));
          final buffering = second % 4 < 2;
          if (!buffering) {
            position += const Duration(seconds: 1);
            controller.notePlaybackProgress(position);
          }
          if (controller.shouldRecoverFromStall(
            hasVerifiedBackup: verified,
            recoveryBlocked: false,
            appInForeground: true,
            playing: true,
            buffering: buffering,
            loading: false,
            playbackFailed: false,
            position: position,
            duration: const Duration(minutes: 24),
            buffer: position + const Duration(milliseconds: 400),
          )) {
            expect(controller.lastRecoveryWasRepeatedBuffering, isTrue);
            attempts++;
          }
        }
        expect(attempts, verified ? 1 : 0);
      },
    );
  }
  for (final tickMs in [10, 250, 1000]) {
    test(
      'watchdog distinguishes tiny clock drift from progress: $tickMs ms/s',
      () {
        var now = DateTime.utc(2026, 12, 12);
        final controller = PlaybackRecoveryController(now: () => now);
        addTearDown(controller.dispose);
        var position = const Duration(minutes: 1);
        controller.resetStallWatchdog(position: position);
        var recoveries = 0;
        for (var second = 0; second < 8; second++) {
          now = now.add(const Duration(seconds: 1));
          position += Duration(milliseconds: tickMs);
          controller.notePlaybackProgress(position);
          if (controller.shouldRecoverFromStall(
            recoveryBlocked: false,
            appInForeground: true,
            playing: true,
            buffering: true,
            loading: false,
            playbackFailed: false,
            position: position,
            duration: const Duration(minutes: 20),
            buffer: position,
          )) {
            recoveries++;
          }
        }
        expect(recoveries, tickMs == 10 ? 1 : 0);
      },
    );
  }

  test('pause clears accumulated short-buffering recovery pressure', () {
    var now = DateTime.utc(2026, 11, 3);
    final controller = PlaybackRecoveryController(now: () => now);
    addTearDown(controller.dispose);
    var position = const Duration(seconds: 10);
    bool sample(int second, {bool paused = false}) {
      now = now.add(const Duration(seconds: 1));
      final buffering = second % 5 < 4;
      if (!buffering) {
        position += const Duration(seconds: 1);
        controller.notePlaybackProgress(position);
      }
      return controller.shouldRecoverFromStall(
        recoveryBlocked: paused,
        appInForeground: true,
        playing: !paused,
        buffering: buffering,
        loading: false,
        playbackFailed: false,
        position: position,
        duration: const Duration(minutes: 24),
        buffer: position + const Duration(milliseconds: 500),
      );
    }

    controller.resetStallWatchdog(position: position);
    for (var second = 0; second < 10; second++) {
      expect(sample(second), isFalse);
    }
    expect(sample(10, paused: true), isFalse);
    controller.notePlaybackProgress(position);
    for (var second = 0; second < 8; second++) {
      expect(sample(second), isFalse);
    }
  });

  test(
    'repeated short buffering cannot evade the continuous stall watchdog',
    () {
      var now = DateTime.utc(2026, 11, 3);
      final controller = PlaybackRecoveryController(now: () => now);
      addTearDown(controller.dispose);
      var position = const Duration(seconds: 10);
      controller.resetStallWatchdog(position: position);
      var recovered = false;
      for (var second = 0; second < 20 && !recovered; second++) {
        now = now.add(const Duration(seconds: 1));
        final buffering = second % 5 < 4;
        if (!buffering) {
          position += const Duration(seconds: 1);
          controller.notePlaybackProgress(position);
        }
        recovered = controller.shouldRecoverFromStall(
          recoveryBlocked: false,
          appInForeground: true,
          playing: true,
          buffering: buffering,
          loading: false,
          playbackFailed: false,
          position: position,
          duration: const Duration(minutes: 24),
          buffer: position + const Duration(milliseconds: 500),
        );
      }
      expect(
        recovered,
        isTrue,
        reason:
            'Four-second buffering bursts must not keep a slow route forever',
      );
    },
  );

  test(
    'one short buffering burst followed by steady progress is tolerated',
    () {
      var now = DateTime.utc(2026, 11, 3);
      final controller = PlaybackRecoveryController(now: () => now);
      addTearDown(controller.dispose);
      var position = const Duration(seconds: 10);
      controller.resetStallWatchdog(position: position);
      for (var second = 0; second < 30; second++) {
        now = now.add(const Duration(seconds: 1));
        final buffering = second >= 5 && second < 9;
        if (!buffering) {
          position += const Duration(seconds: 1);
          controller.notePlaybackProgress(position);
        }
        expect(
          controller.shouldRecoverFromStall(
            recoveryBlocked: false,
            appInForeground: true,
            playing: true,
            buffering: buffering,
            loading: false,
            playbackFailed: false,
            position: position,
            duration: const Duration(minutes: 24),
            buffer: position + const Duration(milliseconds: 500),
          ),
          isFalse,
        );
      }
    },
  );

  test('backup and current-line retries replace older recovery work', () async {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    var backupCallbacks = 0;
    var retryCallbacks = 0;

    controller.replaceBackupLookupTimer(
      Timer(const Duration(milliseconds: 5), () => backupCallbacks++),
    );
    controller.replaceBackupLookupTimer(
      Timer(const Duration(milliseconds: 15), () => backupCallbacks++),
    );
    controller.scheduleCurrentLineRetry(
      const Duration(milliseconds: 5),
      () => retryCallbacks++,
    );
    controller.scheduleCurrentLineRetry(
      const Duration(milliseconds: 15),
      () => retryCallbacks++,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(backupCallbacks, 1);
    expect(retryCallbacks, 1);
  });

  test('an error burst shares one deadline and compares video time', () async {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    for (final advanced in [true, false, null]) {
      var calls = 0;
      final checked = Completer<bool?>();
      expect(
        controller.observeNativeError(
          delay: Duration.zero,
          readVideoTime: () async {
            calls++;
            if (advanced == null) throw UnsupportedError('no video time');
            return Duration(seconds: advanced ? calls : 1);
          },
          onCheck: checked.complete,
        ),
        isTrue,
      );
      expect(
        controller.observeNativeError(
          delay: Duration.zero,
          readVideoTime: () async => Duration.zero,
          onCheck: (_) => fail('replaced first error'),
        ),
        isFalse,
      );
      expect(await checked.future, advanced);
      expect(calls, 2);
    }
  });

  test('retiring an open invalidates pending native video samples', () async {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    final last = Completer<Duration>();
    final sampling = Completer<void>();
    var calls = 0;
    controller.observeNativeError(
      delay: Duration.zero,
      readVideoTime: () async {
        if (++calls == 1) return Duration.zero;
        sampling.complete();
        return last.future;
      },
      onCheck: (_) => fail('late sample from another open'),
    );
    await sampling.future;
    controller.cancelNativeErrorObservation();
    final checked = Completer<bool?>();
    controller.observeNativeError(
      delay: Duration.zero,
      readVideoTime: () async => const Duration(seconds: 10),
      onCheck: checked.complete,
    );
    last.complete(const Duration(seconds: 1));
    expect(await checked.future, isFalse);
  });

  test('dispose cancels every recovery callback', () async {
    final controller = PlaybackRecoveryController();
    var callbacks = 0;
    controller.startStallWatchdog(
      const Duration(milliseconds: 5),
      () => callbacks++,
    );
    controller.replaceBackupLookupTimer(
      Timer(const Duration(milliseconds: 5), () => callbacks++),
    );
    controller.scheduleCurrentLineRetry(
      const Duration(milliseconds: 5),
      () => callbacks++,
    );
    controller.observeNativeError(
      delay: const Duration(milliseconds: 5),
      readVideoTime: () async => Duration.zero,
      onCheck: (_) => callbacks++,
    );

    controller.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(controller.isDisposed, isTrue);
    expect(controller.backupLookupTimer, isNull);
    expect(callbacks, 0);
  });

  test('stall recovery owns progress timing, grace and cooldown', () {
    var now = DateTime.utc(2026, 1, 1);
    final controller = PlaybackRecoveryController(now: () => now);
    addTearDown(controller.dispose);
    controller.resetStallWatchdog(
      position: const Duration(minutes: 1),
      grace: const Duration(seconds: 5),
    );

    now = now.add(const Duration(seconds: 4));
    expect(
      controller.shouldRecoverFromStall(
        recoveryBlocked: false,
        appInForeground: true,
        playing: true,
        buffering: true,
        loading: false,
        playbackFailed: false,
        position: const Duration(minutes: 1),
        duration: const Duration(minutes: 20),
        buffer: const Duration(minutes: 1, seconds: 1),
      ),
      isFalse,
    );

    now = now.add(const Duration(seconds: 8));
    expect(
      controller.shouldRecoverFromStall(
        recoveryBlocked: false,
        appInForeground: true,
        playing: true,
        buffering: true,
        loading: false,
        playbackFailed: false,
        position: const Duration(minutes: 1),
        duration: const Duration(minutes: 20),
        buffer: const Duration(minutes: 1, seconds: 1),
      ),
      isTrue,
    );

    now = now.add(const Duration(seconds: 1));
    expect(
      controller.shouldRecoverFromStall(
        recoveryBlocked: false,
        appInForeground: true,
        playing: true,
        buffering: true,
        loading: false,
        playbackFailed: false,
        position: const Duration(minutes: 1),
        duration: const Duration(minutes: 20),
        buffer: const Duration(minutes: 1, seconds: 1),
      ),
      isFalse,
    );
  });

  test('a blocked recovery never triggers while the user pause is active', () {
    var now = DateTime.utc(2026, 1, 1);
    final controller = PlaybackRecoveryController(now: () => now);
    addTearDown(controller.dispose);
    controller.resetStallWatchdog(position: const Duration(minutes: 2));
    now = now.add(const Duration(minutes: 1));

    expect(
      controller.shouldRecoverFromStall(
        recoveryBlocked: true,
        appInForeground: true,
        playing: true,
        buffering: true,
        loading: false,
        playbackFailed: false,
        position: const Duration(minutes: 2),
        duration: const Duration(minutes: 20),
        buffer: const Duration(minutes: 2),
      ),
      isFalse,
    );
  });

  test('queued recovery keeps the new manual selection epoch', () async {
    final controller = PlaybackRecoveryController();
    final oldVerification = Completer<void>();
    addTearDown(() {
      controller.dispose();
      if (!oldVerification.isCompleted) oldVerification.complete();
    });
    var epoch = 0;
    final oldEpoch = epoch;
    var oldAttempts = 0;
    final recoveredPositions = <Duration>[];
    final running = controller.runAutoSwitch(
      attempt: (_) async {
        oldAttempts++;
        if (oldEpoch != epoch) return;
        await oldVerification.future;
        if (oldEpoch != epoch) return;
        fail('The old automatic open must lose ownership after selection');
      },
    );
    expect(controller.isAutoSwitching, isTrue);

    // PlayerPage's manual selection invalidates the old epoch and pending work.
    epoch++;
    controller.clearPendingAutoSwitch();
    final selectedEpoch = epoch;
    // The manually selected line fails before the old verification completes.
    await controller.runAutoSwitch(
      resumePosition: const Duration(seconds: 37),
      attempt: (position) async {
        if (selectedEpoch != epoch) return;
        recoveredPositions.add(position);
      },
    );
    expect(recoveredPositions, isEmpty);
    oldVerification.complete();
    await running;
    await Future<void>.delayed(Duration.zero);

    expect(
      recoveredPositions,
      [const Duration(seconds: 37)],
      reason: 'Retry the new selection, not the old epoch-bound closure',
    );
    expect(oldAttempts, 1);
    expect(controller.isAutoSwitching, isFalse);
  });

  test(
    'concurrent auto switches use latest attempt at furthest position',
    () async {
      final controller = PlaybackRecoveryController();
      addTearDown(controller.dispose);
      final firstAttempt = Completer<void>();
      final attempts = <({String owner, Duration position})>[];

      final running = controller.runAutoSwitch(
        resumePosition: const Duration(minutes: 1),
        attempt: (position) {
          attempts.add((owner: 'active', position: position));
          return firstAttempt.future;
        },
      );
      await controller.runAutoSwitch(
        resumePosition: const Duration(minutes: 3),
        attempt: (position) async =>
            attempts.add((owner: 'superseded', position: position)),
      );
      await controller.runAutoSwitch(
        resumePosition: const Duration(minutes: 2),
        attempt: (position) async =>
            attempts.add((owner: 'latest', position: position)),
      );
      firstAttempt.complete();
      await running;
      await Future<void>.delayed(Duration.zero);

      expect(attempts, [
        (owner: 'active', position: const Duration(minutes: 1)),
        (owner: 'latest', position: const Duration(minutes: 3)),
      ]);
      expect(controller.isAutoSwitching, isFalse);
    },
  );

  for (final cleanup in ['clear', 'dispose']) {
    test(
      '$cleanup cancels pending recovery after the active attempt finishes',
      () async {
        final controller = PlaybackRecoveryController();
        addTearDown(controller.dispose);
        final firstAttempt = Completer<void>();
        var pendingCalls = 0;
        final running = controller.runAutoSwitch(
          attempt: (_) => firstAttempt.future,
        );
        await controller.runAutoSwitch(
          resumePosition: const Duration(seconds: 23),
          attempt: (_) async => pendingCalls++,
        );
        // Both continuations observe completion before the queued retry is drained.
        final cleared = firstAttempt.future.then((_) {
          expect(controller.isAutoSwitching, isFalse);
          if (cleanup == 'dispose') {
            controller.dispose();
          } else {
            controller.clearPendingAutoSwitch();
          }
        });
        firstAttempt.complete();
        await cleared;
        await running;
        await Future<void>.delayed(Duration.zero);

        expect(pendingCalls, 0);
        expect(controller.isAutoSwitching, isFalse);
        expect(controller.isDisposed, cleanup == 'dispose');
      },
    );
  }

  for (final replaceBeforeCompletion in [false, true]) {
    test(
      'clear resets callback and position replacement=$replaceBeforeCompletion',
      () async {
        final controller = PlaybackRecoveryController();
        addTearDown(controller.dispose);
        final firstAttempt = Completer<void>();
        final positions = <Duration>[];
        var cancelledCalls = 0;
        final running = controller.runAutoSwitch(
          attempt: (_) => firstAttempt.future,
        );
        await controller.runAutoSwitch(
          resumePosition: const Duration(minutes: 9),
          attempt: (_) async => cancelledCalls++,
        );
        controller.clearPendingAutoSwitch();
        if (replaceBeforeCompletion) {
          await controller.runAutoSwitch(
            attempt: (position) async => positions.add(position),
          );
        }
        firstAttempt.complete();
        await running;
        await Future<void>.delayed(Duration.zero);
        if (!replaceBeforeCompletion) {
          expect(positions, isEmpty);
          await controller.runAutoSwitch(
            attempt: (position) async => positions.add(position),
          );
        }

        expect(cancelledCalls, 0);
        expect(positions, [Duration.zero]);
        expect(controller.isAutoSwitching, isFalse);
      },
    );
  }

  test('stall watchdog reset does not discard pending recovery', () async {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    final firstAttempt = Completer<void>();
    final positions = <Duration>[];
    final running = controller.runAutoSwitch(
      attempt: (_) => firstAttempt.future,
    );
    await controller.runAutoSwitch(
      resumePosition: const Duration(seconds: 13),
      attempt: (position) async => positions.add(position),
    );
    controller.resetStallWatchdog(position: const Duration(seconds: 4));
    firstAttempt.complete();
    await running;
    await Future<void>.delayed(Duration.zero);

    expect(positions, [const Duration(seconds: 13)]);
    expect(controller.isAutoSwitching, isFalse);
  });

  test('active failure still drains the latest pending recovery', () async {
    final controller = PlaybackRecoveryController();
    addTearDown(controller.dispose);
    final firstAttempt = Completer<void>();
    final positions = <Duration>[];
    final running = controller.runAutoSwitch(
      attempt: (_) => firstAttempt.future,
    );
    final failure = expectLater(running, throwsStateError);
    await controller.runAutoSwitch(
      resumePosition: const Duration(seconds: 29),
      attempt: (position) async => positions.add(position),
    );
    firstAttempt.completeError(StateError('old verification failed'));
    await failure;
    await Future<void>.delayed(Duration.zero);

    expect(positions, [const Duration(seconds: 29)]);
    expect(controller.isAutoSwitching, isFalse);
  });

  test(
    'a new active request supersedes an undrained pending callback',
    () async {
      final controller = PlaybackRecoveryController();
      final firstAttempt = Completer<void>();
      final manualAttempt = Completer<void>();
      addTearDown(() {
        controller.dispose();
        if (!firstAttempt.isCompleted) firstAttempt.complete();
        if (!manualAttempt.isCompleted) manualAttempt.complete();
      });
      var oldPendingCalls = 0;
      var manualCalls = 0;
      final running = controller.runAutoSwitch(
        attempt: (_) => firstAttempt.future,
      );
      await controller.runAutoSwitch(attempt: (_) async => oldPendingCalls++);
      late Future<void> manual;
      final takeover = firstAttempt.future.then((_) {
        expect(controller.isAutoSwitching, isFalse);
        manual = controller.runAutoSwitch(
          attempt: (_) {
            manualCalls++;
            return manualAttempt.future;
          },
        );
      });
      firstAttempt.complete();
      await takeover;
      await running;
      await Future<void>.delayed(Duration.zero);
      expect(controller.isAutoSwitching, isTrue);
      expect(oldPendingCalls, 0);
      manualAttempt.complete();
      await manual;
      await Future<void>.delayed(Duration.zero);

      expect(oldPendingCalls, 0);
      expect(manualCalls, 1);
      expect(controller.isAutoSwitching, isFalse);
    },
  );

  for (final latestPosition in <Duration?>[
    null,
    const Duration(seconds: -1),
    const Duration(seconds: 2),
  ]) {
    test(
      'latest position $latestPosition retains the furthest queued position',
      () async {
        final controller = PlaybackRecoveryController();
        addTearDown(controller.dispose);
        final firstAttempt = Completer<void>();
        final positions = <Duration>[];
        final running = controller.runAutoSwitch(
          attempt: (_) => firstAttempt.future,
        );
        await controller.runAutoSwitch(
          resumePosition: const Duration(seconds: 19),
          attempt: (_) async => fail('This pending callback was superseded'),
        );
        await controller.runAutoSwitch(
          resumePosition: latestPosition,
          attempt: (position) async => positions.add(position),
        );
        firstAttempt.complete();
        await running;
        await Future<void>.delayed(Duration.zero);

        expect(positions, [const Duration(seconds: 19)]);
        expect(controller.isAutoSwitching, isFalse);
      },
    );
  }

  test('dispose prevents queued auto switch retries', () async {
    final controller = PlaybackRecoveryController();
    final firstAttempt = Completer<void>();
    var attempts = 0;
    final running = controller.runAutoSwitch(
      attempt: (_) {
        attempts++;
        return firstAttempt.future;
      },
    );
    await controller.runAutoSwitch(
      resumePosition: const Duration(minutes: 1),
      attempt: (_) async => attempts++,
    );
    controller.dispose();
    firstAttempt.complete();
    await running;
    await Future<void>.delayed(Duration.zero);

    expect(attempts, 1);
  });
}
