import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../data/playback_prefetch_cache.dart';
import '../data/playback_source_repository.dart';
import '../data/zeluna_backend_playback_repository.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_models.dart';
import '../rules/rule_playback_resolver.dart';
import '../settings/settings_controller.dart';
import '../sources/media_library_adapter.dart';
import 'local_route_ranker.dart';
import 'playback_request_identity.dart';

typedef PlaybackBackendRepositoryFactory =
    PlaybackSourceRepository? Function(ExternalServiceSettings services);
typedef PlaybackRuleRepositoryFactory =
    PlaybackSourceRepository Function(RulePluginState ruleState);
typedef PlaybackLineVerifier =
    Future<PlaybackLine> Function(
      PlaybackLine line, {
      bool enrichMetadata,
      bool forceRefresh,
      RulePlaybackCancellationToken? cancellationToken,
    });
typedef PlaybackContextGuard = bool Function(int contextVersion);

enum PlaybackLookupIntent { interactive, warmup }

const _maxBackendClientProbeCandidates = 12;
const _maxBackgroundHttpProbes = 12;
const _maxBackgroundWebViewResolves = 3;
const _skipBackgroundWebViewPlayableThreshold = 6;
const _maxBackgroundProbeConcurrency = 4;
// Let the first usable route share a short window with independent routes.
// This prevents a quick endpoint from committing to its first source while a
// second source is already in flight, without making a genuinely empty or
// single-source lookup wait for the full rule timeout.
const _interactiveAlternativeSettleWindow = Duration(milliseconds: 650);

/// Runs every supplied playback probe with a small concurrency window and
/// emits each result as soon as it finishes. This keeps a large route
/// inventory responsive without creating a request burst.
Stream<PlaybackLine> probePlaybackLinesProgressively(
  List<PlaybackLine> lines, {
  int maxConcurrent = 4,
  RulePlaybackCancellationToken? cancellationToken,
  required Future<PlaybackLine> Function(PlaybackLine line) verify,
}) async* {
  if (lines.isEmpty ||
      maxConcurrent <= 0 ||
      cancellationToken?.isCancelled == true) {
    return;
  }
  var nextIndex = 0;
  final pending = <int, Future<({int index, PlaybackLine line})>>{};

  void fillWindow() {
    while (nextIndex < lines.length &&
        pending.length < maxConcurrent &&
        cancellationToken?.isCancelled != true) {
      final index = nextIndex++;
      final original = lines[index];
      pending[index] = Future<PlaybackLine>.sync(() => verify(original))
          .onError(
            (error, _) => _failedPlaybackProbe(
              original,
              timedOut: error is TimeoutException,
            ),
          )
          .then((line) => (index: index, line: line));
    }
  }

  final cancelled = Completer<({int index, PlaybackLine line})?>();
  final unlink = cancellationToken?.register(() {
    if (!cancelled.isCompleted) cancelled.complete(null);
  });
  try {
    fillWindow();
    while (pending.isNotEmpty && cancellationToken?.isCancelled != true) {
      final completed = await Future.any<({int index, PlaybackLine line})?>([
        ...pending.values,
        if (cancellationToken != null) cancelled.future,
      ]);
      if (completed == null || cancellationToken?.isCancelled == true) return;
      pending.remove(completed.index);
      yield completed.line;
      fillWindow();
    }
  } finally {
    unlink?.call();
  }
}

/// Preserve the route, request context and measured metadata when one probe
/// fails. A timed-out route remains visible; another full search retries it.
PlaybackLine _failedPlaybackProbe(
  PlaybackLine line, {
  required bool timedOut,
}) => PlaybackLine(
  id: line.id,
  episodeId: line.episodeId,
  providerId: line.providerId,
  providerName: line.providerName,
  title: line.title,
  quality: line.quality,
  format: line.format,
  url: line.url,
  clientResolver: line.clientResolver,
  headers: line.headers,
  latency: line.latency,
  sizeLabel: line.sizeLabel,
  sizeBytes: line.sizeBytes,
  sizeEstimated: line.sizeEstimated,
  videoWidth: line.videoWidth,
  videoHeight: line.videoHeight,
  bitrate: line.bitrate,
  codecs: line.codecs,
  isLive: line.isLive,
  adaptive: line.adaptive,
  publicHttpOnly: line.publicHttpOnly,
  serverVerified: line.serverVerified,
  requiresClientProbe: true,
  clientVerified: false,
  startupProfile: line.startupProfile,
  captionAdRisk: line.captionAdRisk,
  adFallback: line.adFallback,
  vodSeconds: line.vodSeconds,
  cacheState: line.cacheState,
  sourceErrorCategory: timedOut ? 'probe_timeout' : 'probe_error',
  sourceName: line.sourceName,
  sourceInventoryId: line.sourceInventoryId,
  catalogRuntime: line.catalogRuntime,
  clientQuerySupported: line.clientQuerySupported,
  queryLocation: line.queryLocation,
  sourceAddress: line.sourceAddress,
  diagnosticStatus: PlaybackDiscoveryStatus.routeUnavailable,
  queried: line.queried,
  aliasesAttempted: line.aliasesAttempted,
  searchHitCount: line.searchHitCount,
  bestMatchScore: line.bestMatchScore,
  matched: line.matched,
  episodeFound: line.episodeFound,
  discoveryElapsed: line.discoveryElapsed,
  expiresAt: line.expiresAt,
  available: false,
  message: timedOut ? '本次线路验证超时，可重新搜索全部线路。' : '本次线路验证失败，可重新搜索全部线路。',
);

Future<List<PlaybackLine>> probeSinglePlaybackBackupSequentially(
  Iterable<PlaybackLine> candidates, {
  int maxCandidates = 3,
  RulePlaybackCancellationToken? cancellationToken,
  required Future<PlaybackLine> Function(PlaybackLine line) verify,
}) async {
  if (maxCandidates <= 0 || cancellationToken?.isCancelled == true) {
    return const <PlaybackLine>[];
  }
  final checked = <PlaybackLine>[];
  final ranker = LocalRouteRanker.instance;
  int? bestPenalty;
  for (final candidate in candidates.take(maxCandidates)) {
    if (cancellationToken?.isCancelled == true) break;
    if (bestPenalty != null &&
        ranker.autoplayPenalty(candidate) >= bestPenalty) {
      continue;
    }
    final verified = await verify(candidate);
    checked.add(verified);
    if (!verified.available) continue;
    // The final segment host may reveal a risk absent on the gateway.
    final penalty = ranker.autoplayPenalty(verified);
    if (penalty == 0) break;
    if (bestPenalty == null || penalty < bestPenalty) bestPenalty = penalty;
  }
  return List<PlaybackLine>.unmodifiable(checked);
}

List<PlaybackLine> rankPlaybackLinesForStartup(Iterable<PlaybackLine> lines) {
  final ranker = LocalRouteRanker.instance;
  // Snapshot the keys once. Re-parsing a signed media URL and consulting
  // time-sensitive feedback inside every comparison stalls large updates.
  final sorted =
      [
        for (final (index, line) in lines.indexed)
          (
            line: line,
            index: index,
            availabilityGroup: _startupAvailabilityGroup(line),
            networkTier: ranker.networkPriorityTierOf(line),
            verification: _startupVerificationRank(line),
            tier: ranker.cleanlinessTierOf(line).index,
            profile: _startupProfileRank(line),
            latency:
                ranker.predictedLatency(line.url) ??
                line.latency ??
                const Duration(days: 1),
          ),
      ]..sort((left, right) {
        final availability = left.availabilityGroup.compareTo(
          right.availabilityGroup,
        );
        if (availability != 0) return availability;
        final networkTier = left.networkTier.compareTo(right.networkTier);
        if (networkTier != 0) return networkTier;
        final verification = left.verification.compareTo(right.verification);
        if (verification != 0) return verification;
        final cleanliness = left.tier.compareTo(right.tier);
        if (cleanliness != 0) return cleanliness;
        final profile = left.profile.compareTo(right.profile);
        if (profile != 0) return profile;
        final latency = left.latency.compareTo(right.latency);
        if (latency != 0) return latency;
        return left.index.compareTo(right.index);
      });
  return List<PlaybackLine>.unmodifiable(sorted.map((entry) => entry.line));
}

int _startupAvailabilityGroup(PlaybackLine line) {
  if (!line.available) {
    return (RouteAdRisk.values.length + 1) + (line.requiresClientProbe ? 0 : 1);
  }
  final ranker = LocalRouteRanker.instance;
  final penalty = ranker.autoplayPenalty(line);
  if (penalty == 0 && line is MediaLibraryPlaybackLine) return -1;
  return penalty;
}

int _startupVerificationRank(PlaybackLine line) {
  if (!line.available) return 0;
  return line.clientVerified ? 0 : (line.serverVerified ? 1 : 2);
}

int _startupProfileRank(PlaybackLine line) {
  switch (line.startupProfile) {
    case PlaybackStartupProfile.mp4FastStart:
      return 0;
    case PlaybackStartupProfile.hls:
      return 1;
    case PlaybackStartupProfile.mp4TailMoov:
      return 3;
  }
  final format = line.format.trim().toLowerCase();
  if (format == 'hls' ||
      format == 'dash' ||
      format.contains('m3u8') ||
      format.contains('mpeg-dash')) {
    return 1;
  }
  return 2;
}

/// Owns playback-route loading, merging, progressive verification,
/// cancellation, short-lived backend caching, and detail-page prefetch.
final class PlaybackDiscoveryController {
  // A cold quick scan may use 7.5s on the server alone. Allow transit time
  // without delaying a winning route from the concurrent local lookup.
  static const _quickBackendDeadline = Duration(seconds: 10);

  PlaybackDiscoveryController({
    required PlaybackBackendRepositoryFactory backendRepository,
    required PlaybackRuleRepositoryFactory ruleRepository,
    required PlaybackLineVerifier verifyLine,
    required PlaybackContextGuard isContextCurrent,
    required void Function() clearRuleRuntimeCaches,
    MediaLibraryAdapter? mediaLibrary,
    http.Client Function()? createStartupProbeClient,
    DateTime Function()? now,
    Duration interactivePreferredHeadStart = const Duration(milliseconds: 750),
    Duration backendFullRefreshDelay = const Duration(seconds: 2),
    int backendFullRefreshAttempts = 8,
    Duration interactiveProbeBudget = const Duration(seconds: 12),
    Duration backgroundProbeTimeout = const Duration(seconds: 12),
  }) : assert(interactivePreferredHeadStart.inMicroseconds > 0),
       assert(!backendFullRefreshDelay.isNegative),
       assert(backendFullRefreshAttempts > 0),
       assert(interactiveProbeBudget.inMicroseconds > 0),
       assert(backgroundProbeTimeout.inMicroseconds > 0),
       _backendRepository = backendRepository,
       _ruleRepository = ruleRepository,
       _verifyLine = verifyLine,
       _isContextCurrent = isContextCurrent,
       _clearRuleRuntimeCaches = clearRuleRuntimeCaches,
       _mediaLibrary = mediaLibrary,
       _createStartupProbeClient = createStartupProbeClient,
       _now = now ?? DateTime.now,
       _interactivePreferredHeadStart = interactivePreferredHeadStart,
       _backendFullRefreshDelay = backendFullRefreshDelay,
       _backendFullRefreshAttempts = backendFullRefreshAttempts,
       _interactiveProbeBudget = interactiveProbeBudget,
       _backgroundProbeTimeout = backgroundProbeTimeout,
       _backendCache = PlaybackPrefetchCache(now: now),
       _episodeWarmupCache = NextEpisodeWarmupCache(
         ttl: const Duration(minutes: 45),
         maxEntries: 8,
         now: now,
       );

