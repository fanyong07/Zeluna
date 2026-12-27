import 'package:flutter/foundation.dart';

import 'playback_session_event.dart';
import 'playback_session_state.dart';

final class PlaybackSessionController extends ChangeNotifier {
  PlaybackSessionController({required int episodeId})
    : _state = PlaybackSessionState.idle(episodeId: episodeId);

  PlaybackSessionState _state;
  bool _disposed = false;

  PlaybackSessionState get state => _state;

  /// A fresh generation is allocated even when retrying the same URL and ID.
  int beginOpen(String lineId, {Duration position = Duration.zero}) {
    dispatch(PlaybackSessionEvent.openRequested(lineId, position: position));
    return _state.generation;
  }

  bool dispatch(PlaybackSessionEvent event, {int? generation}) {
    if (_disposed || generation != null && generation != _state.generation) {
      return false;
    }
    final next = reducePlaybackSession(_state, event);
    if (identical(next, _state)) return false;
    _state = next;
    notifyListeners();
    return true;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _state = reducePlaybackSession(_state, PlaybackSessionEvent.dispose());
    _disposed = true;
    super.dispose();
  }
}

PlaybackSessionState reducePlaybackSession(
  PlaybackSessionState current,
  PlaybackSessionEvent event,
) {
  if (current.phase == PlaybackSessionPhase.disposed) return current;

  var phase = current.mediaPhase;
  var generation = current.generation;
  var presentedGeneration = current.presentedGeneration;
  var episodeId = current.episodeId;
  var lineId = current.lineId;
  var position = current.position;
  var failureReason = current.failureReason;
  var appInForeground = current.appInForeground;
  var userIntent = current.userIntent;

  switch (event.type) {
    case PlaybackSessionEventType.lookupStarted:
    case PlaybackSessionEventType.lineDiscovered:
    case PlaybackSessionEventType.lineVerified:
      // Background discovery owns the inventory, never the active player.
      if (lineId != null || current.isTerminal) return current;
      phase = PlaybackSessionPhase.discovering;
    case PlaybackSessionEventType.openRequested:
    case PlaybackSessionEventType.alternativeSelected:
      generation++;
      phase = PlaybackSessionPhase.opening;
      lineId = event.lineId ?? lineId;
      position = event.position ?? position;
      failureReason = null;
    case PlaybackSessionEventType.firstFrame:
      if (!current.acceptsMedia || current.hasFrame || event.lineId != lineId) {
        return current;
      }
      presentedGeneration = generation;
      phase = PlaybackSessionPhase.playing;
      failureReason = null;
    case PlaybackSessionEventType.bufferingStarted:
      if (!current.acceptsMedia) return current;
      phase = PlaybackSessionPhase.buffering;
    case PlaybackSessionEventType.bufferingEnded:
      if (phase != PlaybackSessionPhase.buffering) return current;
      phase = current.hasFrame
          ? PlaybackSessionPhase.playing
          : PlaybackSessionPhase.opening;
    case PlaybackSessionEventType.mediaError:
    case PlaybackSessionEventType.softTimeout:
    case PlaybackSessionEventType.hardTimeout:
    case PlaybackSessionEventType.lineFailed:
      if (current.isTerminal ||
          event.lineId != null && event.lineId != lineId) {
        return current;
      }
      phase = event.hasAlternative
          ? PlaybackSessionPhase.recovering
          : PlaybackSessionPhase.failed;
      failureReason = event.reason ?? event.type.name;
    case PlaybackSessionEventType.episodeChanged:
      generation++;
      phase = PlaybackSessionPhase.discovering;
      presentedGeneration = null;
      episodeId = event.episodeId ?? episodeId;
      lineId = null;
      position = Duration.zero;
      failureReason = null;
      userIntent = PlaybackIntent.playing;
    case PlaybackSessionEventType.userSeek:
      position = event.position ?? position;
    case PlaybackSessionEventType.applicationPaused:
      appInForeground = false;
    case PlaybackSessionEventType.applicationResumed:
      appInForeground = true;
    case PlaybackSessionEventType.playbackPaused:
      userIntent = PlaybackIntent.paused;
    case PlaybackSessionEventType.playbackResumed:
      userIntent = PlaybackIntent.playing;
    case PlaybackSessionEventType.playbackStateChanged:
      if (!current.acceptsMedia || !current.hasFrame || event.playing != true) {
        return current;
      }
      phase = PlaybackSessionPhase.playing;
    case PlaybackSessionEventType.playbackEnded:
      if (!current.canComplete) return current;
      phase = PlaybackSessionPhase.ended;
    case PlaybackSessionEventType.dispose:
      phase = PlaybackSessionPhase.disposed;
  }

  return PlaybackSessionState(
    phase: phase,
    episodeId: episodeId,
    lineId: lineId,
    position: position,
    failureReason: failureReason,
    lastEvent: event.type,
    generation: generation,
    presentedGeneration: presentedGeneration,
    eventSequence: current.eventSequence + 1,
    appInForeground: appInForeground,
    userIntent: userIntent,
  );
}
