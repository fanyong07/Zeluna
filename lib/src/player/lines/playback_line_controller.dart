import 'dart:async';

import '../../domain/anime_models.dart';
import '../../playback/catalog_short_clip.dart';
import '../../playback/local_route_ranker.dart';
import '../../playback/playback_request_identity.dart';
import '../../playback/reviewed_playback_requests.dart';
import '../playback_line_display.dart';

/// Owns mutable line-selection state and all asynchronous lookup handles.
final class PlaybackLineController {
  PlaybackLineController({
    this.allowBurnedInFallback = false,
    this.catalogMovie = false,
    this.onlineCatalog = true,
    this.catalogKey = '',
  });
  final String catalogKey;
  final bool onlineCatalog;
  final bool catalogMovie;

  /// When true (live action only), burned-in MacCMS mirrors may be
  /// used as a last-resort automatic fallback if no cleaner route can play.
  /// Anime always keeps this false so gambling mirrors never pollute anime.
  final bool allowBurnedInFallback;

  final _failures = <PlaybackRequestKey, int>{};
  // Do not bounce straight back to the film the viewer just rejected if
  // their replacement fails. This does not mark a working route as broken.
  final _reportedMedia = <PlaybackRequestKey>{};
  final _differentEdits = <PlaybackRequestKey>{};
  final _rejectedReserves = <PlaybackRequestKey>{};
  Timer? _startupWait;
  void Function()? _pendingStartup;
  PlaybackRequestKey? _observationKey;
  Duration _observedPosition = Duration.zero;
  Duration _watched = Duration.zero;
  // A measured fallback is a final tie-break, never a preferred provider.
  // Keep only its anonymous provider + delivery host in this session.
  (String, String?)? _provenFallback;
  static (String, String?) _route(PlaybackLine line) =>
      (line.providerId, Uri.tryParse(line.url ?? '')?.host);

  String? _preferredProviderId;
  String? _preferredMirror;
  String? get preferredProviderId => _preferredProviderId;

  void forgetFallback() {
    _provenFallback = null;
    if (!_failures.containsKey(_observationKey)) _observationKey = null;
  }

  set preferredProviderId(String? id) {
    if (id == null || id != _preferredProviderId) _preferredMirror = null;
    forgetFallback();
    _preferredProviderId = id;
  }

  void rememberDecodedLine(PlaybackLine line) {
    preferredProviderId =
        hasEditionConflict(line) ||
            LocalRouteRanker.instance.avoidForAutoplay(line)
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
    _failures.clear();
    _reportedMedia.clear();
    _differentEdits.clear();
    clearReserveRejections();
    _observationKey = null;
  }