  final PlaybackBackendRepositoryFactory _backendRepository;
  final PlaybackRuleRepositoryFactory _ruleRepository;
  final PlaybackLineVerifier _verifyLine;
  final PlaybackContextGuard _isContextCurrent;
  final void Function() _clearRuleRuntimeCaches;
  final MediaLibraryAdapter? _mediaLibrary;
  final http.Client Function()? _createStartupProbeClient;
  final DateTime Function() _now;
  final Duration _interactivePreferredHeadStart;
  final Duration _backendFullRefreshDelay;
  final int _backendFullRefreshAttempts;
  final Duration _interactiveProbeBudget;
  final Duration _backgroundProbeTimeout;
  final PlaybackPrefetchCache _backendCache;
  final NextEpisodeWarmupCache _episodeWarmupCache;
  final Map<String, _PlaybackLookupOperation> _backendLookups =
      <String, _PlaybackLookupOperation>{};
  // In-flight only (not another cache): detail warmup and the Play action
  // share discovery/probes, while each caller retains independent cancellation.
  final Map<String, _PlaybackLookupOperation> _quickLookups = {};
  // One handoff from the player's quick request to its own immediate expansion.
  // Never turn an empty result into a shared or persistent negative cache.
  final _emptyQuickAttempt = Expando<({String episode, DateTime until})>();
  final Map<String, Future<void>> _prefetches = <String, Future<void>>{};
  final Map<String, RulePlaybackCancellationToken> _prefetchTokens =
      <String, RulePlaybackCancellationToken>{};
  final Set<RulePlaybackCancellationToken> _activeLookupTokens =
      <RulePlaybackCancellationToken>{};

  String? _accountId;
  var _contextVersion = 0;
  var _scopeEpoch = 0;
  var _loaded = false;
  var _disposed = false;
  ExternalServiceSettings _services = const ExternalServiceSettings();
  RulePluginState _ruleState = const RulePluginState();
  List<LibraryEntry> _history = const <LibraryEntry>[];

  String? get accountId => _accountId;
  int get contextVersion => _contextVersion;
  int get cachedBackendEntries => _backendCache.length;
  int get cachedWarmupEntries => _episodeWarmupCache.length;

