import 'dart:async';

import '../../core/identity/stable_identity.dart';
import '../../domain/anime_models.dart';
import '../../playback/local_route_ranker.dart';
import '../../playback/playback_request_identity.dart';
import '../../sources/media_library_adapter.dart';
import '../playback_line_display.dart';

/// Owns mutable line-selection state and all asynchronous lookup handles.
final class PlaybackLineController {
  final Set<String> failedLineIds = <String>{};
  final Map<String, int> failureCounts = <String, int>{};
  // Refreshes can remove a provider and offer the same request under a new id.
  // These snapshots never leave the current episode's in-memory controller.
  final Map<String, PlaybackLine> _rejectedRequests = {};
  // Do not bounce straight back to the film the viewer just rejected if
  // their replacement fails. This does not mark a working route as broken.
  final Set<String> _reportedMedia = {};
  Timer? _startupWait;
  void Function()? _pendingStartup;
  Duration? _retryLastPosition;
  Duration _retryProgress = Duration.zero;
  String? _preferredProviderId;
  String? _preferredMirror;
  String? get preferredProviderId => _preferredProviderId;
  set preferredProviderId(String? id) {
    if (id == null || id != _preferredProviderId) _preferredMirror = null;
    _preferredProviderId = id;
  }

  void rememberDecodedLine(PlaybackLine line) {
    preferredProviderId = LocalRouteRanker.instance.avoidForAutoplay(line)
        ? null
        : line.providerId;
    // A provider may aggregate dozens of different encodes. Keep the
    // successful tag only in this player session, never the media URL.
    _preferredMirror = preferredProviderId == null
        ? null
        : LocalRouteRanker.mirrorTag(line);
  }

  bool _disposed = false;

  bool get isDisposed => _disposed;

  void clearFailures() {
    cancelRiskyStartup();
    failedLineIds.clear();
    failureCounts.clear();
    _rejectedRequests.clear();
    _reportedMedia.clear();
    _retryLastPosition = null;
  }

  // Only for cold expanded discovery. Publish the inventory immediately,
  // but give peers the same bounded chance as in the quick lookup. A later
  // snapshot can improve the candidate without extending the deadline.
  bool deferRiskyStartup(PlaybackLine line, void Function() onReady) {
    if (_disposed || !LocalRouteRanker.instance.hasAdRisk(line)) {
      cancelRiskyStartup();
      return false;
    }
    _pendingStartup = onReady;
    _startupWait ??= Timer(
      LocalRouteRanker.alternativeWait,
      finishRiskyStartup,
    );
    return true;
  }

  void finishRiskyStartup() {
    final ready = _pendingStartup;
    cancelRiskyStartup();
    if (!_disposed) ready?.call();
  }

  void cancelRiskyStartup() {
    _startupWait?.cancel();
    _startupWait = null;
    _pendingStartup = null;
  }

  void reportAd(PlaybackLine line) {
    LocalRouteRanker.instance.markLineAsAd(line);
    _reportedMedia.add('id:${line.id}');
    final url = line.url?.trim();
    if (url != null && url.isNotEmpty) {
      _reportedMedia.add('url:${stableDigest(url)}');
    }
    if (preferredProviderId == line.providerId) preferredProviderId = null;
  }

  bool _wasReported(PlaybackLine line) {
    if (_reportedMedia.isEmpty) return false;
    if (_reportedMedia.contains('id:${line.id}')) return true;
    final url = line.url?.trim();
    return url != null &&
        url.isNotEmpty &&
        _reportedMedia.contains('url:${stableDigest(url)}');
  }

  void clearFailure(String lineId) {
    failedLineIds.remove(lineId);
    failureCounts.remove(lineId);
    _rejectedRequests.remove(lineId);
  }

  // One frame after reconnecting does not mean the bad segment was passed.
  // Only sustained progress earns another automatic retry on this route.
  void onFirstFrame(String lineId, Duration position) {
    _retryLastPosition = null;
    if (failureCounts[lineId] == 1) {
      _retryLastPosition = position;
      _retryProgress = Duration.zero;
    } else {
      clearFailure(lineId);
    }
  }

