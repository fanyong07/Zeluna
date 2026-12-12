import '../../domain/anime_models.dart';
import '../../playback/playback_request_identity.dart';
import '../playback_line_display.dart';

/// Owns mutable line-selection state and all asynchronous lookup handles.
final class PlaybackLineController {
  final Set<String> failedLineIds = <String>{};
  final Map<String, int> failureCounts = <String, int>{};
  String? preferredProviderId;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  void clearFailures() {
    failedLineIds.clear();
    failureCounts.clear();
  }

  void clearFailure(String lineId) {
    failedLineIds.remove(lineId);
    failureCounts.remove(lineId);
  }

  bool markFailure(PlaybackLine line, {bool definitive = false}) {
    final count = nextPlaybackLineFailureCount(
      failureCounts[line.id] ?? 0,
      definitive: definitive,
    );
    failureCounts[line.id] = count;
    final shouldRetry = shouldRetryPlaybackLineAfterFailure(count);
    if (!shouldRetry) {
      failedLineIds.add(line.id);
    }
    return !shouldRetry;
  }

  PlaybackLine? preferredPlayableLine(List<PlaybackLine> lines) {
    if (lines.isEmpty) return null;
    final preferred = preferredProviderId;
    if (preferred != null) {
      for (final line in lines) {
        if (line.providerId == preferred && !failedLineIds.contains(line.id)) {
          return line;
        }
      }
    }
    for (final line in lines) {
      if (!failedLineIds.contains(line.id)) return line;
    }
    return null;
  }

  PlaybackLine? nextPlayableLine({
    required PlaybackLine? currentLine,
    required List<PlaybackLine> lines,
  }) {
    final blocked = [
      ?currentLine,
      if (failedLineIds.isNotEmpty)
        ...lines.where((line) => failedLineIds.contains(line.id)),
    ];
    final candidates = playablePlaybackLinesInSourceOrder(lines).where(
      (line) => !blocked.any((item) => playbackRepeatsMediaRequest(item, line)),
    );
    // Source order is retained within each group. A backup already checked on
    // this network should not wait behind stale server-only candidates.
    PlaybackLine? fallback;
    PlaybackLine? ready;
    for (final line in candidates) {
      fallback ??= line;
      if (!playbackLineCanStartImmediately(line)) continue;
      if (line.clientVerified) return line;
      ready ??= line;
    }
    // A fresh server result can start now; only recheck a stale route when
    // there is no immediately usable alternative.
    return ready ?? fallback;
  }

  List<PlaybackLine> preserveLoadedLineIfProbeDisagrees({
    required List<PlaybackLine> lines,
    required PlaybackLine? currentLine,
    required String? loadedUrl,
    required bool playbackFailed,
  }) {
    if (currentLine == null) return lines;
    PlaybackLine? replacement;
    for (final line in lines) {
      if (line.id == currentLine.id) {
        replacement = line;
        break;
      }
    }
    if (!shouldPreserveLoadedPlaybackLine(
      currentLine: currentLine,
      replacementLine: replacement,
      loadedUrl: loadedUrl,
      failedLineIds: failedLineIds,
      playbackFailed: playbackFailed,
    )) {
      return lines;
    }
    return <String, PlaybackLine>{
      for (final line in lines) line.id: line,
      currentLine.id: currentLine,
    }.values.toList(growable: false);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    clearFailures();
  }
}
