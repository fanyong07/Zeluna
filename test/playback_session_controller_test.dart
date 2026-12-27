import 'package:flutter/foundation.dart' show debugPrint;
import 'package:anime/src/player/session/playback_session_controller.dart';
import 'package:anime/src/player/session/playback_session_event.dart';
import 'package:anime/src/player/session/playback_session_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'state machine explores all event types to depth eight',
    _checkAllOrders,
  );

  test(
    'no frame means no completion even after a native play and buffer pulse',
    () {
      final controller = PlaybackSessionController(episodeId: 1);
      addTearDown(controller.dispose);
      final serial = controller.beginOpen('a');
      for (final event in [
        PlaybackSessionEvent.playbackStateChanged(true),
        PlaybackSessionEvent.bufferingStarted(),
        PlaybackSessionEvent.bufferingEnded(),
      ]) {
        controller.dispatch(event, generation: serial);
      }
      expect(
        controller.dispatch(
          PlaybackSessionEvent.playbackEnded(),
          generation: serial,
        ),
        isFalse,
      );
      expect(controller.state.mediaPhase, PlaybackSessionPhase.opening);
      expect(
        controller.dispatch(
          PlaybackSessionEvent.firstFrame('a'),
          generation: serial,
        ),
        isTrue,
      );
      expect(
        controller.dispatch(
          PlaybackSessionEvent.firstFrame('a'),
          generation: serial,
        ),
        isFalse,
      );
      expect(
        controller.dispatch(
          PlaybackSessionEvent.playbackEnded(),
          generation: serial,
        ),
        isTrue,
      );
    },
  );

  test('a failed attempt with an alternative cannot end or revive itself', () {
    final c = PlaybackSessionController(episodeId: 1);
    addTearDown(c.dispose);
    c.beginOpen('a');
    c.dispatch(PlaybackSessionEvent.firstFrame('a'));
    c.dispatch(PlaybackSessionEvent.lineFailed('a', hasAlternative: true));
    final recovery = c.state;
    for (final e in [
      PlaybackSessionEvent.playbackEnded(),
      PlaybackSessionEvent.playbackStateChanged(true),
      PlaybackSessionEvent.bufferingStarted(),
      PlaybackSessionEvent.bufferingEnded(),
      PlaybackSessionEvent.firstFrame('a'),
    ]) {
      expect(c.dispatch(e), isFalse, reason: e.type.name);
      expect(c.state, same(recovery));
    }
  });

  test(
    'reopening the same line invalidates callbacks, including A to B to A',
    () {
      final player = PlaybackSessionController(episodeId: 9);
      addTearDown(player.dispose);
      final old = player.beginOpen('identical-id');
      player.dispatch(PlaybackSessionEvent.episodeChanged(10));
      player.dispatch(PlaybackSessionEvent.episodeChanged(9));
      final retry = player.beginOpen('identical-id');
      expect(retry, greaterThan(old));
      final pending = player.state;
      for (final signal in [
        PlaybackSessionEvent.firstFrame('identical-id'),
        PlaybackSessionEvent.lineFailed('identical-id', hasAlternative: true),
        PlaybackSessionEvent.playbackEnded(),
        PlaybackSessionEvent.hardTimeout(hasAlternative: false),
        PlaybackSessionEvent.bufferingStarted(),
      ]) {
        expect(player.dispatch(signal, generation: old), isFalse);
        expect(player.state, same(pending));
      }
      expect(
        player.dispatch(
          PlaybackSessionEvent.firstFrame('identical-id'),
          generation: retry,
        ),
        isTrue,
      );
      expect(player.state.phase, PlaybackSessionPhase.playing);
    },
  );
  test('a late discovery cannot replace an active line or reset its phase', () {
    final player = PlaybackSessionController(episodeId: 41);
    addTearDown(player.dispose);
    player.dispatch(PlaybackSessionEvent.openRequested('a'));
    player.dispatch(PlaybackSessionEvent.firstFrame('a'));
    player.dispatch(PlaybackSessionEvent.lookupStarted());
    player.dispatch(PlaybackSessionEvent.lineDiscovered('b'));
    player.dispatch(PlaybackSessionEvent.lineVerified('b'));
    expect(player.state.lineId, 'a');
    expect(player.state.phase, PlaybackSessionPhase.playing);
  });

  test(
    'late frame, error or EOF cannot displace a different requested line',
    () {
      final player = PlaybackSessionController(episodeId: 41);
      addTearDown(player.dispose);
      player.dispatch(PlaybackSessionEvent.openRequested('a'));
      player.dispatch(PlaybackSessionEvent.openRequested('b'));
      expect(player.dispatch(PlaybackSessionEvent.firstFrame('a')), isFalse);
      expect(
        player.dispatch(
          PlaybackSessionEvent.lineFailed('a', hasAlternative: false),
        ),
        isFalse,
      );
      expect(player.state.lineId, 'b');
      expect(player.state.phase, PlaybackSessionPhase.opening);
    },
  );

  test(
    'ended and failed attempts ignore late media signals until a new open',
    () {
      for (final terminal in [
        PlaybackSessionEvent.playbackEnded(),
        PlaybackSessionEvent.mediaError('codec', hasAlternative: false),
      ]) {
        final player = PlaybackSessionController(episodeId: 41);
        addTearDown(player.dispose);
        player.dispatch(PlaybackSessionEvent.openRequested('a'));
        expect(player.dispatch(PlaybackSessionEvent.firstFrame('a')), isTrue);
        expect(player.dispatch(terminal), isTrue);
        final ended = player.state;
        expect(ended.isTerminal, isTrue);
        for (final event in [
          PlaybackSessionEvent.firstFrame('a'),
          PlaybackSessionEvent.playbackStateChanged(true),
          PlaybackSessionEvent.bufferingStarted(),
          PlaybackSessionEvent.bufferingEnded(),
          PlaybackSessionEvent.playbackEnded(),
        ]) {
          expect(player.dispatch(event), isFalse);
          expect(player.state, same(ended));
        }
        expect(
          player.dispatch(PlaybackSessionEvent.openRequested('b')),
          isTrue,
        );
      }
    },
  );

  test('media events during a lifecycle pause restore only on resume', () {
    final player = PlaybackSessionController(episodeId: 41);
    addTearDown(player.dispose);
    player.dispatch(PlaybackSessionEvent.openRequested('a'));
    player.dispatch(PlaybackSessionEvent.applicationPaused());
    player.dispatch(PlaybackSessionEvent.firstFrame('a'));
    expect(player.state.phase, PlaybackSessionPhase.paused);
    player.dispatch(PlaybackSessionEvent.applicationResumed());
    expect(player.state.phase, PlaybackSessionPhase.playing);
  });

  test(
    'first-frame flow has one explicit ordered state transition per event',
    () {
      final controller = PlaybackSessionController(episodeId: 101);
      addTearDown(controller.dispose);
      final phases = <PlaybackSessionPhase>[];
      controller.addListener(() => phases.add(controller.state.phase));

      controller.dispatch(PlaybackSessionEvent.lookupStarted());
      controller.dispatch(PlaybackSessionEvent.lineDiscovered('line-a'));
      controller.dispatch(PlaybackSessionEvent.lineVerified('line-a'));
      controller.dispatch(PlaybackSessionEvent.openRequested('line-a'));
      controller.dispatch(PlaybackSessionEvent.bufferingStarted());
      controller.dispatch(PlaybackSessionEvent.firstFrame('line-a'));

      expect(phases, [
        PlaybackSessionPhase.discovering,
        PlaybackSessionPhase.discovering,
        PlaybackSessionPhase.discovering,
        PlaybackSessionPhase.opening,
        PlaybackSessionPhase.buffering,
        PlaybackSessionPhase.playing,
      ]);
      expect(controller.state.lineId, 'line-a');
      expect(controller.state.eventSequence, 6);
    },
  );

  test('line failure distinguishes recovery from final failure', () {
    final controller = PlaybackSessionController(episodeId: 101);
    addTearDown(controller.dispose);

    controller.dispatch(PlaybackSessionEvent.openRequested('line-a'));
    controller.dispatch(
      PlaybackSessionEvent.lineFailed(
        'line-a',
        reason: 'decoder',
        hasAlternative: true,
      ),
    );
    expect(controller.state.phase, PlaybackSessionPhase.recovering);
    expect(controller.state.failureReason, 'decoder');

    controller.dispatch(PlaybackSessionEvent.alternativeSelected('line-b'));
    controller.dispatch(
      PlaybackSessionEvent.hardTimeout(hasAlternative: false),
    );
    expect(controller.state.phase, PlaybackSessionPhase.failed);
    expect(controller.state.lineId, 'line-b');
  });

  test('episode, seek and foreground events preserve the resumable phase', () {
    final controller = PlaybackSessionController(episodeId: 101);
    addTearDown(controller.dispose);

    controller.dispatch(PlaybackSessionEvent.openRequested('line-a'));
    controller.dispatch(PlaybackSessionEvent.firstFrame('line-a'));
    controller.dispatch(
      PlaybackSessionEvent.userSeek(const Duration(minutes: 8)),
    );
    controller.dispatch(PlaybackSessionEvent.applicationPaused());
    expect(controller.state.phase, PlaybackSessionPhase.paused);
    expect(controller.state.appInForeground, isFalse);

    controller.dispatch(PlaybackSessionEvent.applicationResumed());
    expect(controller.state.phase, PlaybackSessionPhase.playing);
    expect(controller.state.position, const Duration(minutes: 8));

    controller.dispatch(PlaybackSessionEvent.episodeChanged(102));
    expect(controller.state.phase, PlaybackSessionPhase.discovering);
    expect(controller.state.episodeId, 102);
    expect(controller.state.lineId, isNull);
    expect(controller.state.position, Duration.zero);
  });

  test('a user pause survives lifecycle and late player state callbacks', () {
    final controller = PlaybackSessionController(episodeId: 101);
    addTearDown(controller.dispose);

    controller.dispatch(PlaybackSessionEvent.openRequested('line-a'));
    controller.dispatch(PlaybackSessionEvent.firstFrame('line-a'));
    controller.dispatch(PlaybackSessionEvent.playbackPaused());
    controller.dispatch(PlaybackSessionEvent.applicationPaused());
    controller.dispatch(PlaybackSessionEvent.playbackStateChanged(true));
    controller.dispatch(PlaybackSessionEvent.applicationResumed());

    expect(controller.state.userIntent, PlaybackIntent.paused);
    expect(controller.state.phase, PlaybackSessionPhase.paused);
    expect(controller.state.appInForeground, isTrue);
  });

  test(
    'foreground recovery restores the phase that was active before pause',
    () {
      final playing = PlaybackSessionController(episodeId: 101);
      addTearDown(playing.dispose);
      playing.dispatch(PlaybackSessionEvent.openRequested('line-a'));
      playing.dispatch(PlaybackSessionEvent.firstFrame('line-a'));
      playing.dispatch(PlaybackSessionEvent.applicationPaused());
      expect(playing.state.phase, PlaybackSessionPhase.paused);
      playing.dispatch(PlaybackSessionEvent.applicationResumed());
      expect(playing.state.phase, PlaybackSessionPhase.playing);

      final buffering = PlaybackSessionController(episodeId: 102);
      addTearDown(buffering.dispose);
      buffering.dispatch(PlaybackSessionEvent.openRequested('line-b'));
      buffering.dispatch(PlaybackSessionEvent.bufferingStarted());
      buffering.dispatch(PlaybackSessionEvent.applicationPaused());
      buffering.dispatch(PlaybackSessionEvent.applicationResumed());
      expect(buffering.state.phase, PlaybackSessionPhase.buffering);
    },
  );

  test('dispose owns the terminal state and rejects late callbacks', () {
    final controller = PlaybackSessionController(episodeId: 101);
    var callbacks = 0;
    controller.addListener(() => callbacks++);
    controller.dispatch(PlaybackSessionEvent.lookupStarted());
    expect(callbacks, 1);

    controller.dispose();
    expect(controller.state.phase, PlaybackSessionPhase.disposed);
    expect(controller.dispatch(PlaybackSessionEvent.firstFrame('late')), false);
    expect(callbacks, 1);
  });
}

