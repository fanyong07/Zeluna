part of '../production_episode_switching_test.dart';

// The live test binding can leave lifecycleState null on Windows even while
// the window is active. Observe the actual window without changing focus.
final class _PlaybackWindowFocus with WindowListener {
  bool? active;
  bool? visible;

  Future<void> start() async {
    windowManager.addListener(this);
    try {
      final initial = await windowManager.isFocused().timeout(
        const Duration(seconds: 1),
      );
      active ??= initial;
    } catch (_) {
      // No focus measurement is different from a background interval.
    }
    await measureVisibility();
  }

  Future<void> measureVisibility() async {
    try {
      final values = await Future.wait([
        windowManager.isVisible(),
        windowManager.isMinimized(),
      ]).timeout(const Duration(seconds: 1));
      visible = values.first && !values.last;
    } catch (_) {
      visible = null;
    }
  }

  @override
  void onWindowFocus() => active = true;

  @override
  void onWindowBlur() => active = false;

  @override
  void onWindowMinimize() => visible = false;

  @override
  void onWindowRestore() => visible = true;
}

/// Keep observing after a recovery. A working backup is useful evidence but
/// cannot turn a disrupted viewing session into uninterrupted playback.
extension _LiveContinuity on _LiveRun {
  Future<void> fromTail(int first) async {
    episode(first + 1);
    await prove(first, seconds: 12);
    expect(player.state.duration.inSeconds, inInclusiveRange(1000, 5400));
    await seekFromBar(first, 98);
    final serialBefore = serial();
    final stop = player.state.duration.inMilliseconds;
    report({
      'tail_only': true,
      'remaining_ms': stop - player.state.position.inMilliseconds,
    });
    stalls = bufferingMs = 0;
    sampling = true;
    try {
      await until('tail_eof', () => completedOpen != null, seconds: 145);
    } finally {
      sampling = false;
    }
    expect(completedOpen!.serial, serialBefore);
    expect((completionPosition! - stop).abs(), lessThan(2500));
    report({'tail_signal_count': stalls, 'tail_buffer_ms': bufferingMs});
    expect(stalls, lessThanOrEqualTo(1));
    expect(bufferingMs, lessThan(100));
    if (stalls == 1) {
      expect(lastTerminalPosition, completionPosition);
      expect(lastTerminalAt, isNotNull);
      expect((completionAt! - lastTerminalAt!).abs(), lessThan(100));
    }
    expect(sampledStalls, 0);
    await verifyAutoNext(first, seconds: 10);
  }

  Future<void> verifyAutoNext(int previous, {int seconds = 90}) async {
    stage = 'auto_next';
    final endAt = completionAt!;
    opened = completedOpen!.serial;
    frameCount = 1;
    await prove(previous + 1, seconds: seconds);
    final transition = started + firstFrame! - endAt;
    report({
      'auto_next_ms': transition,
      'next_sample_s': seconds,
      'from': previous,
      'to': previous + 1,
      'taps': switches,
      'stall_count': stalls,
      'opens': opens,
    });
    expect(transition, greaterThanOrEqualTo(0));
    expect(account.decodedEpisodes, [
      episode(previous).id,
      episode(previous + 1).id,
    ]);
    expect(
      [opens, switches, autoSwitches, failures, errors, stalls],
      [2, 0, 0, 0, 0, 0],
    );
  }

