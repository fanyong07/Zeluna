import 'playback_session_event.dart';

enum PlaybackSessionPhase {
  idle,
  discovering,
  opening,
  buffering,
  playing,
  paused,
  recovering,
  failed,
  ended,
  disposed,
}

enum PlaybackIntent { playing, paused }

final class PlaybackSessionState {
  const PlaybackSessionState({
    required PlaybackSessionPhase phase,
    required this.episodeId,
    this.lineId,
    this.position = Duration.zero,
    this.failureReason,
    this.lastEvent,
    this.generation = 0,
    this.presentedGeneration,
    this.eventSequence = 0,
    this.appInForeground = true,
    this.userIntent = PlaybackIntent.playing,
  }) : mediaPhase = phase;

  factory PlaybackSessionState.idle({required int episodeId}) =>
      PlaybackSessionState(
        phase: PlaybackSessionPhase.idle,
        episodeId: episodeId,
      );

  final PlaybackSessionPhase mediaPhase;
  final int generation;
  final int? presentedGeneration;
  bool get hasFrame => presentedGeneration == generation;
  bool get acceptsMedia =>
      lineId != null &&
      !isTerminal &&
      mediaPhase != PlaybackSessionPhase.recovering;
  bool get canComplete =>
      acceptsMedia && hasFrame && userIntent == PlaybackIntent.playing;
  final int episodeId;
  final String? lineId;
  final Duration position;
  final String? failureReason;
  final PlaybackSessionEventType? lastEvent;
  final int eventSequence;
  final bool appInForeground;
  final PlaybackIntent userIntent;

  // The transport keeps its own phase while user and lifecycle pauses mask it.
  // Late media events cannot revoke either pause or lose a pending recovery.
  PlaybackSessionPhase get phase =>
      !isTerminal && (!appInForeground || userIntent == PlaybackIntent.paused)
      ? PlaybackSessionPhase.paused
      : mediaPhase;

  bool get isTerminal =>
      mediaPhase == PlaybackSessionPhase.failed ||
      mediaPhase == PlaybackSessionPhase.ended ||
      mediaPhase == PlaybackSessionPhase.disposed;
}