  // Only for cold expanded discovery. Publish the inventory immediately,
  // but give peers the same bounded chance as in the quick lookup. A later
  // snapshot can improve the candidate without extending the deadline.
  // A stale server snapshot can echo a URL the quick probe just rejected.
  // Let the parallel device checks run before trying that URL again.
  bool deferRiskyStartup(
    PlaybackLine line,
    void Function() onReady, {
    bool hold = false,
  }) {
    if (_disposed ||
        (!hold &&
            playbackLineCanStartImmediately(line) &&
            !LocalRouteRanker.instance.needsAlternative(line))) {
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
    _reportedMedia.add(playbackMediaRequestKey(line));
    if (preferredProviderId == line.providerId) preferredProviderId = null;
  }

  bool _wasReported(PlaybackLine line) =>
      _reportedMedia.isNotEmpty &&
      _reportedMedia.contains(playbackMediaRequestKey(line));

  Set<PlaybackRequestKey> get failedRequestKeys => _failures.isEmpty
      ? const {}
      : {
          for (final entry in _failures.entries)
            if (entry.value >= playbackLineFailureThreshold) entry.key,
        };

  int get failedCount => _failures.values
      .where((count) => count >= playbackLineFailureThreshold)
      .length;

  int failureCount(PlaybackLine line) =>
      _failures.isEmpty ? 0 : _failures[playbackMediaRequestKey(line)] ?? 0;

  bool hasFailed(PlaybackLine? line) =>
      line != null && failureCount(line) >= playbackLineFailureThreshold;

  void clearFailure(PlaybackLine line) {
    if (_failures.isEmpty) return;
    final key = playbackMediaRequestKey(line);
    _failures.remove(key);
    if (_observationKey == key) _observationKey = null;
  }

  // Only sustained progress on this request earns back a retry or
  // proves a last-resort mirror can actually play. A seek earns neither.
  void onFirstFrame(
    PlaybackLine line,
    Duration position, {
    bool rememberFallback = true,
  }) {
    _observationKey = null;
    final observe =
        rememberFallback &&
        allowBurnedInFallback &&
        line.clientVerified &&
        LocalRouteRanker.instance.selectionRisk(line) == RouteAdRisk.burnedIn;
    if (_failures.isEmpty && !observe) return;
    final key = playbackMediaRequestKey(line);
    if (_failures[key] == 1 || (observe && !_failures.containsKey(key))) {
      _observationKey = key;
      _observedPosition = position;
      _watched = Duration.zero;
    } else {
      _failures.remove(key);
    }
  }

  void onProgress(PlaybackLine line, Duration position) {
    final key = _observationKey;
    if (key == null || playbackMediaRequestKey(line) != key) return;
    final delta = position - _observedPosition;
    _observedPosition = position;
    // A large seek (including the initial resume) is not watched time.
    if (delta <= Duration.zero || delta > const Duration(seconds: 3)) return;
    _watched += delta;
    if (!_failures.containsKey(key) && _watched >= const Duration(seconds: 2)) {
      _provenFallback = _route(line);
      _observationKey = null;
    } else if (_watched >= const Duration(seconds: 10)) {
      _observationKey = null;
      _failures.remove(key);
    }
  }

  bool markFailure(PlaybackLine line, {bool definitive = false}) {
    final key = playbackMediaRequestKey(line);
    if (_observationKey == key) _observationKey = null;
    if (_provenFallback != null && _route(line) == _provenFallback) {
      _provenFallback = null;
    }
    final count = nextPlaybackLineFailureCount(
      _failures[key] ?? 0,
      definitive: definitive,
    );
    _failures[key] = count;
    return !shouldRetryPlaybackLineAfterFailure(count);
  }

  // The catalogue may return the original unmeasured row again during
  // discovery. Keep a decoder verdict for this request and episode only.
  bool rememberDecodedConflict(PlaybackLine line, Duration duration) {
    if (!onlineCatalog ||
        !catalogEditionConflict(
          line,
          movie: catalogMovie,
          catalogKey: catalogKey,
          measuredSeconds: duration.inMilliseconds / 1000,
        )) {
      return false;
    }
    _differentEdits.add(playbackMediaRequestKey(line));
    return true;
  }

  List<PlaybackLine> reviewedLines(List<PlaybackLine> rows) =>
      onlineCatalog ? ReviewedRequests.view(rows, catalogKey) : rows;

  bool differentWork(PlaybackLine? line) =>
      onlineCatalog && line?.reviewedHls?.conflictsWith(catalogKey) == true;

  bool hasEditionConflict(PlaybackLine line) =>
      playbackRequestFailed(line, _differentEdits) ||
      onlineCatalog &&
          catalogEditionConflict(
            line,
            movie: catalogMovie,
            catalogKey: catalogKey,
          );

  bool manualOnly(PlaybackLine line) =>
      hasEditionConflict(line) ||
      LocalRouteRanker.instance.manualOnly(
        line,
        allowBurnedInFallback: allowBurnedInFallback,
      );

  // A stale server echo (including another label) is not a fresh check.
  // A successful device check can still win without resetting retry history.
  void rejectReserve(PlaybackLine line) =>
      _rejectedReserves.add(playbackMediaRequestKey(line));

  void clearReserveRejections() => _rejectedReserves.clear();

  bool needsReserveCheck(PlaybackLine line) =>
      !line.clientVerified && playbackRequestFailed(line, _rejectedReserves);

  bool _canAttempt(PlaybackLine line) =>
      line.availableWithUrl &&
      !needsReserveCheck(line) &&
      !hasFailed(line) &&
      !_wasReported(line) &&
      !manualOnly(line);

  // A long local rule can resolve to a compilation despite matching the
  // episode number. Treat measured times as a cold-start hint, never as an
  // identity, a failure or permission to switch during playback.
  ({PlaybackLine? line, bool hold}) expandedStartup(
    List<PlaybackLine> lines, {
    required int episodeId,
    bool compareLengths = true,
  }) {
    final same = reviewedLines(
      lines,
    ).where((l) => l.episodeId == episodeId).toList();
    final first = preferredPlayableLine(same);
    final ordinary = (line: first, hold: false);
    if (!compareLengths ||
        allowBurnedInFallback ||
        catalogMovie ||
        first == null ||
        first.queryLocation != 'local' ||
        first.sourceInventoryId.isNotEmpty ||
        first.serverVerified ||
        first.publicHttpOnly ||
        first.animeMirror ||
        preferredProviderId == first.providerId ||
        first.format.toLowerCase() != 'hls') {
      return ordinary;
    }
    final ranker = LocalRouteRanker.instance;
    bool measured(PlaybackLine l) =>
        l.clientVerified &&
        l.vodSeconds?.isFinite == true &&
        l.vodSeconds! >= 600 &&
        l.matched != false &&
        l.episodeFound != false &&
        l.cacheState != 'stale' &&
        !hasEditionConflict(l) &&
        !hasFailed(l) &&
        !_wasReported(l) &&
        playbackLineCanStartImmediately(l) &&
        LocalRouteRanker.canRace(l);
    if (!measured(first) ||
        first.vodSeconds! < 1800 ||
        ranker.networkOrder(first) <= 1 ||
        ranker.hasAdRisk(first)) {
      return ordinary;
    }

    // Require two different sources AND delivery hosts. A measured manual
    // row may corroborate runtime, but can never become the replacement.
    String source(PlaybackLine l) => l.sourceInventoryId.isNotEmpty
        ? l.sourceInventoryId
        : l.providerId.trim().toLowerCase();
    final sources = {source(first)};
    final hosts = {Uri.parse(first.url!).host};
    final votes = <PlaybackLine>[];
    final alternatives = <PlaybackLine>[];
    for (final l in same) {
      if (!measured(l) ||
          playbackRepeatsMediaRequest(first, l) ||
          incompleteCatalogEpisode(first.catalogRuntime, l.vodSeconds) ||
          incompleteCatalogEpisode(l.catalogRuntime, l.vodSeconds)) {
        continue;
      }
      // Even another cut at a supplier already counted below can confirm
      // the long edition. Count short versions only once per source.
      if (_editRank(first.vodSeconds, l) < 2) return ordinary;
      if (l.vodSeconds! * 3 > first.vodSeconds!) continue;
      if (canInterruptFor(l)) alternatives.add(l);
      final id = source(l);
      if (id.isEmpty || sources.contains(id)) continue;
      final host = Uri.parse(l.url!).host;
      if (hosts.contains(host)) continue;
      sources.add(id);
      hosts.add(host);
      votes.add(l);
    }
    if (votes.length < 2) return ordinary;
    votes.sort((a, b) => a.vodSeconds!.compareTo(b.vodSeconds!));
    final seconds = votes[votes.length ~/ 2].vodSeconds!;
    if (votes.where((l) => _editRank(seconds, l) < 2).length * 2 <=
        votes.length) {
      return ordinary;
    }
    final peer = preferredPlayableLine([
      for (final l in alternatives)
        if (_editRank(seconds, l) < 2) l,
    ]);
    return (line: peer ?? first, hold: peer == null);
  }

  bool canRememberDecoded(PlaybackLine line) {
    if (hasEditionConflict(line)) return false;
    final ranker = LocalRouteRanker.instance;
    return !ranker.avoidForAutoplay(line) ||
        !allowBurnedInFallback && ranker.canReplayDecodedMirror(line);
  }

  /// Recent visits and next-episode warmups can disagree on the best source.
  /// Compare only verified rows for this episode and keep a distinct backup.
  List<PlaybackLine> preparedRoutes(
    List<PlaybackLine> rows,
    int episodeId, {
    PlaybackLine? recentlyDecoded,
  }) {
    final ready = reviewedLines(
      rows,
    ).where((line) => line.episodeId == episodeId && _canAttempt(line));
    final ranker = LocalRouteRanker.instance;
    final healthy = ranker.firstReady(ready);
    final primary =
        recentlyDecoded != null &&
            (healthy == null || ranker.networkOrder(healthy) > 1) &&
            !allowBurnedInFallback &&
            playbackLineCanStartImmediately(recentlyDecoded) &&
            ready.any((line) => identical(line, recentlyDecoded)) &&
            ranker.canReplayDecodedMirror(recentlyDecoded)
        ? recentlyDecoded
        : healthy;
    if (primary == null) return const [];
    final backup = ranker.firstReady(
      ready.where((line) => !playbackRepeatsMediaRequest(primary, line)),
    );
    return [primary, ?backup];
  }

  PlaybackLine? preferredPlayableLine(List<PlaybackLine> lines) {
    lines = reviewedLines(lines);
    final ranker = LocalRouteRanker.instance;
    final provider = preferredProviderId;
    var compareRenditions = false;
    if (provider != null) {
      // Restrict expensive ranking to healthy variants of the last decoded
      // mirror, then its provider. Only a unique match can skip ranking.
      final sameProvider = <PlaybackLine>[];
      final sameMirror = <PlaybackLine>[];
      for (final line in lines) {
        if (line.providerId != provider ||
            !_canAttempt(line) ||
            ranker.avoidForAutoplay(line)) {
          continue;
        }
        sameProvider.add(line);
        if (_preferredMirror != null &&
            LocalRouteRanker.mirrorTag(line) == _preferredMirror) {
          sameMirror.add(line);
        }
      }
      // A remembered recovery route is a preference within its tier.
      // An explicit tap opens its line directly and never enters this path.
      final promote = lines.any(
        (line) =>
            ranker.isAnimationPrimary(line) &&
            playbackLineCanStartImmediately(line) &&
            _canAttempt(line),
      );
      if (promote) {
        sameMirror.removeWhere((line) => !ranker.isAnimationPrimary(line));
        sameProvider.removeWhere(
          (line) =>
              ranker.networkOrder(line) > 0 && !ranker.isAnimationPrimary(line),
        );
      }
      final matches = sameMirror.isNotEmpty ? sameMirror : sameProvider;
      if (matches.length == 1) return matches.single;
      if (matches.isNotEmpty) {
        lines = matches;
        compareRenditions = true;
      }
    }
    return _bestAutomaticLine(lines, (line) {
      final latency = ranker.predictedLatency(line.url) ?? line.latency;
      return [
        ranker.autoplayPenalty(line),
        ranker.networkOrder(line),
        ranker.cleanlinessTierOf(line).index,
        playbackLineCanStartImmediately(line) ? 0 : 1,
        line.clientVerified
            ? 0
            : line.serverVerified
            ? 1
            : 2,
        ranker.needsStartupReserve(line) ? 1 : 0,
        if (_provenFallback != null) _route(line) == _provenFallback ? 0 : 1,
        (latency?.inMilliseconds ?? 30000).clamp(0, 30000),
        if (compareRenditions) -(line.videoHeight ?? 0),
      ];
    });
  }

  // Rank each eligible line once. Priority components are compared
  // lexicographically, avoiding multiplier overflow and keeping ties stable.
  PlaybackLine? _bestAutomaticLine(
    Iterable<PlaybackLine> lines,
    List<int>? Function(PlaybackLine) priority, {
    bool zeroIsOptimal = false,
  }) {
    PlaybackLine? best;
    List<int>? order;
    for (final line in lines) {
      if (!_canAttempt(line)) continue;
      final key = priority(line);
      if (key == null || (order != null && !_earlier(key, order))) continue;
      if (zeroIsOptimal && key.every((value) => value == 0)) return line;
      order = key;
      best = line;
    }
    return best;
  }

  static bool _earlier(List<int> left, List<int> right) {
    assert(left.length == right.length);
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return left[i] < right[i];
    }
    return false;
  }

