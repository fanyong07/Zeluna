import 'dart:async';

import '../../core/identity/stable_identity.dart';
import '../../domain/anime_models.dart';
import '../../playback/local_route_ranker.dart';
import '../../playback/playback_request_identity.dart';
import '../playback_line_display.dart';

/// Owns mutable line-selection state and all asynchronous lookup handles.
final class PlaybackLineController {
  PlaybackLineController({this.allowBurnedInFallback = false});

  /// When true (TV series and movies only), burned-in MacCMS mirrors may be
  /// used as a last-resort automatic fallback if no cleaner route can play.
  /// Anime always keeps this false so gambling mirrors never pollute anime.
  final bool allowBurnedInFallback;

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
  // A stale server snapshot can echo a URL the quick probe just rejected.
  // Let the parallel device checks run before trying that URL again.
  bool deferRiskyStartup(PlaybackLine line, void Function() onReady) {
    if (_disposed ||
        (playbackLineCanStartImmediately(line) &&
            !LocalRouteRanker.instance.hasAdRisk(line))) {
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
          ranker.manualOnly(
            line,
            allowBurnedInFallback: allowBurnedInFallback,
          )) {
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
      if (_comparePreferredLines(candidate, best) < 0) {
        best = candidate;
      }
    }
    return best;
  }

  /// Lexicographical comparison with no multiplier overflow:
  /// 1. ad-risk / startup-reserve autoplay penalty
  /// 2. network-locality priority tier (local/private > domestic CDN > overseas CDN > other)
  /// 3. cleanliness tier
  /// 4. immediate startability
  /// 5. verification level (client > server > unverified)
  /// 6. startup reserve tie-break (when two ad-flagged routes share a penalty)
  /// 7. on-device EMA latency, falling back to probe latency
  int _comparePreferredLines(PlaybackLine left, PlaybackLine right) {
    final ranker = LocalRouteRanker.instance;
    int compareInt(int a, int b) => a.compareTo(b);

    final penalty = compareInt(
      ranker.autoplayPenalty(left),
      ranker.autoplayPenalty(right),
    );
    if (penalty != 0) return penalty;

    final networkTier = compareInt(
      ranker.networkPriorityTierOf(left),
      ranker.networkPriorityTierOf(right),
    );
    if (networkTier != 0) return networkTier;

    final cleanliness = compareInt(
      ranker.cleanlinessTierOf(left).index,
      ranker.cleanlinessTierOf(right).index,
    );
    if (cleanliness != 0) return cleanliness;

    final immediate = compareInt(
      playbackLineCanStartImmediately(left) ? 0 : 1,
      playbackLineCanStartImmediately(right) ? 0 : 1,
    );
    if (immediate != 0) return immediate;

    int verificationRank(PlaybackLine line) => line.clientVerified
        ? 0
        : line.serverVerified
        ? 1
        : 2;
    final verification = compareInt(
      verificationRank(left),
      verificationRank(right),
    );
    if (verification != 0) return verification;

    final reserve = compareInt(
      ranker.needsStartupReserve(left) ? 1 : 0,
      ranker.needsStartupReserve(right) ? 1 : 0,
    );
    if (reserve != 0) return reserve;

    final leftLatency =
        (ranker.predictedLatency(left.url) ?? left.latency)?.inMilliseconds ??
        30000;
    final rightLatency =
        (ranker.predictedLatency(right.url) ?? right.latency)?.inMilliseconds ??
        30000;
    return leftLatency.clamp(0, 30000).compareTo(rightLatency.clamp(0, 30000));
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
    ({
      int risk,
      int notReady,
      int editRank,
      int reserve,
      int networkTier,
      int unverified,
    })?
    bestKey;
    for (final line in candidates) {
      if (_wasReported(line) ||
          ranker.manualOnly(
            line,
            allowBurnedInFallback: allowBurnedInFallback,
          )) {
        continue;
      }
      final risk = ranker.adRisk(line);
      if (excludeAds && risk != RouteAdRisk.unknown) continue;
      final key = (
        risk: risk.index,
        notReady: playbackLineCanStartImmediately(line) ? 0 : 1,
        editRank: _editRank(seconds, line),
        reserve: ranker.needsStartupReserve(line) ? 1 : 0,
        networkTier: ranker.networkPriorityTierOf(line),
        unverified: line.clientVerified ? 0 : 1,
      );
      if (bestKey == null || _compareFailoverKey(key, bestKey) < 0) {
        bestKey = key;
        best = line;
        if (key.risk == 0 &&
            key.notReady == 0 &&
            key.editRank == 0 &&
            key.reserve == 0 &&
            key.networkTier == 0 &&
            key.unverified == 0) {
          return line;
        }
      }
    }
    return best;
  }

  static int _compareFailoverKey(
    ({
      int risk,
      int notReady,
      int editRank,
      int reserve,
      int networkTier,
      int unverified,
    })
    left,
    ({
      int risk,
      int notReady,
      int editRank,
      int reserve,
      int networkTier,
      int unverified,
    })
    right,
  ) {
    final risk = left.risk.compareTo(right.risk);
    if (risk != 0) return risk;
    final notReady = left.notReady.compareTo(right.notReady);
    if (notReady != 0) return notReady;
    final editRank = left.editRank.compareTo(right.editRank);
    if (editRank != 0) return editRank;
    final reserve = left.reserve.compareTo(right.reserve);
    if (reserve != 0) return reserve;
    final networkTier = left.networkTier.compareTo(right.networkTier);
    if (networkTier != 0) return networkTier;
    return left.unverified.compareTo(right.unverified);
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