  /// Page-local route snapshots expire with the discovery caches, including
  /// service and rule edits that do not change the signed-in account.
  Object get cacheScope => (this, _scopeEpoch);

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
    required ExternalServiceSettings services,
    required RulePluginState ruleState,
    required List<LibraryEntry> history,
  }) {
    _ensureNotDisposed();
    _invalidateScope();
    _accountId = accountId;
    _contextVersion = contextVersion;
    _services = services;
    _ruleState = ruleState;
    _history = List<LibraryEntry>.unmodifiable(history);
    _loaded = true;
  }

  void applyServices(
    ExternalServiceSettings services, {
    required int contextVersion,
  }) {
    final scope = _scope();
    if (scope.contextVersion != contextVersion) return;
    final changed =
        _servicesSignature(_services) != _servicesSignature(services);
    _services = services;
    if (!changed) return;
    _invalidateAsyncWork();
  }

  void applyRuleState(
    RulePluginState ruleState, {
    required int contextVersion,
  }) {
    final scope = _scope();
    if (scope.contextVersion != contextVersion) return;
    if (identical(_ruleState, ruleState)) return;
    _ruleState = ruleState;
    _invalidateAsyncWork();
    _retireRuleRuntimeScope();
  }

  void updateHistory(
    List<LibraryEntry> history, {
    required int contextVersion,
  }) {
    final scope = _scope();
    if (scope.contextVersion != contextVersion) return;
    _history = List<LibraryEntry>.unmodifiable(history);
  }

  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool forceRefresh = false,
    String? preferredProviderId,
    RulePlaybackCancellationToken? cancellationToken,
    PlaybackLookupIntent lookupIntent = PlaybackLookupIntent.interactive,
  }) => linesForEpisodeMode(
    subject,
    episode,
    forceRefresh: forceRefresh,
    preferredProviderId: preferredProviderId,
    cancellationToken: cancellationToken,
    lookupIntent: lookupIntent,
  );

  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final scope = _scope();
    if (line is MediaLibraryPlaybackLine) return line;
    final verified = await _verifyLine(
      line,
      enrichMetadata: enrichMetadata,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
    if (!_isCurrent(scope) || cancellationToken?.isCancelled == true) {
      return line;
    }
    if (!verified.available &&
        verified.url == null &&
        line.url != null &&
        (verified.sourceErrorCategory == 'short_clip' ||
            verified.sourceErrorCategory == 'incomplete_episode')) {
      // The rejected result drops the URL. Preserve a way to replace the
      // exact pending request without re-publishing that URL or collapsing
      // another candidate with the same provider and id.
      _rejectedRequestDigests[verified] = stableDigest(line.url!);
    }
    return verified;
  }

  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    bool forceRefresh = false,
    String? preferredProviderId,
    RulePlaybackCancellationToken? cancellationToken,
    PlaybackLookupIntent lookupIntent = PlaybackLookupIntent.interactive,
  }) async {
    final scope = _scope();
    if (cancellationToken?.isCancelled ?? false) return const [];
    final preferred = LocalRouteRanker.instance.preferredProvider(
      preferredProviderId,
    );
    Future<List<PlaybackLine>> discoverOnline(
      RulePlaybackCancellationToken? token,
    ) {
      // Full discovery is an inventory, not the two-route startup shortlist.
      if (expandAll ||
          ((preferred == null || preferred.isEmpty) &&
              lookupIntent == PlaybackLookupIntent.interactive)) {
        return _linesForEpisodeWithoutPreference(
          scope,
          subject,
          episode,
          expandAll: expandAll,
          forceRefresh: forceRefresh,
          cancellationToken: token,
        );
      }
      return _linesForEpisodeWithPreference(
        scope,
        subject,
        episode,
        expandAll: expandAll,
        forceRefresh: forceRefresh,
        preferredProviderId: preferred,
        lookupIntent: lookupIntent,
        cancellationToken: token,
      );
    }

    Future<List<PlaybackLine>> discover(
      RulePlaybackCancellationToken? token,
    ) async {
      final adapter = _mediaLibrary;
      if (adapter == null || !_usesBackendPlayback(subject)) {
        return discoverOnline(token);
      }
      bool isCurrent() => _isCurrent(scope) && token?.isCancelled != true;
      final local = adapter.lookup(
        subject,
        episode,
        forceRefresh: forceRefresh,
      );
      if (expandAll) {
        final results = await Future.wait([
          local.toList(),
          discoverOnline(token),
        ]);
        return isCurrent()
            ? mergePlaybackLines(results.expand((lines) => lines))
            : const [];
      }
      // Run online lookup concurrently so watching titles absent from a private
      // library never pays a 750ms serial penalty; cancel online immediately if
      // a Tier-0 private match arrives within the head start.
      final onlineToken = RulePlaybackCancellationToken();
      final unlinkOnline = token?.register(onlineToken.cancel);
      final onlineFuture = discoverOnline(
        onlineToken,
      ).catchError((Object _, StackTrace _) => const <PlaybackLine>[]);
      var privateLines = const <MediaLibraryPlaybackLine>[];
      final privateLookup = local
          .take(1)
          .toList()
          .then((lines) => privateLines = lines);
      try {
        await privateLookup.timeout(
          _interactivePreferredHeadStart,
          onTimeout: () => const [],
        );
        if (!isCurrent()) {
          onlineToken.cancel();
          return const [];
        }
        if (privateLines.any(
          (line) =>
              !LocalRouteRanker.instance.isAdDemoted(line) &&
              (preferred == null ||
                  preferred.isEmpty ||
                  preferred == line.providerId),
        )) {
          onlineToken.cancel();
          return privateLines;
        }
        final online = await onlineFuture;
        if (isCurrent() &&
            privateLines.isEmpty &&
            !online.any((line) => line.available)) {
          privateLines = await privateLookup;
        }
        if (!isCurrent()) return const [];
        return privateLines.isEmpty
            ? online
            : mergePlaybackLines([...privateLines, ...online]);
      } finally {
        unlinkOnline?.call();
      }
    }

    if (expandAll || lookupIntent != PlaybackLookupIntent.interactive) {
      return discover(cancellationToken);
    }
    final key =
        '${_episodePrefetchKey(scope, subject, episode)}|${preferred ?? ''}';
    if (forceRefresh) _quickLookups.remove(key)?.cancel();
    var operation = _quickLookups[key];
    if (operation == null) {
      operation = _PlaybackLookupOperation();
      _quickLookups[key] = operation;
      final owned = operation;
      owned.future =
          Future<List<PlaybackLine>>.sync(() async {
            final lines = await discover(owned.token);
            return _rankInteractiveCandidates(
              scope,
              lines,
              preferred,
              owned.token,
            );
          }).whenComplete(() {
            owned.settled = true;
            if (identical(_quickLookups[key], owned)) _quickLookups.remove(key);
          });
    }
    final result = await _subscribeToLookup(
      key,
      operation,
      lookups: _quickLookups,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken != null &&
        !cancellationToken.isCancelled &&
        _isCurrent(scope)) {
      // The server can return a row for every registered provider even
      // when none supplied a URL or a chapter that the device can resolve.
      final noCandidates = result.every(
        (line) =>
            !line.available &&
            !line.requiresClientProbe &&
            line.clientResolver == null &&
            (line.url?.trim().isEmpty ?? true),
      );
      _emptyQuickAttempt[cancellationToken] = noCandidates
          ? (
              episode: _episodePrefetchKey(scope, subject, episode),
              until: _now().add(const Duration(seconds: 2)),
            )
          : null;
    }
    return result;
  }

  /// Offline jobs persist routes. Only search the public/rule inventory here.
  Future<List<PlaybackLine>> downloadLinesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode,
  ) => _linesForEpisodeWithoutPreference(
    _scope(),
    subject,
    episode,
    expandAll: true,
    forceRefresh: false,
  );

  Future<List<PlaybackLine>> _rankInteractiveCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines,
    String? preferredProviderId,
    RulePlaybackCancellationToken token,
  ) async {
    if (!_isCurrent(scope) || token.isCancelled) return const [];
    final createClient = _createStartupProbeClient;
    if (lines.length < 2) return lines;
    final ranker = LocalRouteRanker.instance;
    if (createClient == null) return ranker.fallbacksLast(lines);
    final ranked = rankPlaybackLinesForStartup(lines);
    final minExpiry = _now().add(const Duration(seconds: 15));
    final ready = ranked.where(
      (line) =>
          _isVerifiedLookupLine(line, minExpiry) && !_needsDeviceCheck(line),
    );
    final preferred = ready.where(
      (line) =>
          line.providerId == preferredProviderId &&
          !ranker.avoidForAutoplay(line),
    );
    final pool = preferred.isEmpty ? ready : preferred;
    final first = pool.firstOrNull;
    if (first == null || !LocalRouteRanker.canRace(first)) return ranked;
    final tier = ranker.cleanlinessTierOf(first);
    final availabilityGroup = _startupAvailabilityGroup(first);
    final verification = _startupVerificationRank(first);
    final networkTier = ranker.networkPriorityTierOf(first);
    final profile = _startupProfileRank(first);
    // Only compare peers. A quicker response must not outrank a cleaner line,
    // a higher-priority domestic CDN, an already checked route, or a container
    // that starts more efficiently.
    final peers = pool.where(
      (line) =>
          LocalRouteRanker.canRace(line) &&
          _startupAvailabilityGroup(line) == availabilityGroup &&
          ranker.networkPriorityTierOf(line) == networkTier &&
          _startupVerificationRank(line) == verification &&
          ranker.cleanlinessTierOf(line) == tier &&
          _startupProfileRank(line) == profile,
    );
    if (peers.take(2).length < 2) return ranked;

    final client = createClient();
    final unregister = token.register(client.close);
    try {
      final winner = await ranker.raceFastestPlayable(
        peers,
        client: client,
        timeout: const Duration(milliseconds: 600),
      );
      if (!_isCurrent(scope) || token.isCancelled) return const [];
      return winner == null
          ? ranked
          : [winner, ...ranked.where((line) => !identical(line, winner))];
    } finally {
      unregister();
      if (!token.isCancelled) client.close();
    }
  }

  Future<List<PlaybackLine>> _linesForEpisodeWithoutPreference(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool expandAll,
    required bool forceRefresh,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final lookupWorkToken = RulePlaybackCancellationToken();
    _activeLookupTokens.add(lookupWorkToken);
    final unlinkLookupWork = cancellationToken?.register(
      lookupWorkToken.cancel,
    );
    final cancelled = Completer<({String kind, List<PlaybackLine> lines})>();
    final unlinkCancellation = lookupWorkToken.register(() {
      if (!cancelled.isCompleted) {
        cancelled.complete((kind: 'cancelled', lines: const <PlaybackLine>[]));
      }
    });
    var lookupWorkStopped = false;
    var backendLines = const <PlaybackLine>[];
    var probedBackendLines = const <PlaybackLine>[];
    var ruleLines = const <PlaybackLine>[];
    var alternativeSettleStarted = false;
    var alternativeSettleEligible = false;

    List<PlaybackLine> finish(List<PlaybackLine> lines) {
      if (!lookupWorkStopped) {
        lookupWorkStopped = true;
        _activeLookupTokens.remove(lookupWorkToken);
        lookupWorkToken.cancel();
        unlinkCancellation();
        unlinkLookupWork?.call();
      }
      return lines;
    }

    bool isCurrentRequest() =>
        _isCurrent(scope) && !(cancellationToken?.isCancelled ?? false);
    bool hasPlayableLine(Iterable<PlaybackLine> lines) => lines.any(
      (line) => line.available && (line.url?.trim().isNotEmpty ?? false),
    );
    final ranker = LocalRouteRanker.instance;
    List<PlaybackLine> currentLines() {
      return mergePlaybackLines(<PlaybackLine>[
        ...backendLines,
        ...probedBackendLines,
        ...ruleLines,
      ]);
    }

    Future<({String kind, List<PlaybackLine> lines})> tagged(
      String kind,
      Future<List<PlaybackLine>> future,
    ) async {
      try {
        return (kind: kind, lines: await future);
      } catch (_) {
        return (kind: kind, lines: const <PlaybackLine>[]);
      }
    }

    final backendEvent = tagged(
      'backend',
      _backendLinesForEpisode(
        scope,
        subject,
        episode,
        expandAll: expandAll,
        forceRefresh: forceRefresh,
        cancellationToken: lookupWorkToken,
      ).timeout(
        expandAll ? const Duration(seconds: 20) : _quickBackendDeadline,
        onTimeout: () => const <PlaybackLine>[],
      ),
    );
    final pending =
        <String, Future<({String kind, List<PlaybackLine> lines})>>{};

    // A stale server URL can still be marked available. Keep it in the
    // inventory, but don't let it stop a parallel search for a usable route.
    bool hasReadyRoute(
      List<PlaybackLine> lines,
      bool Function(PlaybackLine) exclude,
    ) {
      final threshold = _now().add(const Duration(seconds: 15));
      return lines.any(
        (line) =>
            line.available &&
            (line.url?.trim().isNotEmpty ?? false) &&
            !_needsDeviceCheck(line) &&
            (line.expiresAt == null || line.expiresAt!.isAfter(threshold)) &&
            !exclude(line),
      );
    }

    bool hasOrdinaryRoute(List<PlaybackLine> lines) =>
        hasReadyRoute(lines, ranker.hasAdRisk);

    void allowAlternative(List<PlaybackLine> lines) {
      if (expandAll ||
          pending.isEmpty ||
          !hasReadyRoute(lines, ranker.isLastResort)) {
        return;
      }
      pending.putIfAbsent(
        'ad-grace',
        () => tagged(
          'ad-grace',
          Future<List<PlaybackLine>>.delayed(
            LocalRouteRanker.alternativeWait,
            () => const [],
          ),
        ),
      );
    }

    void startAlternativeSettleWindow(List<PlaybackLine> lines) {
      if (expandAll ||
          alternativeSettleStarted ||
          !alternativeSettleEligible ||
          pending.isEmpty ||
          !hasOrdinaryRoute(lines)) {
        return;
      }
      // A single ready route can arrive after the backend head start. Do not
      // wait for an unrelated provider's entire timeout in that case.
      alternativeSettleStarted = true;
      pending.putIfAbsent(
        'alternative-settle',
        () => tagged(
          'alternative-settle',
          Future<List<PlaybackLine>>.delayed(
            _interactiveAlternativeSettleWindow,
            () => const [],
          ),
        ),
      );
    }

    void startRules() {
      pending.putIfAbsent(
        'rules',
        () => tagged(
          'rules',
          _ruleLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: expandAll,
            cancellationToken: lookupWorkToken,
          ),
        ),
      );
    }

    void startBackendCandidateProbe() {
      if (backendLines.isEmpty || pending.containsKey('probe')) return;
      final threshold = _now().add(const Duration(seconds: 15));
      final hasCandidate = backendLines.any(
        (line) => _canProbeAtStartup(line, threshold),
      );
      if (!hasCandidate) return;
      pending['probe'] = tagged(
        'probe',
        _probeBackendClientCandidates(
          scope,
          backendLines,
          cancellationToken: lookupWorkToken,
        ).onError((_, _) => const <PlaybackLine>[]),
      );
    }

    try {
      // Cold movie/series catalogues often return an empty quick response
      // after several seconds. Give enabled local rules an earlier start,
      // retaining the existing head start for direct anime and full scans.
      final hedgeDelay =
          !expandAll &&
              subjectContentTypeOf(subject) != SubjectContentType.anime
          ? const Duration(milliseconds: 300)
          : const Duration(milliseconds: 900);
      final firstEvent = await Future.any([
        backendEvent,
        Future<({String kind, List<PlaybackLine> lines})>.delayed(
          hedgeDelay,
          () => (kind: 'hedge', lines: const <PlaybackLine>[]),
        ),
        cancelled.future,
      ]);
      if (!isCurrentRequest() || firstEvent.kind == 'cancelled') {
        return finish(const <PlaybackLine>[]);
      }
      if (firstEvent.kind == 'backend') {
        backendLines = firstEvent.lines;
        final merged = currentLines();
        alternativeSettleEligible = true;
        startBackendCandidateProbe();
        if (!expandAll &&
            hasOrdinaryRoute(merged) &&
            !pending.containsKey('probe')) {
          // Keep the original low-latency path for a single already usable
          // server route. The settle window is only needed when device-side
          // verification or an independent route can actually improve it.
          return finish(merged);
        }
        startRules();
        // Do not publish the first server route as final while independent
        // rules or client probes can still produce a cleaner/faster route.
        startAlternativeSettleWindow(merged);
        allowAlternative(merged);
      } else {
        pending['backend'] = backendEvent;
        startRules();
      }

      while (pending.isNotEmpty) {
        final event = await Future.any([...pending.values, cancelled.future]);
        if (event.kind == 'cancelled') return finish(const <PlaybackLine>[]);
        pending.remove(event.kind);
        if (!isCurrentRequest()) return finish(const <PlaybackLine>[]);
        switch (event.kind) {
          case 'backend':
            backendLines = event.lines;
            alternativeSettleEligible = true;
            startBackendCandidateProbe();
          case 'probe':
            probedBackendLines = event.lines;
            // Verification updates only the matching route/request; a peer
            // with the same ID may carry a different request context.
            for (final line in probedBackendLines) {
              backendLines = _replaceBackendRouteProbe(backendLines, line);
            }
            if (hasPlayableLine(probedBackendLines)) {
              _cacheBackendPlaybackLines(
                scope,
                subject,
                episode,
                mergePlaybackLines(<PlaybackLine>[
                  ...backendLines,
                  ...probedBackendLines,
                ]),
                expandAll: expandAll,
              );
            }
          case 'rules':
            ruleLines = event.lines;
        }
        final merged = currentLines();
        if (!expandAll && hasPlayableLine(merged)) {
          // Several ad mirrors are still only a fallback. Wait for genuine
          // independent work, never for a timer after all sources finished.
          if (!hasOrdinaryRoute(merged)) {
            final searching = pending.keys.any(
              (key) => key == 'backend' || key == 'probe' || key == 'rules',
            );
            if (!searching || event.kind == 'ad-grace') {
              return finish(ranker.fallbacksLast(merged));
            }
            allowAlternative(merged);
            continue;
          }
          final routeCount = merged
              .where(
                (line) =>
                    line.available && (line.url?.trim().isNotEmpty ?? false),
              )
              .map((line) => line.id)
              .toSet()
              .length;
          if (routeCount >= 2 ||
              event.kind == 'rules' ||
              event.kind == 'alternative-settle' ||
              event.kind == 'ad-grace' ||
              pending.keys.every((key) => key == 'ad-grace')) {
            return finish(ranker.fallbacksLast(merged));
          }
          startAlternativeSettleWindow(merged);
          allowAlternative(merged);
        }
      }

      return finish(
        isCurrentRequest() ? currentLines() : const <PlaybackLine>[],
      );
    } finally {
      finish(const <PlaybackLine>[]);
    }
  }

  Future<List<PlaybackLine>> _linesForEpisodeWithPreference(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool expandAll,
    required bool forceRefresh,
    required String? preferredProviderId,
    required PlaybackLookupIntent lookupIntent,
    void Function(List<PlaybackLine>)? onVerifiedLines,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final workToken = RulePlaybackCancellationToken();
    _activeLookupTokens.add(workToken);
    final unlinkCaller = cancellationToken?.register(workToken.cancel);
    final cancelled = Completer<({String kind, List<PlaybackLine> lines})>();
    final unlinkCancellation = workToken.register(() {
      if (!cancelled.isCompleted) {
        cancelled.complete((kind: 'cancelled', lines: const <PlaybackLine>[]));
      }
    });
    var stopped = false;
    var preferredHeadStartElapsed = lookupIntent == PlaybackLookupIntent.warmup;
    var alternativeSettleElapsed = false;
    var alternativeSettleStarted = false;
    var fallbackWorkStarted = false;
    var backendStarted = false;
    var backendLines = const <PlaybackLine>[];
    var probedBackendLines = const <PlaybackLine>[];
    var preferredRuleLines = const <PlaybackLine>[];
    var fallbackRuleLines = const <PlaybackLine>[];
    var genericRuleLines = const <PlaybackLine>[];

    List<PlaybackLine> finish(List<PlaybackLine> lines) {
      if (!stopped) {
        stopped = true;
        _activeLookupTokens.remove(workToken);
        workToken.cancel();
        unlinkCancellation();
        unlinkCaller?.call();
      }
      return lines;
    }

    bool isCurrentRequest() =>
        _isCurrent(scope) && !(cancellationToken?.isCancelled ?? false);
    Future<({String kind, List<PlaybackLine> lines})> tagged(
      String kind,
      Future<List<PlaybackLine>> future,
    ) async {
      try {
        return (kind: kind, lines: await future);
      } catch (_) {
        return (kind: kind, lines: const <PlaybackLine>[]);
      }
    }

    Future<List<PlaybackLine>> guardedRuleLookup(
      FutureOr<List<PlaybackLine>> Function() start,
    ) => Future<List<PlaybackLine>>.sync(start)
        .timeout(
          const Duration(seconds: 12),
          onTimeout: () => const <PlaybackLine>[],
        )
        .onError((_, _) => const <PlaybackLine>[]);

    final pending =
        <String, Future<({String kind, List<PlaybackLine> lines})>>{};
    final hasPreferredSignal = preferredProviderId?.isNotEmpty == true;
    PlaybackSourceRepository? ruleRepository;
    if (_mayHaveRuleProviders(_ruleState)) {
      try {
        ruleRepository = _ruleRepository(_ruleState);
      } catch (_) {
        ruleRepository = null;
      }
    }
    final providerAware =
        ruleRepository is ProviderAwarePlaybackSourceRepository
        ? ruleRepository as ProviderAwarePlaybackSourceRepository
        : null;
    ProviderAwarePlaybackSourceRepository? preferredRuleRepository;
    if (hasPreferredSignal && providerAware != null) {
      try {
        if (providerAware.canResolveProvider(
          subject,
          providerId: preferredProviderId!,
        )) {
          preferredRuleRepository = providerAware;
        }
      } catch (_) {
        preferredRuleRepository = null;
      }
    }
    final hasRuleProvider = preferredRuleRepository != null;

    void startBackend() {
      if (backendStarted) return;
      backendStarted = true;
      pending.putIfAbsent(
        'backend',
        () => tagged(
          'backend',
          _backendLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: expandAll,
            forceRefresh: forceRefresh,
            cancellationToken: workToken,
          ).timeout(
            _quickBackendDeadline,
            onTimeout: () => const <PlaybackLine>[],
          ),
        ),
      );
    }

    void startPreferredRule() {
      final preferredRepository = preferredRuleRepository;
      final preferred = preferredProviderId;
      if (preferredRepository == null || preferred == null) return;
      pending.putIfAbsent(
        'preferred-rule',
        () => tagged(
          'preferred-rule',
          guardedRuleLookup(
            () => preferredRepository.verifiedLinesForProvider(
              subject,
              episode,
              providerId: preferred,
              forceRefresh: forceRefresh,
              cancellationToken: workToken,
            ),
          ),
        ),
      );
    }

    void startFallbackRules() {
      if (ruleRepository == null) return;
      pending.putIfAbsent(
        'fallback-rules',
        () => tagged(
          'fallback-rules',
          guardedRuleLookup(
            () => providerAware == null
                ? _ruleLinesForEpisode(
                    scope,
                    subject,
                    episode,
                    expandAll: expandAll,
                    cancellationToken: workToken,
                  )
                : providerAware.verifiedFallbackLinesExcludingProvider(
                    subject,
                    episode,
                    excludedProviderId: preferredProviderId ?? '',
                    forceRefresh: forceRefresh,
                    cancellationToken: workToken,
                  ),
          ),
        ),
      );
    }

    void startFallbackWork() {
      if (fallbackWorkStarted) return;
      fallbackWorkStarted = true;
      startBackend();
      startFallbackRules();
    }

    void startBackendCandidateProbe() {
      if (backendLines.isEmpty || pending.containsKey('probe')) return;
      final threshold = _now().add(const Duration(seconds: 15));
      final hasCandidate = backendLines.any(
        (line) => _canProbeAtStartup(line, threshold),
      );
      if (!hasCandidate) return;
      pending['probe'] = tagged(
        'probe',
        _probeBackendClientCandidates(
          scope,
          backendLines,
          // The two-line limit applies only to verified warmup results.
          // A remembered provider must not hide later usable candidates.
          cancellationToken: workToken,
        ).onError((_, _) => const <PlaybackLine>[]),
      );
    }

    void startAlternativeSettleWindow(List<PlaybackLine> lines) {
      if (lookupIntent == PlaybackLookupIntent.warmup ||
          alternativeSettleStarted ||
          !fallbackWorkStarted ||
          pending.isEmpty ||
          lines.isEmpty) {
        return;
      }
      // currentVerifiedLines already enforces readiness. Only give peers
      // extra time when an ordinary alternative could start on its own.
      if (lines.every(LocalRouteRanker.instance.avoidForAutoplay)) return;
      alternativeSettleStarted = true;
      pending.putIfAbsent(
        'alternative-settle',
        () => tagged(
          'alternative-settle',
          Future<List<PlaybackLine>>.delayed(
            _interactiveAlternativeSettleWindow,
            () => const [],
          ),
        ),
      );
    }

    List<PlaybackLine> currentVerifiedLines() {
      final minExpiry = _now().add(const Duration(seconds: 15));
      final merged =
          mergePlaybackLines(<PlaybackLine>[
                ...preferredRuleLines,
                ...fallbackRuleLines,
                ...genericRuleLines,
                ...probedBackendLines,
                ...backendLines,
              ])
              .where(
                (line) =>
                    !_needsDeviceCheck(line) &&
                    _isVerifiedLookupLine(line, minExpiry),
              )
              .toList();
      if (lookupIntent == PlaybackLookupIntent.warmup || !hasPreferredSignal) {
        return _warmupShortlist(merged, preferredProviderId);
      }
      final preferred = rankPlaybackLinesForStartup(
        merged.where((line) => line.providerId == preferredProviderId),
      );
      final fallbacks = rankPlaybackLinesForStartup(
        merged.where((line) => line.providerId != preferredProviderId),
      );
      return LocalRouteRanker.instance.fallbacksLast(<PlaybackLine>[
        ...preferred.take(1),
        ...fallbacks.take(1),
      ]);
    }

    bool shouldReturn(List<PlaybackLine> lines) {
      if (!hasPreferredSignal) return lines.length >= 2;
      final hasPreferred = lines.any(
        (line) => line.providerId == preferredProviderId,
      );
      final hasFallback = lines.any(
        (line) => line.providerId != preferredProviderId,
      );
      if (lookupIntent == PlaybackLookupIntent.warmup) {
        return hasPreferred && hasFallback;
      }
      return hasPreferred || (preferredHeadStartElapsed && hasFallback);
    }

    try {
      if (lookupIntent == PlaybackLookupIntent.warmup) {
        startPreferredRule();
        startFallbackWork();
      } else {
        startPreferredRule();
        if (!hasRuleProvider) startBackend();
        pending['preferred-head-start'] = tagged(
          'preferred-head-start',
          Future<List<PlaybackLine>>.delayed(
            _interactivePreferredHeadStart,
            () => const <PlaybackLine>[],
          ),
        );
      }

      while (pending.isNotEmpty) {
        final event = await Future.any([...pending.values, cancelled.future]);
        if (event.kind == 'cancelled' || !isCurrentRequest()) {
          return finish(const <PlaybackLine>[]);
        }
        pending.remove(event.kind);
        switch (event.kind) {
          case 'backend':
            backendLines = event.lines;
            startBackendCandidateProbe();
          case 'probe':
            probedBackendLines = event.lines;
            // Verification updates only the matching route/request; a peer
            // with the same ID may carry a different request context.
            for (final line in probedBackendLines) {
              backendLines = _replaceBackendRouteProbe(backendLines, line);
            }
            if (probedBackendLines.isNotEmpty) {
              _cacheBackendPlaybackLines(
                scope,
                subject,
                episode,
                backendLines,
                expandAll: expandAll,
              );
            }
          case 'preferred-rule':
            preferredRuleLines = event.lines;
            if (preferredProviderId != null &&
                event.lines.every(
                  (line) => line.providerId != preferredProviderId,
                )) {
              preferredHeadStartElapsed = true;
              pending.remove('preferred-head-start');
              startFallbackWork();
            }
          case 'fallback-rules':
            if (providerAware == null) {
              genericRuleLines = event.lines;
            } else {
              fallbackRuleLines = event.lines;
            }
          case 'preferred-head-start':
            preferredHeadStartElapsed = true;
            startFallbackWork();
          case 'alternative-settle':
            alternativeSettleElapsed = true;
        }
        final lines = currentVerifiedLines();
        if (lines.isNotEmpty) onVerifiedLines?.call(lines);
        startAlternativeSettleWindow(lines);
        if (lines.isNotEmpty &&
            lines.every(LocalRouteRanker.instance.avoidForAutoplay)) {
          if (event.kind == 'ad-grace') return finish(lines);
          startFallbackWork();
          if (pending.keys.every((key) => key == 'ad-grace')) {
            return finish(lines);
          }
          if (lines.every(LocalRouteRanker.instance.isLastResort)) {
            continue;
          }
          pending.putIfAbsent(
            'ad-grace',
            () => tagged(
              'ad-grace',
              Future<List<PlaybackLine>>.delayed(
                LocalRouteRanker.alternativeWait,
                () => const [],
              ),
            ),
          );
          continue;
        }
        if (shouldReturn(lines) &&
            (alternativeSettleElapsed ||
                event.kind == 'preferred-rule' ||
                (event.kind == 'backend' && !pending.containsKey('probe')) ||
                lines.map((line) => line.id).toSet().length >= 2)) {
          return finish(lines);
        }
      }

      return finish(
        isCurrentRequest() ? currentVerifiedLines() : const <PlaybackLine>[],
      );
    } finally {
      finish(const <PlaybackLine>[]);
    }
  }

  // Keep one slot for an independent provider when possible. If the saved
  // provider is missing or is the only responder, a second distinct route
  // is still a useful fallback. Cap verification work at two requests.
  static List<PlaybackLine> _warmupShortlist(
    Iterable<PlaybackLine> lines,
    String? preferredProviderId,
  ) {
    final ranked = rankPlaybackLinesForStartup(lines);
    if (ranked.length < 2) return ranked;
    final primary =
        ranked
            .where(
              (line) =>
                  line.providerId == preferredProviderId &&
                  !LocalRouteRanker.instance.avoidForAutoplay(line),
            )
            .firstOrNull ??
        ranked.first;
    final distinct = ranked.where(
      (line) =>
          line.id != primary.id && line.url?.trim() != primary.url?.trim(),
    );
    // Different request headers can still qualify independently, even if the
    // warmup cache ultimately keeps only one entry for a shared URL or ID.
    final second =
        distinct
            .where(
              (line) =>
                  line.providerId != primary.providerId &&
                  !LocalRouteRanker.instance.avoidForAutoplay(line),
            )
            .firstOrNull ??
        distinct.firstOrNull ??
        ranked.where((line) => !identical(line, primary)).firstOrNull;
    return List<PlaybackLine>.unmodifiable([primary, ?second]);
  }

  static bool _needsDeviceCheck(PlaybackLine line) =>
      !line.clientVerified &&
      (line.requiresClientProbe || line.cacheState == 'stale');

  static bool _canProbeAtStartup(PlaybackLine line, DateTime minExpiry) =>
      _needsDeviceCheck(line) &&
      (line.requiresClientProbe || (line.available && line.serverVerified)) &&
      ((line.url?.trim().isNotEmpty ?? false) || line.clientResolver != null) &&
      (line.expiresAt == null || line.expiresAt!.isAfter(minExpiry));

  static bool _isVerifiedLookupLine(PlaybackLine line, DateTime minExpiry) {
    if (!line.available || (!line.serverVerified && !line.clientVerified)) {
      return false;
    }
    final url = Uri.tryParse(line.url?.trim() ?? '');
    if (url == null ||
        (url.scheme != 'http' && url.scheme != 'https') ||
        url.host.isEmpty) {
      return false;
    }
    final expiresAt = line.expiresAt;
    return expiresAt == null || expiresAt.isAfter(minExpiry);
  }

  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope();
    final prefetched = _episodeWarmupCache.read(
      _episodePrefetchKey(scope, subject, episode),
      minValidity: minValidity,
    );
    final cached = <PlaybackLine>[
      if (prefetched != null) ...prefetched.allLines,
    ];
    final lookupKey = _backendPlaybackLookupKey(
      scope,
      _services,
      subject,
      episode,
    );
    if (lookupKey != null) {
      final backend = _backendCache.read(lookupKey, minValidity: minValidity);
      if (backend != null) cached.addAll(backend);
    }
    // The backend snapshot often predates the device check. Do not replace
    // the ready warmup with its stale or still-pending server version.
    final unique = <String, PlaybackLine>{};
    for (final line in cached) {
      if (!line.available ||
          LocalRouteRanker.instance.avoidForAutoplay(line) ||
          (!line.serverVerified && !line.clientVerified) ||
          (line.url?.trim().isEmpty ?? true)) {
        continue;
      }
      if (unique[line.id]?.clientVerified != true) unique[line.id] = line;
    }
    final preferred = preferredProviderId?.trim();
    if (preferred != null && preferred.isNotEmpty) {
      for (final line in unique.values) {
        if (line.providerId == preferred) return line;
      }
    }
    return unique.values.firstOrNull;
  }

  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope();
    return _episodeWarmupCache.read(
      _episodePrefetchKey(scope, subject, episode),
      minValidity: minValidity,
    );
  }

  Future<List<PlaybackLine>> prepareSingleBackupForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required PlaybackLine currentLine,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final scope = _scope();
    if (!_isCurrent(scope) || cancellationToken?.isCancelled == true) {
      return const [];
    }
    // The server may return only aliases of the current caption-heavy
    // video. Allow one bounded lookup among other enabled rules for these
    // opens and for rule-based playback. Keep ordinary server opens cheap.
    ProviderAwarePlaybackSourceRepository? rules;
    final ranker = LocalRouteRanker.instance;
    if (!currentLine.isLive &&
        currentLine is! MediaLibraryPlaybackLine &&
        _ruleState.enabledIds.isNotEmpty &&
        (_ruleState.enabledIds.contains(currentLine.providerId) ||
            ranker.hasAdRisk(currentLine))) {
      try {
        final repository = _ruleRepository(_ruleState);
        if (repository is ProviderAwarePlaybackSourceRepository) {
          rules = repository as ProviderAwarePlaybackSourceRepository;
        }
      } catch (_) {
        // A rule failure must not prevent server recovery.
      }
    }
    final token = RulePlaybackCancellationToken();
    final unlink = cancellationToken?.register(token.cancel);
    _activeLookupTokens.add(token);
    final stopped = Completer<List<PlaybackLine>>();
    token.register(() => stopped.complete(const []));
    bool suitable(PlaybackLine line) =>
        line.episodeId == episode.id &&
        !line.isLive &&
        !playbackRepeatsMediaRequest(currentLine, line) &&
        _isVerifiedLookupLine(line, _now().add(const Duration(seconds: 15))) &&
        !_needsDeviceCheck(line) &&
        !ranker.avoidForAutoplay(line);
    try {
      final server = _singleBackendBackup(
        scope,
        subject,
        episode,
        currentLine,
        token,
      ).onError((_, _) => const <PlaybackLine>[]);
      if (rules == null) return await server;
      final early = await server.timeout(
        const Duration(milliseconds: 900),
        onTimeout: () => const [],
      );
      if (!_isCurrent(scope) || token.isCancelled) return const [];
      if (early.any(suitable)) return early;
      final alternate = rules;
      final local =
          Future.any([
                stopped.future,
                Future.sync(
                  () => alternate.verifiedFallbackLinesExcludingProvider(
                    subject,
                    episode,
                    excludedProviderId: currentLine.providerId,
                    cancellationToken: token,
                  ),
                ),
              ])
              .timeout(
                const Duration(seconds: 8),
                onTimeout: () => const <PlaybackLine>[],
              )
              .onError((_, _) => const <PlaybackLine>[])
              .then((lines) {
                return lines
                    .where(
                      (line) =>
                          line.providerId != currentLine.providerId &&
                          _ruleState.enabledIds.contains(line.providerId) &&
                          line.url?.trim() != currentLine.url?.trim() &&
                          line.clientVerified &&
                          suitable(line),
                    )
                    .take(1)
                    .toList();
              });
      // An empty response loses only its own slot. Stop the other lookup as
      // soon as either side delivers a usable low-risk spare.
      final result = await Future.any([
        stopped.future,
        server.then<List<PlaybackLine>>((lines) async {
          if (lines.any(suitable)) return lines;
          final other = await local;
          return other.isEmpty ? lines : other;
        }),
        local.then<List<PlaybackLine>>(
          (lines) => lines.isEmpty ? server : lines,
        ),
      ]);
      return _isCurrent(scope) && !token.isCancelled ? result : const [];
    } finally {
      unlink?.call();
      _activeLookupTokens.remove(token);
      token.cancel();
    }
  }

  Future<List<PlaybackLine>> _singleBackendBackup(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine currentLine,
    RulePlaybackCancellationToken token,
  ) async {
    final attempted = <Object>{};
    var checked = const <PlaybackLine>[];
    bool active() => _isCurrent(scope) && !token.isCancelled;
    bool isOther(PlaybackLine line) =>
        !playbackRepeatsMediaRequest(currentLine, line);
    bool ready(PlaybackLine line) =>
        isOther(line) &&
        _isVerifiedLookupLine(line, _now().add(const Duration(seconds: 15))) &&
        !_needsDeviceCheck(line);

    // The first partial response can still contain just the current route and
    // failed quick candidates. Collect at most one more snapshot, sharing the
    // same three sequential device checks rather than restarting the scan.
    for (
      var round = 0;
      round < 2 && round < _backendFullRefreshAttempts;
      round++
    ) {
      if (round > 0) await _waitForBackendRefresh(token);
      if (!active()) return const [];
      final snapshot = await _backendLinesForEpisode(
        scope,
        subject,
        episode,
        expandAll: true,
        cancellationToken: token,
      );
      if (!active()) return const [];
      checked = _mergeBackendRouteUpdates(checked, snapshot);
      final ranker = LocalRouteRanker.instance;
      final backup = ranker.fallbacksLast(checked.where(ready)).firstOrNull;
      final penalty = backup == null ? null : ranker.autoplayPenalty(backup);
      if (penalty == 0) break;
      final candidates = _backendLinesNeedingBackgroundProbe(checked).where(
        (line) =>
            isOther(line) &&
            (penalty == null || ranker.autoplayPenalty(line) < penalty) &&
            (line.requiresClientProbe || line.cacheState == 'stale') &&
            !attempted.contains(_backendRouteRequestKey(line)),
      );
      final probed = await probeSinglePlaybackBackupSequentially(
        ranker.fallbacksLast(_prioritizeProbeHosts(candidates)),
        maxCandidates: 3 - attempted.length,
        cancellationToken: token,
        verify: (candidate) {
          attempted.add(_backendRouteRequestKey(candidate));
          return _verifyWithinBudget(
            candidate,
            parent: token,
            budget: _backgroundProbeTimeout,
            enrichMetadata: false,
          );
        },
      );
      if (!active()) return const [];
      for (final verified in probed) {
        checked = _replaceBackendRouteProbe(checked, verified);
      }
      if (checked.any(
            (line) => ready(line) && !ranker.avoidForAutoplay(line),
          ) ||
          !snapshot.any((line) => line.cacheState == 'partial')) {
        break;
      }
    }
    return checked;
  }

  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async* {
    final scope = _scope();
    final token = cancellationToken ?? RulePlaybackCancellationToken();
    if (!_isCurrent(scope) || token.isCancelled) return;
    final previous = _emptyQuickAttempt[token];
    _emptyQuickAttempt[token] = null;
    final skipQuick =
        previous != null &&
        previous.episode == _episodePrefetchKey(scope, subject, episode) &&
        previous.until.isAfter(_now());
    // Never serialize a full scan, private media or local rules behind a
    // second network round trip. Each producer can publish independently.
    final backendToken = RulePlaybackCancellationToken();
    Stream<PlaybackLineLookupUpdate> backendUpdates(
      RulePlaybackCancellationToken token,
    ) async* {
      var checked = const <PlaybackLine>[];
      final scheduled = <Object, PlaybackLine>{};
      var scheduledHttpProbes = 0;
      var scheduledWebViewResolves = 0;
      var completed = 0;
      var discoveryPending = false;
      final inFlightProbes = <Future<void>>{};
      Future<PlaybackLine> verify(PlaybackLine line) async {
        while (inFlightProbes.length >= _maxBackgroundProbeConcurrency) {
          await Future.any(inFlightProbes);
          if (token.isCancelled || !_isCurrent(scope)) return line;
        }
        if (token.isCancelled || !_isCurrent(scope)) return line;
        if (line.clientResolver != null &&
            checked
                    .where(
                      (item) =>
                          item.available &&
                          (item.url?.trim().isNotEmpty ?? false),
                    )
                    .length >=
                _skipBackgroundWebViewPlayableThreshold) {
          return line;
        }
        final done = Completer<void>();
        inFlightProbes.add(done.future);
        try {
          return await _verifyWithinBudget(
            line,
            parent: token,
            budget: _backgroundProbeTimeout,
            enrichMetadata: true,
          );
        } finally {
          inFlightProbes.remove(done.future);
          done.complete();
        }
      }

      Stream<(List<PlaybackLine>?, PlaybackLine?)> probes(
        List<PlaybackLine> lines,
      ) async* {
        final rawCandidates = _backendLinesNeedingBackgroundProbe(lines);
        final httpCandidates = <PlaybackLine>[];
        final webViewCandidates = <PlaybackLine>[];
        for (final line in rawCandidates) {
          final key = _backendRouteRequestKey(line);
          if (scheduled.containsKey(key)) continue;
          if (line.clientResolver != null) {
            webViewCandidates.add(line);
          } else {
            httpCandidates.add(line);
          }
        }
        final playableCount = checked
            .where(
              (line) =>
                  line.available && (line.url?.trim().isNotEmpty ?? false),
            )
            .length;
        final candidates = <PlaybackLine>[];
        final ordered = LocalRouteRanker.instance.fallbacksLast(
          _prioritizeProbeHosts(httpCandidates),
        );
        for (final line in ordered) {
          if (scheduledHttpProbes >= _maxBackgroundHttpProbes) break;
          final key = _backendRouteRequestKey(line);
          if (scheduled.containsKey(key)) continue;
          scheduled[key] = line;
          scheduledHttpProbes++;
          candidates.add(line);
        }
        if (playableCount < _skipBackgroundWebViewPlayableThreshold) {
          for (final line in webViewCandidates) {
            if (scheduledWebViewResolves >= _maxBackgroundWebViewResolves) {
              break;
            }
            final key = _backendRouteRequestKey(line);
            if (scheduled.containsKey(key)) continue;
            scheduled[key] = line;
            scheduledWebViewResolves++;
            candidates.add(line);
          }
        }
        await for (final line in probePlaybackLinesProgressively(
          candidates,
          maxConcurrent: _maxBackgroundProbeConcurrency,
          cancellationToken: token,
          verify: verify,
        )) {
          yield (null, line);
        }
      }

      Stream<(List<PlaybackLine>?, PlaybackLine?)> expandedEvents() async* {
        // A bounded HTTP response may precede the shared server scan finishing.
        // Keep collecting its snapshots; partial data is never a complete list.
        for (
          var attempt = 0;
          attempt < _backendFullRefreshAttempts;
          attempt++
        ) {
          if (!_isCurrent(scope) || token.isCancelled) return;
          final expanded = await _backendLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: true,
            cancellationToken: token,
          );
          if (!_isCurrent(scope) || token.isCancelled) return;
          // A transport timeout is also returned as an empty list. It cannot
          // certify completion of a previously pending server scan.
          if (expanded.isNotEmpty) {
            discoveryPending = expanded.any(
              (line) => line.cacheState == 'partial',
            );
            yield (expanded, null);
          }
          if (!discoveryPending || attempt + 1 == _backendFullRefreshAttempts) {
            break;
          }
          await _waitForBackendRefresh(token);
        }
      }

      Stream<(List<PlaybackLine>?, PlaybackLine?)>
      privateLibraryEvents() async* {
        await for (final line in _mediaLibrary!.lookup(subject, episode)) {
          if (!_isCurrent(scope) || token.isCancelled) return;
          yield ([line], null);
        }
      }

      Stream<(List<PlaybackLine>?, PlaybackLine?)> quickEvents() async* {
        if (skipQuick) return;
        final quick = await _backendLinesForEpisode(
          scope,
          subject,
          episode,
          cancellationToken: token,
        );
        if (!_isCurrent(scope) || token.isCancelled) return;
        yield (mergePlaybackLines(quick), null);
      }

      const quickIndex = 0;
      const expandedIndex = 1;
      final iterators = [
        StreamIterator(quickEvents()),
        StreamIterator(expandedEvents()),
        if (_mediaLibrary != null && _usesBackendPlayback(subject))
          StreamIterator(privateLibraryEvents()),
      ];
      final next = <int, Future<(int, bool)>>{
        for (var i = 0; i < iterators.length; i++)
          i: iterators[i].moveNext().then((hasNext) => (i, hasNext)),
      };
      try {
        while (next.isNotEmpty) {
          final (index, hasNext) = await Future.any(next.values);
          next.remove(index);
          if (!_isCurrent(scope) || token.isCancelled) return;
          if (!hasNext) continue;
          final (discovered, verified) = iterators[index].current;
          if (discovered != null) {
            // A late shortlist may add a route, but cannot resurrect a
            // rejected request or overwrite fresher full-scan metadata.
            Iterable<PlaybackLine> incoming = discovered;
            if (index == quickIndex && checked.isNotEmpty) {
              final existing = checked.map(_backendRouteRequestKey).toSet();
              incoming = discovered.where(
                (line) => !existing.contains(_backendRouteRequestKey(line)),
              );
            }
            checked = _mergeBackendRouteUpdates(checked, incoming);
            if (index == expandedIndex || index == quickIndex) {
              // A partial reply can contain the first working alternative. Probe
              // it alongside the next poll, using the same request keys, total
              // budgets and four shared slots as the initial quick wave.
              final wave = StreamIterator(probes(checked));
              final waveIndex = iterators.length;
              iterators.add(wave);
              next[waveIndex] = wave.moveNext().then(
                (hasNext) => (waveIndex, hasNext),
              );
            }
          }
          if (verified != null) {
            final key = _backendRouteRequestKey(verified);
            // An authoritative full response may have upgraded this request
            // while the quick candidate was in flight. Ignore that old probe,
            // even on success: it cannot downgrade or replace the new version.
            if (checked.any(
              (line) =>
                  _backendRouteRequestKey(line) == key &&
                  identical(line, scheduled[key]),
            )) {
              checked = _replaceBackendRouteProbe(checked, verified);
            }
            completed++;
          }
          yield PlaybackLineLookupUpdate(
            lines: checked,
            completedRules: completed,
            totalRules:
                scheduled.length + (next.containsKey(expandedIndex) ? 1 : 0),
            phase: verified == null
                ? PlaybackLineLookupPhase.discovery
                : PlaybackLineLookupPhase.verification,
          );
          next[index] = iterators[index].moveNext().then(
            (hasNext) => (index, hasNext),
          );
        }
      } finally {
        if (next.isNotEmpty) token.cancel();
        await Future.wait(iterators.map((iterator) => iterator.cancel()));
      }
      if (!_isCurrent(scope) || token.isCancelled) return;
      yield PlaybackLineLookupUpdate(
        lines: checked,
        completedRules: scheduled.isEmpty ? 1 : scheduled.length,
        totalRules: scheduled.isEmpty ? 1 : scheduled.length,
        phase: PlaybackLineLookupPhase.complete,
        timedOut: discoveryPending,
      );
    }

    final ruleState = _ruleState;
    final unlinkBackend = token.register(backendToken.cancel);
    if (!_mayHaveRuleProviders(ruleState)) {
      try {
        yield* backendUpdates(backendToken);
      } finally {
        unlinkBackend();
        backendToken.cancel();
      }
      return;
    }
    final backendIterator = StreamIterator<PlaybackLineLookupUpdate>(
      backendUpdates(backendToken),
    );
    final ruleIterator = StreamIterator<PlaybackLineLookupUpdate>(
      _ruleRepository(
        ruleState,
      ).lineUpdatesForEpisode(subject, episode, cancellationToken: token),
    );
    Future<bool>? backendNext = backendIterator.moveNext();
    Future<bool>? ruleNext = ruleIterator.moveNext();
    var backendDone = false;
    var ruleDone = false;
    PlaybackLineLookupUpdate? latestBackendUpdate;
    PlaybackLineLookupUpdate? latestRuleUpdate;

    PlaybackLineLookupUpdate combined({bool complete = false}) =>
        PlaybackLineLookupUpdate(
          lines: mergePlaybackLines(<PlaybackLine>[
            ...?latestBackendUpdate?.lines,
            ...?latestRuleUpdate?.lines,
          ]),
          completedRules:
              (latestBackendUpdate?.completedRules ?? 0) +
              (latestRuleUpdate?.completedRules ?? 0),
          totalRules:
              (latestBackendUpdate?.totalRules ?? 1) +
              (latestRuleUpdate?.totalRules ?? 0),
          phase: complete
              ? PlaybackLineLookupPhase.complete
              : latestRuleUpdate?.phase ==
                        PlaybackLineLookupPhase.verification ||
                    latestBackendUpdate?.phase ==
                        PlaybackLineLookupPhase.verification
              ? PlaybackLineLookupPhase.verification
              : PlaybackLineLookupPhase.discovery,
          timedOut:
              (latestBackendUpdate?.timedOut ?? false) ||
              (latestRuleUpdate?.timedOut ?? false),
          resolvedProviderId: latestRuleUpdate?.resolvedProviderId,
        );

    try {
      while (!backendDone || !ruleDone) {
        final event = await Future.any(<Future<({String kind, bool hasValue})>>[
          if (!backendDone)
            backendNext!.then(
              (hasValue) => (kind: 'backend', hasValue: hasValue),
            ),
          if (!ruleDone)
            ruleNext!.then((hasValue) => (kind: 'rules', hasValue: hasValue)),
        ]);
        if (!_isCurrent(scope) || token.isCancelled) return;
        var changed = false;
        if (event.kind == 'backend') {
          if (!event.hasValue) {
            backendDone = true;
            backendNext = null;
          } else {
            latestBackendUpdate = backendIterator.current;
            backendNext = backendIterator.moveNext();
            changed = true;
          }
        } else if (!event.hasValue) {
          ruleDone = true;
          ruleNext = null;
        } else {
          latestRuleUpdate = ruleIterator.current;
          ruleNext = ruleIterator.moveNext();
          changed = true;
        }
        if (changed) yield combined();
      }
    } finally {
      unlinkBackend();
      backendToken.cancel();
      await backendIterator.cancel();
      await ruleIterator.cancel();
    }
    if (!_isCurrent(scope) || token.isCancelled) return;
    yield combined(complete: true);
  }

  Future<void> _waitForBackendRefresh(
    RulePlaybackCancellationToken token,
  ) async {
    if (token.isCancelled || _backendFullRefreshDelay == Duration.zero) return;
    final done = Completer<void>();
    final timer = Timer(_backendFullRefreshDelay, () {
      if (!done.isCompleted) done.complete();
    });
    final unlink = token.register(() {
      if (!done.isCompleted) done.complete();
    });
    try {
      await done.future;
    } finally {
      timer.cancel();
      unlink();
    }
  }

  void prefetchPlayback(AnimeSubject subject, List<AnimeEpisode> episodes) {
    final scope = _scope();
    if (episodes.isEmpty || !_usesBackendPlayback(subject)) return;
    final historyEpisode = _history
        .where((item) => sameSubjectIdentity(item.subject, subject))
        .map((item) => item.episode)
        .whereType<AnimeEpisode>()
        .firstOrNull;
    final episode =
        historyEpisode != null &&
            episodes.any((item) => item.id == historyEpisode.id)
        ? historyEpisode
        : episodes.first;
    _startPrefetch(
      scope,
      subject,
      episode,
      cacheEpisode: false,
      preferredProviderId: null,
      forceRefresh: false,
    );
  }

  Future<void> prefetchPlaybackForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final scope = _scope();
    if (cancellationToken?.isCancelled == true ||
        !_isPrefetchableSubject(subject)) {
      return;
    }
    final key = _prefetchJobKey(scope, subject, episode, episodeCache: true);
    if (forceRefresh) {
      _prefetchTokens[key]?.cancel();
      _prefetches.remove(key);
      _prefetchTokens.remove(key);
      _episodeWarmupCache.remove(_episodePrefetchKey(scope, subject, episode));
    }
    final existing = _prefetches[key];
    if (existing != null) {
      await existing;
      return;
    }
    final token = cancellationToken ?? RulePlaybackCancellationToken();
    _prefetchTokens[key] = token;
    late final Future<void> prefetch;
    prefetch =
        _prefetchAndRankPlayback(
          scope,
          subject,
          episode,
          cancellationToken: token,
          cacheEpisode: true,
          preferredProviderId: preferredProviderId,
          forceRefresh: forceRefresh,
        ).whenComplete(() {
          if (identical(_prefetches[key], prefetch)) {
            _prefetches.remove(key);
            _prefetchTokens.remove(key);
          }
        });
    _prefetches[key] = prefetch;
    await prefetch;
  }

  void _startPrefetch(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool cacheEpisode,
    required String? preferredProviderId,
    required bool forceRefresh,
  }) {
    final key = _prefetchJobKey(
      scope,
      subject,
      episode,
      episodeCache: cacheEpisode,
    );
    if (_prefetches.containsKey(key)) return;
    final token = RulePlaybackCancellationToken();
    late final Future<void> prefetch;
    prefetch =
        _prefetchAndRankPlayback(
          scope,
          subject,
          episode,
          cancellationToken: token,
          cacheEpisode: cacheEpisode,
          preferredProviderId: preferredProviderId,
          forceRefresh: forceRefresh,
        ).onError((_, _) {}).whenComplete(() {
          if (identical(_prefetches[key], prefetch)) {
            _prefetches.remove(key);
            _prefetchTokens.remove(key);
          }
        });
    _prefetches[key] = prefetch;
    _prefetchTokens[key] = token;
  }

  void clearCaches() => _invalidateAsyncWork();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _loaded = false;
    _invalidateScope();
  }

  Future<void> _prefetchAndRankPlayback(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required RulePlaybackCancellationToken cancellationToken,
    required bool cacheEpisode,
    required String? preferredProviderId,
    required bool forceRefresh,
  }) async {
    final preferred = LocalRouteRanker.instance.preferredProvider(
      preferredProviderId,
    );
    // Publish a verified primary as soon as it is ready. The bounded backup
    // lookup may continue, but must never hide a route at an early transition.
    void publishReady(Iterable<PlaybackLine> lines) {
      if (!cacheEpisode ||
          !_isCurrent(scope) ||
          cancellationToken.isCancelled) {
        return;
      }
      _cacheEpisodeWarmup(
        scope,
        subject,
        episode,
        lines.where((line) => line.clientVerified),
        preferredProviderId: preferred,
      );
    }

    final lines = cacheEpisode
        ? await _linesForEpisodeWithPreference(
            scope,
            subject,
            episode,
            expandAll: false,
            forceRefresh: forceRefresh,
            preferredProviderId: preferred,
            lookupIntent: PlaybackLookupIntent.warmup,
            cancellationToken: cancellationToken,
            onVerifiedLines: publishReady,
          )
        : await linesForEpisode(
            subject,
            episode,
            forceRefresh: forceRefresh,
            preferredProviderId: preferred,
            cancellationToken: cancellationToken,
          );
    if (!_isCurrent(scope) || cancellationToken.isCancelled) return;
    var candidates = cacheEpisode
        ? lines.toList(growable: true)
        : lines
              .where(
                (line) =>
                    line.providerId.startsWith('zeluna:') ||
                    line.providerId.startsWith('aggregate.') ||
                    line.providerId.startsWith('crawler.') ||
                    line.sourceInventoryId.isNotEmpty,
              )
              .toList(growable: true);
    if (candidates.isEmpty) return;
    if (preferred != null && preferred.isNotEmpty) {
      candidates.sort((a, b) {
        final aPreferred = a.providerId == preferred;
        final bPreferred = b.providerId == preferred;
        if (aPreferred == bPreferred) return 0;
        return aPreferred ? -1 : 1;
      });
    }

    candidates = LocalRouteRanker.instance.fallbacksLast(candidates);
    final refreshThreshold = _now().add(const Duration(seconds: 15));
    // Qualify one version per request before probing. An already client-checked
    // route must not be re-probed through an obsolete trust version; independent
    // requests still retain mergePlaybackLines' trust-sensitive identity.
    final probeCandidates =
        _mergeBackendRouteUpdates(
              candidates.where(
                (line) =>
                    line.available &&
                    line.clientVerified &&
                    (line.expiresAt == null ||
                        line.expiresAt!.isAfter(refreshThreshold)),
              ),
              candidates,
            )
            .where(
              (line) =>
                  !line.clientVerified &&
                  (line.serverVerified || line.requiresClientProbe) &&
                  ((line.url?.trim().isNotEmpty ?? false) ||
                      line.clientResolver != null) &&
                  (line.expiresAt == null ||
                      line.expiresAt!.isAfter(refreshThreshold)),
            )
            .take(cacheEpisode ? 2 : 3)
            .toList(growable: false);
    await for (final verified in probePlaybackLinesProgressively(
      probeCandidates,
      maxConcurrent: cacheEpisode ? 2 : 3,
      cancellationToken: cancellationToken,
      verify: (line) => verifyPlaybackLine(
        line,
        enrichMetadata: false,
        cancellationToken: cancellationToken,
      ),
    )) {
      if (!_isCurrent(scope) || cancellationToken.isCancelled) return;
      candidates = _replaceBackendRouteProbe(candidates, verified);
      publishReady(candidates);
    }
    if (!_isCurrent(scope) || cancellationToken.isCancelled) return;
    final ranked = rankPlaybackLinesForStartup(candidates);
    if (cacheEpisode) {
      _cacheEpisodeWarmup(
        scope,
        subject,
        episode,
        ranked,
        preferredProviderId: preferred,
      );
    } else {
      _cacheBackendPlaybackLines(scope, subject, episode, ranked);
    }
  }

  void _cacheEpisodeWarmup(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
    Iterable<PlaybackLine> lines, {
    required String? preferredProviderId,
  }) {
    final minExpiry = _now().add(const Duration(seconds: 15));
    final ordered = _warmupShortlist(
      lines.where((line) => _isVerifiedLookupLine(line, minExpiry)),
      preferredProviderId,
    );
    if (ordered.isEmpty) return;
    _episodeWarmupCache.write(
      _episodePrefetchKey(scope, subject, episode),
      episodeIdentity: episode.identityKey(subjectKey: subject.identityKey),
      primary: ordered.first,
      fallbacks: ordered.skip(1).take(1),
      preferredProviderId: preferredProviderId,
    );
  }

  Future<List<PlaybackLine>> _backendLinesForEpisode(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    if (!_isCurrent(scope) || cancellationToken?.isCancelled == true) {
      return Future.value(const <PlaybackLine>[]);
    }
    final services = _services;
    final lookupKey = _backendPlaybackLookupKey(
      scope,
      services,
      subject,
      episode,
      expandAll: expandAll,
    );
    if (lookupKey == null) return Future.value(const <PlaybackLine>[]);
    if (forceRefresh) {
      _backendLookups.remove(lookupKey)?.cancel();
      _backendCache.remove(lookupKey);
    }

    var operation = _backendLookups[lookupKey];
    if (operation == null && !forceRefresh) {
      final cached = _backendCache.read(lookupKey);
      if (cached != null) return Future.value(cached);
    }
    if (operation == null) {
      operation = _PlaybackLookupOperation();
      _backendLookups[lookupKey] = operation;
      final ownedOperation = operation;
      ownedOperation.future =
          Future<List<PlaybackLine>>.sync(() {
                final repository = _backendRepository(services);
                if (repository == null) return const <PlaybackLine>[];
                return repository.linesForEpisodeMode(
                  subject,
                  episode,
                  expandAll: expandAll,
                  cancellationToken: ownedOperation.token,
                );
              })
              .timeout(
                const Duration(seconds: 20),
                onTimeout: () {
                  ownedOperation.token.cancel();
                  return const <PlaybackLine>[];
                },
              )
              .onError((_, _) => const <PlaybackLine>[])
              .then((lines) {
                ownedOperation.settled = true;
                if (identical(_backendLookups[lookupKey], ownedOperation)) {
                  _backendLookups.remove(lookupKey);
                  if (_isCurrent(scope) && !ownedOperation.token.isCancelled) {
                    if (!lines.any((line) => line.cacheState == 'partial')) {
                      _backendCache.write(lookupKey, lines);
                    }
                  }
                }
                return List<PlaybackLine>.unmodifiable(lines);
              });
    }

    return _subscribeToLookup(
      lookupKey,
      operation,
      lookups: _backendLookups,
      cancellationToken: cancellationToken,
    );
  }

  Future<List<PlaybackLine>> _subscribeToLookup(
    String lookupKey,
    _PlaybackLookupOperation operation, {
    required Map<String, _PlaybackLookupOperation> lookups,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancelled == true) {
      return const <PlaybackLine>[];
    }
    operation.subscribers++;
    final callerCancelled = Completer<List<PlaybackLine>>();
    final unlinkCaller = cancellationToken?.register(() {
      if (operation.subscribers == 1 &&
          !operation.settled &&
          identical(lookups[lookupKey], operation)) {
        lookups.remove(lookupKey);
        operation.cancel();
      }
      if (!callerCancelled.isCompleted) {
        callerCancelled.complete(const <PlaybackLine>[]);
      }
    });
    try {
      return await Future.any<List<PlaybackLine>>(<Future<List<PlaybackLine>>>[
        operation.future,
        operation.stopped.future.then((_) => const <PlaybackLine>[]),
        if (cancellationToken != null) callerCancelled.future,
      ]);
    } finally {
      unlinkCaller?.call();
      operation.subscribers--;
      if (operation.subscribers == 0 && !operation.settled) {
        if (identical(lookups[lookupKey], operation)) {
          lookups.remove(lookupKey);
        }
        operation.cancel();
      }
    }
  }

  Future<List<PlaybackLine>> _ruleLinesForEpisode(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    String? preferredProviderId,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (!_isCurrent(scope) || !_mayHaveRuleProviders(_ruleState)) {
      return const [];
    }
    final repository = _ruleRepository(_ruleState);
    final preferred = preferredProviderId?.trim();
    final preferredRepository = repository is PreferredPlaybackSourceRepository
        ? repository as PreferredPlaybackSourceRepository
        : null;
    final lookup =
        preferred == null || preferred.isEmpty || preferredRepository == null
        ? repository.linesForEpisodeMode(
            subject,
            episode,
            expandAll: expandAll,
            cancellationToken: cancellationToken,
          )
        : preferredRepository.linesForEpisodeWithPreferredProvider(
            subject,
            episode,
            preferredProviderId: preferred,
            expandAll: expandAll,
            cancellationToken: cancellationToken,
          );
    final lines = await lookup
        .timeout(
          const Duration(seconds: 12),
          onTimeout: () => const <PlaybackLine>[],
        )
        .onError((_, _) => const <PlaybackLine>[]);
    return _isCurrent(scope) && cancellationToken?.isCancelled != true
        ? lines
        : const <PlaybackLine>[];
  }

  static bool _mayHaveRuleProviders(RulePluginState state) =>
      state.enabledIds.isNotEmpty || state.customRules.isNotEmpty;

  // Timing out a verifier must release its slot, not cancel peer routes or
  // wait for an unresponsive request to acknowledge the cancellation.
  Future<PlaybackLine> _verifyWithinBudget(
    PlaybackLine line, {
    required RulePlaybackCancellationToken parent,
    required Duration budget,
    required bool enrichMetadata,
  }) async {
    if (parent.isCancelled) return line;
    final child = RulePlaybackCancellationToken();
    final cancelled = Completer<PlaybackLine>();
    final unlink = parent.register(child.cancel);
    final unlinkChild = child.register(() => cancelled.complete(line));
    _activeLookupTokens.add(child);
    try {
      final work = verifyPlaybackLine(
        line,
        enrichMetadata: enrichMetadata,
        cancellationToken: child,
      );
      return await Future.any([work, cancelled.future]).timeout(budget);
    } catch (error) {
      return _failedPlaybackProbe(line, timedOut: error is TimeoutException);
    } finally {
      unlink();
      unlinkChild();
      child.cancel();
      _activeLookupTokens.remove(child);
    }
  }

  Future<List<PlaybackLine>> _probeBackendClientCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines, {
    required RulePlaybackCancellationToken cancellationToken,
  }) async {
    final threshold = _now().add(const Duration(seconds: 15));
    final eligible = lines.where((line) => _canProbeAtStartup(line, threshold));
    final ranker = LocalRouteRanker.instance;
    final candidates = ranker
        .fallbacksLast(_prioritizeProbeHosts(eligible))
        .take(_maxBackendClientProbeCandidates)
        .toList(growable: false);
    if (candidates.isEmpty || cancellationToken.isCancelled) return const [];
    // A stuck first wave must leave time to try later hosts. Preserve the
    // whole startup allowance when the shortlist fits in a single wave.
    const slots = 4;
    final waves = (candidates.length + slots - 1) ~/ slots;
    final perProbe = _interactiveProbeBudget ~/ waves;
    final checked = <PlaybackLine>[];
    final group = RulePlaybackCancellationToken();
    final unlink = cancellationToken.register(group.cancel);
    Timer? backupDeadline;
    PlaybackLine? backup;
    try {
      await for (final line in probePlaybackLinesProgressively(
        candidates,
        maxConcurrent: slots,
        cancellationToken: group,
        verify: (line) => _verifyWithinBudget(
          line,
          parent: group,
          budget: perProbe,
          enrichMetadata: false,
        ),
      )) {
        if (!_isCurrent(scope) || cancellationToken.isCancelled) {
          return const [];
        }
        if (group.isCancelled) break;
        checked.add(line);
        if (line.available) {
          if (!ranker.avoidForAutoplay(line)) return <PlaybackLine>[line];
          backup = backup == null
              ? line
              : ranker.fallbacksLast([backup, line]).first;
          if (ranker.isLastResort(line)) continue;
          backupDeadline ??= Timer(
            LocalRouteRanker.alternativeWait,
            group.cancel,
          );
        }
      }
      if (!_isCurrent(scope) || cancellationToken.isCancelled) return const [];
      return backup == null ? checked : [backup];
    } finally {
      backupDeadline?.cancel();
      unlink();
      group.cancel();
    }
  }

  String? _backendPlaybackLookupKey(
    _PlaybackDiscoveryScope scope,
    ExternalServiceSettings services,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
  }) {
    final service = SettingsController.playbackBackendService(services);
    final endpoint = ZelunaBackendPlaybackRepository.normalizeBaseUrl(
      services.playbackBackendEndpoint,
      service: service,
      allowInsecureSelfHosted: services.allowInsecurePlaybackBackend,
    );
    if (!services.playbackBackendEnabled ||
        !_usesBackendPlayback(subject) ||
        endpoint == null) {
      return null;
    }
    return <Object?>[
      scope.accountId,
      scope.contextVersion,
      scope.epoch,
      endpoint,
      service.name,
      services.allowInsecurePlaybackBackend,
      subject.source,
      subject.id,
      episode.id,
      episode.number,
      expandAll,
    ].join('|');
  }

  void _cacheBackendPlaybackLines(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
    Iterable<PlaybackLine> lines, {
    bool expandAll = false,
  }) {
    // A verified playable route is not proof that every source was scanned.
    // Keep this guard at both raw and verified-result cache write boundaries.
    if (!_isCurrent(scope) ||
        lines.any((line) => line.cacheState == 'partial')) {
      return;
    }
    final lookupKey = _backendPlaybackLookupKey(
      scope,
      _services,
      subject,
      episode,
      expandAll: expandAll,
    );
    if (lookupKey != null) _backendCache.write(lookupKey, lines);
  }

  String _prefetchJobKey(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool episodeCache = false,
  }) => <Object?>[
    episodeCache ? 'next-prefetch' : 'detail-prefetch',
    scope.accountId,
    scope.contextVersion,
    scope.epoch,
    subject.identityKey,
    episode.identityKey(subjectKey: subject.identityKey),
  ].join('|');

  String _episodePrefetchKey(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
  ) => <Object?>[
    'next-episode',
    scope.accountId,
    scope.contextVersion,
    scope.epoch,
    subject.identityKey,
    episode.identityKey(subjectKey: subject.identityKey),
  ].join('|');

  static bool _isPrefetchableSubject(AnimeSubject subject) {
    final source = subject.source.trim().toLowerCase();
    return source != 'direct' && source != 'offline';
  }

  // Spend the limited probe budget on usable alternatives before optional
  // timings. Give independent hosts a turn before checking more mirrors on a
  // single host. This only orders probes; request identities stay distinct.
  static Iterable<PlaybackLine> _prioritizeProbeHosts(
    Iterable<PlaybackLine> candidates,
  ) sync* {
    final hosts = <String>{};
    final mirrors = <PlaybackLine>[];
    final timingOnly = <PlaybackLine>[];
    for (final line in candidates) {
      if (line.available &&
          !line.requiresClientProbe &&
          line.cacheState != 'stale') {
        timingOnly.add(line);
        continue;
      }
      final host =
          line.clientResolver?.pageUrl.host ??
          Uri.tryParse(line.url ?? '')?.host ??
          '';
      if (hosts.add(host)) {
        yield line;
      } else {
        mirrors.add(line);
      }
    }
    yield* mirrors;
    yield* timingOnly;
  }

  List<PlaybackLine> _backendLinesNeedingBackgroundProbe(
    List<PlaybackLine> lines,
  ) {
    final refreshThreshold = DateTime.now().add(const Duration(seconds: 15));
    return lines
        .where(
          (line) =>
              ((line.url?.trim().isNotEmpty ?? false) ||
                  line.clientResolver != null) &&
              (line.requiresClientProbe ||
                  (line.serverVerified &&
                      !line.clientVerified &&
                      // A server timing belongs to its old network/cache.
                      // Stale routes still need the bounded concurrent probe,
                      // otherwise recovery checks them one by one on open.
                      (line.latency == null || line.cacheState == 'stale'))) &&
              (line.expiresAt == null ||
                  line.expiresAt!.isAfter(refreshThreshold)),
        )
        .toList(growable: false);
  }

  void _invalidateScope() {
    _scopeEpoch++;
    _invalidateAsyncWork(incrementEpoch: false);
    _retireRuleRuntimeScope();
  }

  void _retireRuleRuntimeScope() {
    // Retire discovery's repository caches before resetting the injected
    // resolver's account-scoped state. Ordinary refreshes do not enter here.
    RulePlaybackSourceRepository.clearRuntimeCaches();
    _clearRuleRuntimeCaches();
  }

  void _invalidateAsyncWork({bool incrementEpoch = true}) {
    if (incrementEpoch) _scopeEpoch++;
    for (final token in _prefetchTokens.values) {
      token.cancel();
    }
    _prefetchTokens.clear();
    _prefetches.clear();
    for (final operation in _quickLookups.values.toList(growable: false)) {
      operation.cancel();
    }
    _quickLookups.clear();
    for (final token in _activeLookupTokens.toList(growable: false)) {
      token.cancel();
    }
    _activeLookupTokens.clear();
    for (final operation in _backendLookups.values.toList(growable: false)) {
      operation.cancel();
    }
    _backendLookups.clear();
    _backendCache.clear();
    _episodeWarmupCache.clear();
  }

  _PlaybackDiscoveryScope _scope() {
    _ensureNotDisposed();
    if (!_loaded) throw StateError('Playback discovery is not configured.');
    return _PlaybackDiscoveryScope(
      accountId: _accountId,
      contextVersion: _contextVersion,
      epoch: _scopeEpoch,
    );
  }

  bool _isCurrent(_PlaybackDiscoveryScope scope) =>
      !_disposed &&
      _loaded &&
      scope.accountId == _accountId &&
      scope.contextVersion == _contextVersion &&
      scope.epoch == _scopeEpoch &&
      _isContextCurrent(scope.contextVersion);

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('Playback discovery is disposed.');
  }

  static bool _usesBackendPlayback(AnimeSubject subject) {
    final source = subject.source.toLowerCase();
    return source == 'bangumi' || source.startsWith('tmdb:');
  }

  static String _servicesSignature(ExternalServiceSettings services) =>
      <Object?>[
        services.playbackBackendEnabled,
        services.playbackBackendEndpoint.trim(),
        services.playbackBackendSelfHosted,
        services.allowInsecurePlaybackBackend,
      ].join('|');
}