  Future<void> watchThrough(int target, {required int? seconds}) async {
    await until(
      'watch_start',
      () =>
          firstFrame != null &&
          current(target) &&
          player.state.playing &&
          !player.state.buffering &&
          player.state.duration.inSeconds > 0,
      seconds: 75,
    );
    checkEpisodeLength(target);
    final duration = player.state.duration.inMilliseconds;
    final goal = seconds == null ? duration : seconds * 1000;
    expect(goal, inInclusiveRange(60000, duration));
    expect(duration, lessThanOrEqualTo(10800000));
    expect(player.state.volume, 0);
    expect(player.platform, isA<NativePlayer>());
    expect(find.byType(Video), findsWidgets);
    final start = now;
    final startupMs = firstFrame;
    var lastTick = start;
    var unfocusedMs = 0;
    var unknownFocusMs = 0;
    var hiddenMs = 0;
    var unknownVisibilityMs = 0;
    final offset = player.state.position.inMilliseconds;
    expect(offset, lessThan(5000));
    stage = 'watching';
    sampling = true;
    var lastChange = start;
    var previous = offset;
    var sampleAt = start;
    var serialSeen = serial();
    final startSerial = serialSeen;
    var frozen = 0;
    var longest = 0;
    var jumps = 0;
    var anchorAt = start;
    var anchorPosition = offset;
    var maxClockLead = 0;
    var changes = 0;
    var staticSamples = 0;
    var repeatedPictures = 0;
    // Audio can keep advancing behind a frozen picture. The bundled Windows
    // mpv has no video-pts property. Compare actual decoded pixels (Android
    // surface frame counts on mobile) independently of the playback clock.
    final native = player.platform! as NativePlayer;
    var lastPictureChange = start;
    var longestStaticMs = 0;
    var syncSamples = 0;
    var audioSamples = 0;
    var audioChanges = 0;
    int? previousAudioMs;
    var maxDriftMs = 0;
    var driftSamples = 0;
    var consecutiveDrift = 0;
    var longestDrift = 0;
    int? droppedFrames;
    int? droppedDuringDecode;
    Future<num?> metric(String key) async {
      try {
        final raw = await native
            .getProperty(key)
            .timeout(const Duration(milliseconds: 300));
        final value = num.tryParse(raw);
        if (value != null && value.isFinite) return value;
      } catch (_) {
        // These properties are optional on older mpv builds.
      }
      return null;
    }

    Future<void> readFrameCounters() async {
      final output = await metric('frame-drop-count');
      final decode = await metric('decoder-frame-drop-count');
      droppedFrames = output?.toInt() ?? droppedFrames;
      droppedDuringDecode = decode?.toInt() ?? droppedDuringDecode;
      final sync = await metric('avsync');
      final audio = await metric('audio-pts');
      if (audio != null) {
        final current = (audio * 1000).round();
        if (previousAudioMs != null && current > previousAudioMs!) {
          audioChanges++;
        }
        previousAudioMs = current;
      }
      if ((player.state.audioParams.sampleRate ?? 0) > 0) audioSamples++;
      if (sync != null) {
        final drift = (sync.abs() * 1000).round();
        syncSamples++;
        if (drift > maxDriftMs) maxDriftMs = drift;
        if (drift > 250) {
          driftSamples++;
          consecutiveDrift++;
          if (consecutiveDrift > longestDrift) longestDrift = consecutiveDrift;
        } else {
          consecutiveDrift = 0;
        }
      }
    }

    final networkTimeout = await metric('network-timeout');
    var retries = 0;
    var verifiedEnd = false;
    var terminalSignals = 0;
    const tickMs = 240;
    var nextReport = start + 60000;
    const pictureInterval = int.fromEnvironment(
      'ZELUNA_LIVE_FRAME_SAMPLE_MS',
      defaultValue: 3200,
    );
    expect(pictureInterval, inInclusiveRange(1000, 10000));
    var nextPicture = start + pictureInterval;
    var image = await picture();
    final startOpens = opens;
    final focus = _PlaybackWindowFocus();
    await focus.start();
    void summary(bool done) {
      report({
        'watch': done ? 'final' : 'sample',
        'goal_ms': goal,
        'duration_ms': duration,
        'first_ms': startupMs,
        'watch_episode': target,
        'auto_next_enabled': account.autoNext,
        'unfocused_ms': unfocusedMs,
        'unknown_focus_ms': unknownFocusMs,
        'hidden_ms': hiddenMs,
        'unknown_visibility_ms': unknownVisibilityMs,
        'wall_ms': now - start,
        'position_ms': previous,
        'start_ms': offset,
        'network_timeout_s': ?networkTimeout,
        'clock_gaps': frozen,
        'longest_gap_ms': longest,
        'jumps': jumps,
        'max_clock_lead_ms': maxClockLead,
        'reopens': retries,
        'serial_changes': (completedOpen?.serial ?? serial()) - startSerial,
        'auto_switches': autoSwitches,
        'native_errors': errors,
        'failures': failures,
        'stall_count': stalls,
        'terminal_signals': terminalSignals,
        'terminal_ms': terminalSignals == 1 ? lastTerminalSignal : 0,
        if (completionAt != null && lastTerminalAt != null)
          'eof_delta_ms': completionAt! - lastTerminalAt!,
        if (completionPosition != null)
          'eof_remaining_ms': duration - completionPosition!,
        'stall_ms':
            bufferingMs + (bufferingAt == null ? 0 : now - bufferingAt!),
        'changed_frames': changes,
        'same_frames': staticSamples,
        'video_samples': 1 + changes + staticSamples,
        'longest_static_ms': longestStaticMs,
        'avsync_samples': syncSamples,
        'audio_samples': audioSamples,
        'audio_advances': audioChanges,
        'avsync_max_ms': maxDriftMs,
        'avsync_over_250ms': driftSamples,
        'longest_drift_run': longestDrift,
        'output_drops': ?droppedFrames,
        'decode_drops': ?droppedDuringDecode,
        'buffer_ms': player.state.buffer.inMilliseconds,
        'height': player.state.videoParams.h,
        'complete': verifiedEnd,
        ...(completedOpen?.route ?? routeInfo()),
      });
    }

    try {
      summary(false);
      while (true) {
        await tick(tickMs);
        if (focus.active == null) {
          unknownFocusMs += now - lastTick;
        } else if (focus.active == false) {
          unfocusedMs += now - lastTick;
        }
        if (focus.visible == null) {
          unknownVisibilityMs += now - lastTick;
        } else if (focus.visible == false) {
          hiddenMs += now - lastTick;
        }
        lastTick = now;
        final elapsed = now - start;
        final finished = completedOpen;
        final pos = finished == null
            ? player.state.position.inMilliseconds
            : completionPosition!;
        final gap = now - lastChange;
        if (gap > longest) longest = gap;
        retries = (finished?.opens ?? opens) - startOpens;
        if ((requested != target &&
                !(finished != null && requested == target + 1)) ||
            account.conflictingMedia) {
          throw StateError('episode_changed');
        }
        if (finished != null ||
            player.state.completed && serial() == serialSeen) {
          if (pos > previous) previous = pos;
          verifiedEnd = (previous - duration).abs() < 2500;
          // mpv can pulse buffering for a few ms while emitting EOF on the
          // last frame. Keep raw counts and times. Require the native EOF
          // event itself within 100 ms at the exact same position as both
          // edges, within one sampling tick of the reported duration.
          if (verifiedEnd &&
              completionAt != null &&
              completionPosition == lastTerminalPosition &&
              completionPosition == pos &&
              (duration - pos).abs() <= tickMs &&
              lastTerminalAt != null &&
              (completionAt! - lastTerminalAt!).abs() < 100 &&
              bufferingAt == null) {
            terminalSignals = 1;
          }
          break;
        }
        if (gap >= 75000 || elapsed > goal + 480000) {
          throw TimeoutException('continuous_playback_stalled');
        }
        if (current(target) && player.state.playing && pos > 0) {
          final delta = pos - previous;
          // Several small advances on the two sides of a failed segment
          // can add up to a visible cut even though no single tick is long.
          // Also measure drift across short windows of normal-speed playback.
          final lead = pos - anchorPosition - (now - anchorAt);
          if (lead > maxClockLead) maxClockLead = lead;
          if (delta < -1500 || delta > now - sampleAt + 1000 || lead > 1000) {
            jumps++;
            report({
              'jump_at_ms': previous,
              'delta_ms': delta,
              'lead_ms': lead,
              'serial': serial(),
            });
            anchorAt = now;
            anchorPosition = pos;
          } else if (now - anchorAt >= 12000 || lead < -1000) {
            anchorAt = now;
            anchorPosition = pos;
          }
          if (delta > 0) {
            if (gap >= 1500) {
              frozen++;
              report({
                'clock_gap_ms': gap,
                'at_ms': previous,
                'lifecycle': binding.lifecycleState?.name,
                'window_active': focus.active,
                'serial': serial(),
              });
            }
            lastChange = now;
          }
          previous = pos;
          sampleAt = now;
          serialSeen = serial();
          if (now >= nextPicture && !player.state.buffering) {
            await readFrameCounters();
            final frame = await picture();
            if (frame == image) {
              staticSamples++;
              repeatedPictures++;
              final still = now - lastPictureChange;
              if (still > longestStaticMs) longestStaticMs = still;
              // Animation and credits can intentionally hold a still image.
              // Report the entire run; abort only on a sustained freeze.
              if (repeatedPictures >= 2 && still >= 60000) {
                throw StateError('picture_frozen');
              }
            } else {
              changes++;
              repeatedPictures = 0;
              lastPictureChange = now;
            }
            image = frame;
            nextPicture = now + pictureInterval;
          }
          if (seconds != null &&
              pos - offset >= goal &&
              elapsed >= goal - 1000 &&
              !player.state.buffering) {
            verifiedEnd = true;
            break;
          }
        }
        if (now >= nextReport) {
          summary(false);
          nextReport = now + 60000;
          await focus.measureVisibility();
        }
      }
    } finally {
      windowManager.removeListener(focus);
      sampling = false;
      if (!player.state.completed && completedOpen == null) {
        await readFrameCounters();
      }
      summary(true);
    }
    expect(verifiedEnd, isTrue);
    // Capture actual opens independently of the bounded diagnostic log.
    expect(completedOpen?.serial ?? serial(), startSerial);
    expect(now - start, greaterThanOrEqualTo(goal - offset - 3000));
    expect(changes, greaterThanOrEqualTo(goal ~/ 40000));
    // A muted player still needs to decode the programme's audio. Missing
    // timing information is not evidence of perfect A/V synchronisation.
    final minimum = goal ~/ 40000;
    expect(audioSamples, greaterThanOrEqualTo(minimum));
    expect(syncSamples, greaterThanOrEqualTo(minimum));
    expect(longestDrift, lessThan(2));
    expect(
      [
        completedOpen?.opens ?? opens,
        retries,
        autoSwitches,
        failures,
        errors,
        jumps,
        frozen,
        stalls - terminalSignals,
      ],
      [1, 0, 0, 0, 0, 0, 0, 0],
    );
  }
}