  // A discovery update may have contradicted the candidate while the
  // device check was pending. Never overwrite a newer device result or
  // a restriction on this route with the verdict for an older snapshot.
  bool acceptsReserveCheck(
    PlaybackLine submitted,
    PlaybackLine current, {
    required Duration duration,
  }) =>
      samePlaybackRoute(current, submitted) &&
      !differentWork(submitted) &&
      current.expiresAt == submitted.expiresAt &&
      current.catalogRuntime == submitted.catalogRuntime &&
      (!current.clientVerified ||
          identical(current.probeReceipt, submitted.probeReceipt)) &&
      !current.isLive &&
      _canAttempt(current) &&
      !differentEdit(duration, current) &&
      !LocalRouteRanker.instance.hasAdRisk(current);

  // A limited backup must not shorten the waiting window of a healthy open.
  bool canInterruptFor(PlaybackLine? backup) =>
      backup != null &&
      backup.clientVerified &&
      !hasEditionConflict(backup) &&
      playbackLineCanStartImmediately(backup) &&
      !LocalRouteRanker.instance.hasAdRisk(backup) &&
      !LocalRouteRanker.instance.needsStartupReserve(backup);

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

  // A cold scan can reject the exact request that its own fallback is
  // still checking. A withdrawn row or a changed URL is not a rejection.
  PlaybackLine? verifiedStartupAlternative(
    PlaybackLine current,
    List<PlaybackLine> lines,
  ) {
    if (current.cacheState != 'stale' ||
        !current.serverVerified ||
        current.clientVerified ||
        current.isLive ||
        current.animeMirror ||
        current.providerId == preferredProviderId ||
        !lines.any(
          (line) =>
              !line.available &&
              line.requiresClientProbe &&
              line.sourceErrorCategory.isNotEmpty &&
              samePlaybackRoute(current, line),
        )) {
      return null;
    }
    final best = nextPlayableLine(
      currentLine: current,
      lines: lines,
      starting: true,
    );
    final ranker = LocalRouteRanker.instance;
    if (best == null ||
        !best.clientVerified ||
        best.isLive ||
        !playbackLineCanStartImmediately(best) ||
        _editRank(current.vodSeconds, best) == 2 ||
        ranker.selectionRisk(best).index > RouteAdRisk.promotion.index ||
        ranker.needsStartupReserve(best)) {
      return null;
    }
    return best;
  }