final _rejectedRequestDigests = Expando<String>();

// Verification flags describe a version of one backend route, but are still
// security distinctions between independent routes in mergePlaybackLines.
Object _backendRouteRequestKey(PlaybackLine line) =>
    line.clientResolver != null || line.id.startsWith('client-resolver:')
    ? (line.providerId, line.episodeId, line.id)
    : (
        line.providerId,
        line.episodeId,
        line.id,
        _rejectedRequestDigests[line] ?? stableDigest(line.url ?? ''),
        stableHeaderFingerprint(line.headers),
      );

List<PlaybackLine> _mergeBackendRouteUpdates(
  Iterable<PlaybackLine> previous,
  Iterable<PlaybackLine> updates,
) {
  final versions = <PlaybackLine>[];
  final indexes = <Object, int>{};
  for (final line in [...previous, ...updates]) {
    final key = _backendRouteRequestKey(line);
    final index = indexes[key];
    if (index == null) {
      indexes[key] = versions.length;
      versions.add(line);
    } else if (!versions[index].available && line.available) {
      // Upgrade in place; a later candidate must not downgrade a usable route.
      versions[index] = line;
    }
  }
  return mergePlaybackLines(versions);
}

List<PlaybackLine> _replaceBackendRouteProbe(
  Iterable<PlaybackLine> lines,
  PlaybackLine probe,
) {
  final key = _backendRouteRequestKey(probe);
  return List<PlaybackLine>.unmodifiable([
    for (final line in lines)
      _backendRouteRequestKey(line) == key ? probe : line,
  ]);
}