// Collapse diagnostics only. Every value used for a transition, including
// the previous presented generation, belongs to the state key.
Object _fingerprint(PlaybackSessionState s) => (
  s.episodeId,
  s.lineId,
  s.generation,
  s.presentedGeneration,
  s.position,
  s.userIntent,
  s.appInForeground,
  s.mediaPhase,
  s.failureReason,
);

void _checkAllOrders() {
  final events = [
    PlaybackSessionEvent.lookupStarted(),
    PlaybackSessionEvent.lineDiscovered('b'),
    PlaybackSessionEvent.lineVerified('a'),
    PlaybackSessionEvent.openRequested('a'),
    PlaybackSessionEvent.openRequested('b'),
    PlaybackSessionEvent.alternativeSelected('a'),
    PlaybackSessionEvent.firstFrame('a'),
    PlaybackSessionEvent.firstFrame('b'),
    PlaybackSessionEvent.bufferingStarted(),
    PlaybackSessionEvent.bufferingEnded(),
    PlaybackSessionEvent.mediaError('e', hasAlternative: false),
    PlaybackSessionEvent.softTimeout(hasAlternative: true),
    PlaybackSessionEvent.hardTimeout(hasAlternative: false),
    PlaybackSessionEvent.lineFailed('b', hasAlternative: true),
    PlaybackSessionEvent.episodeChanged(1),
    PlaybackSessionEvent.episodeChanged(2),
    PlaybackSessionEvent.userSeek(const Duration(seconds: 17)),
    PlaybackSessionEvent.applicationPaused(),
    PlaybackSessionEvent.applicationResumed(),
    PlaybackSessionEvent.playbackPaused(),
    PlaybackSessionEvent.playbackResumed(),
    PlaybackSessionEvent.playbackStateChanged(true),
    PlaybackSessionEvent.playbackStateChanged(false),
    PlaybackSessionEvent.playbackEnded(),
    PlaybackSessionEvent.dispose(),
  ];
  expect(
    events.map((e) => e.type).toSet(),
    PlaybackSessionEventType.values.toSet(),
  );
  final initial = PlaybackSessionState.idle(episodeId: 1);
  final visited = <Object>{_fingerprint(initial)};
  var frontier = [initial];
  var checks = 0;
  for (var depth = 1; depth <= 8; depth++) {
    final next = <PlaybackSessionState>[];
    for (final before in frontier) {
      for (final event in events) {
        checks++;
        final after = reducePlaybackSession(before, event);
        final t = event.type;
        final replaced = switch (t) {
          PlaybackSessionEventType.openRequested ||
          PlaybackSessionEventType.alternativeSelected ||
          PlaybackSessionEventType.episodeChanged => true,
          _ => false,
        };
        final disposed = before.mediaPhase == PlaybackSessionPhase.disposed;
        final different = t == PlaybackSessionEventType.episodeChanged;
        final resume =
            t == PlaybackSessionEventType.playbackResumed || different;
        final first = t == PlaybackSessionEventType.firstFrame;
        final canPresent =
            before.lineId == event.lineId &&
            !before.hasFrame &&
            !before.isTerminal &&
            before.mediaPhase != PlaybackSessionPhase.recovering;
        final ended =
            before.mediaPhase != PlaybackSessionPhase.ended &&
            after.mediaPhase == PlaybackSessionPhase.ended;
        if ((disposed && !identical(before, after)) ||
            after.generation !=
                before.generation + (replaced && !disposed ? 1 : 0) ||
            (!different && before.episodeId != after.episodeId) ||
            (!replaced && before.lineId != after.lineId) ||
            (!resume &&
                before.userIntent == PlaybackIntent.paused &&
                after.userIntent != PlaybackIntent.paused) ||
            (after.phase == PlaybackSessionPhase.playing &&
                (!after.hasFrame ||
                    !after.appInForeground ||
                    after.userIntent != PlaybackIntent.playing)) ||
            (ended &&
                (t != PlaybackSessionEventType.playbackEnded ||
                    !before.hasFrame ||
                    before.isTerminal ||
                    before.mediaPhase == PlaybackSessionPhase.recovering ||
                    before.userIntent == PlaybackIntent.paused)) ||
            (first && (canPresent != !identical(before, after))) ||
            (!before.hasFrame && after.hasFrame && !first) ||
            (replaced && !disposed && after.hasFrame) ||
            (after.hasFrame && after.lineId == null)) {
          fail(
            'depth $depth  ${_fingerprint(before)} -> $t ${event.lineId} -> ${_fingerprint(after)}',
          );
        }
        if (visited.add(_fingerprint(after))) next.add(after);
      }
    }
    frontier = next;
  }
  expect(checks, greaterThan(30000));
  debugPrint('SESSION_EXPLORED states=${visited.length} edges=$checks depth=8');
}