  PlaybackLine? nextPlayableLine({
    required PlaybackLine? currentLine,
    required List<PlaybackLine> lines,
    Duration currentDuration = Duration.zero,
    bool starting = false,
    bool excludeAds = false,
    bool automaticReserve = false,
  }) {
    lines = reviewedLines(lines);
    final seconds = currentDuration > Duration.zero
        ? currentDuration.inMilliseconds / 1000
        : currentLine?.vodSeconds;
    final ranker = LocalRouteRanker.instance;
    return _bestAutomaticLine(lines, (line) {
      if (currentLine != null &&
          (currentLine.episodeId != line.episodeId ||
              playbackRepeatsMediaRequest(currentLine, line))) {
        return null;
      }
      // Reporting an ad explicitly requests a clean replacement. An
      // automatic spare follows the same policy as normal playback.
      final risk = excludeAds
          ? ranker.adRisk(line)
          : ranker.selectionRisk(line);
      if ((excludeAds || automaticReserve) && risk != RouteAdRisk.unknown) {
        return null;
      }
      final edit = _editRank(seconds, line);
      // Before playback starts a reported runtime is a hint. A new server
      // row with matching metadata must not displace a usable device check.
      // Still avoid known different cuts, and compare exact edits on resume.
      return [
        risk.index,
        playbackLineCanStartImmediately(line) ? 0 : 1,
        if (starting) edit < 2 && canInterruptFor(line) ? 0 : 1,
        edit,
        ranker.autoplayPenalty(line),
        ranker.networkOrder(line),
        line.clientVerified ? 0 : 1,
      ];
    }, zeroIsOptimal: true);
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
      if (samePlaybackRoute(currentLine, line)) {
        replacement = line;
        break;
      }
    }
    if (!shouldPreserveLoadedPlaybackLine(
      currentLine: currentLine,
      replacementLine: replacement,
      loadedUrl: loadedUrl,
      failedRequests: failedRequestKeys,
      playbackFailed: playbackFailed,
    )) {
      return lines;
    }
    return upsertPlaybackLine(lines, currentLine);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    clearFailures();
  }
}