  void onProgress(String lineId, Duration position) {
    final previous = _retryLastPosition;
    if (previous == null || failureCounts[lineId] != 1) return;
    _retryLastPosition = position;
    final delta = position - previous;
    // A large seek (including the initial resume) is not watched time.
    if (delta <= Duration.zero || delta > const Duration(seconds: 3)) return;
    _retryProgress += delta;
    if (_retryProgress >= const Duration(seconds: 10)) {
      _retryLastPosition = null;
      clearFailure(lineId);
    }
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
      _rejectedRequests[line.id] = line;
    }
    return !shouldRetry;
  }

  PlaybackLine? preferredPlayableLine(List<PlaybackLine> lines) {
    final ranker = LocalRouteRanker.instance;
    final candidates = <PlaybackLine>[];
    for (final line in ranker.fallbacksLast(lines)) {
      if (failedLineIds.contains(line.id) ||
          _wasReported(line) ||
          ranker.manualOnly(line)) {
        continue;
      }
      candidates.add(line);
    }
    if (candidates.isEmpty) return null;
    PlaybackLine? sameProvider;
    for (final line in candidates) {
      if (line.providerId == preferredProviderId &&
          !ranker.avoidForAutoplay(line)) {
        if (_preferredMirror == null ||
            LocalRouteRanker.mirrorTag(line) == _preferredMirror) {
          return line;
        }
        sameProvider ??= line;
      }
    }
    if (sameProvider != null) return sameProvider;

    // A server-side verification can succeed while the viewer's network sees
    // a slow or blocked CDN. Prefer a route already checked on this device,
    // then the fastest measured response instead of source order.
    var best = candidates.first;
    for (final candidate in candidates.skip(1)) {
      if (_preferredLineScore(candidate) < _preferredLineScore(best)) {
        best = candidate;
      }
    }
    return best;
  }

  int _preferredLineScore(PlaybackLine line) {
    final ranker = LocalRouteRanker.instance;
    final autoplayPenalty = ranker.autoplayPenalty(line);
    // Tier 0 direct/library routes must win over generic MacCMS fallbacks
    // whenever both are otherwise playable. Keep the multiplier above
    // verification and latency terms while preserving ad-risk precedence.
    final cleanliness = ranker.cleanlinessTierOf(line).index;
    final verification = line.clientVerified
        ? 0
        : line.serverVerified
        ? 1
        : 2;
    final immediate = playbackLineCanStartImmediately(line) ? 0 : 1;
    final reserve = ranker.needsStartupReserve(line) ? 1 : 0;
    final latency = (line.latency?.inMilliseconds ?? 30000).clamp(0, 30000);
    final priorityBonus = line is MediaLibraryPlaybackLine
        ? -10000
        : (autoplayPenalty == 0 &&
              LocalRouteRanker.isDomesticDirectCdnLine(line))
        ? -6000
        : (autoplayPenalty == 0 &&
              LocalRouteRanker.isHighSpeedObjectStoreLine(line))
        ? -1500
        : 0;
    return autoplayPenalty * 1000000 +
        cleanliness * 100000 +
        verification * 5000 +
        immediate * 10000 +
        reserve * 5000 +
        latency +
        priorityBonus;
  }

  // A limited backup must not shorten the waiting window of a healthy open.
  bool canInterruptFor(PlaybackLine? backup) =>
      backup != null &&
      backup.clientVerified &&
      playbackLineCanStartImmediately(backup) &&
      !LocalRouteRanker.instance.avoidForAutoplay(backup);

  // A duration mismatch is evidence of a different edit, not a safe seek
  // offset. Never rescale the viewer's time using the ratio of durations.
  static int _editRank(double? seconds, PlaybackLine candidate) {
    final other = candidate.vodSeconds;
    if (seconds == null || !seconds.isFinite || seconds < 600) return 0;
    if (candidate.isLive || other == null || !other.isFinite || other <= 0) {
      return 1;
    }
    final delta = (seconds - other).abs();
    if (delta <= 15) return 0;
    return delta >= 90 && delta >= seconds * 0.03 ? 2 : 1;
  }

  static bool differentEdit(Duration duration, PlaybackLine candidate) =>
      _editRank(duration.inMilliseconds / 1000, candidate) == 2;

  PlaybackLine? nextPlayableLine({
    required PlaybackLine? currentLine,
    required List<PlaybackLine> lines,
    Duration currentDuration = Duration.zero,
    bool excludeAds = false,
  }) {
    final seconds = currentDuration > Duration.zero
        ? currentDuration.inMilliseconds / 1000
        : currentLine?.vodSeconds;
    final blocked = [
      ?currentLine,
      ..._rejectedRequests.values,
      if (failedLineIds.isNotEmpty)
        ...lines.where(
          (line) =>
              failedLineIds.contains(line.id) &&
              !_rejectedRequests.containsKey(line.id),
        ),
    ];
    final candidates = playablePlaybackLinesInSourceOrder(lines).where(
      (line) => !blocked.any((item) => playbackRepeatsMediaRequest(item, line)),
    );
    // Source order is retained within each group. A backup already checked on
    // this network should not wait behind stale server-only candidates.
    final ranker = LocalRouteRanker.instance;
    PlaybackLine? best;
    int? bestRank;
    for (final line in candidates) {
      if (_wasReported(line) || ranker.manualOnly(line)) continue;
      final risk = ranker.adRisk(line);
      if (excludeAds && risk != RouteAdRisk.unknown) continue;
      final ready = playbackLineCanStartImmediately(line);
      // Prefer fresh backups, then rechecks. A site promotion stays last even
      // when an ordinary backup needs to be re-verified.
      final rank =
          risk.index * 32 +
          (ready ? 0 : 16) +
          _editRank(seconds, line) * 4 +
          (ranker.needsStartupReserve(line) ? 2 : 0) +
          (line.clientVerified ? 0 : 1);
      if (rank == 0) return line;
      if (bestRank == null || rank < bestRank) {
        bestRank = rank;
        best = line;
      }
    }
    return best;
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