List<PlaybackLine> mergePlaybackLines(Iterable<PlaybackLine> lines) {
  final merged = <PlaybackLine>[];
  final indexes = <Object, int>{};
  for (final line in lines) {
    final url = line.url ?? '';
    // A URL is playable only in its request and verification context. This
    // ephemeral key must not normalize signed URLs or replace persistent IDs.
    final Object key = line is MediaLibraryPlaybackLine
        ? (MediaLibraryPlaybackLine, line.id)
        : url.isNotEmpty
        ? (
            line.sourceInventoryId.isEmpty
                ? ''
                : (line.sourceInventoryId, line.id, line.queryLocation),
            url,
            stableHeaderFingerprint(line.headers),
            line.publicHttpOnly,
            line.serverVerified,
            line.clientVerified,
            line.requiresClientProbe,
          )
        : (line.providerId, line.id);
    final previousIndex = indexes[key];
    if (previousIndex == null) {
      indexes[key] = merged.length;
      merged.add(line);
    } else if (!merged[previousIndex].available && line.available) {
      merged[previousIndex] = line;
    }
  }
  return List<PlaybackLine>.unmodifiable(merged);
}

List<PlaybackLine> replacePlaybackLine(
  Iterable<PlaybackLine> lines,
  PlaybackLine replacement,
) {
  var replaced = false;
  final result = <PlaybackLine>[];
  for (final line in lines) {
    if (line.id == replacement.id) {
      if (!replaced) result.add(replacement);
      replaced = true;
    } else {
      result.add(line);
    }
  }
  if (!replaced) result.add(replacement);
  return List<PlaybackLine>.unmodifiable(result);
}

final class _PlaybackLookupOperation {
  final RulePlaybackCancellationToken token = RulePlaybackCancellationToken();
  final Completer<void> stopped = Completer<void>();
  late Future<List<PlaybackLine>> future;
  int subscribers = 0;
  bool settled = false;

  void cancel() {
    token.cancel();
    if (!stopped.isCompleted) stopped.complete();
  }
}

final class _PlaybackDiscoveryScope {
  const _PlaybackDiscoveryScope({
    required this.accountId,
    required this.contextVersion,
    required this.epoch,
  });

  final String? accountId;
  final int contextVersion;
  final int epoch;
}
