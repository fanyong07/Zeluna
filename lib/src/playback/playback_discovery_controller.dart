import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/account_scope.dart';
import '../data/playback_prefetch_cache.dart';
import '../data/playback_source_repository.dart';
import '../data/zeluna_backend_playback_repository.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/reviewed_hls.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_models.dart';
import '../rules/rule_playback_resolver.dart';
import '../settings/settings_controller.dart';
import '../sources/media_library_adapter.dart';
import 'catalog_short_clip.dart';
import 'local_route_ranker.dart';
import 'playback_request_identity.dart';
import 'reviewed_playback_requests.dart';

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

bool Function(PlaybackLine) _compatibleEdition(AnimeSubject subject) {
  final movie = subjectContentTypeOf(subject) == SubjectContentType.movie;
  final key = subject.identityKey;
  return (line) => !catalogEditionConflict(line, movie: movie, catalogKey: key);
}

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
// The public quick request has a 4.5 s server budget. An enabled local
// rule can be verified concurrently, but its speed cannot establish that
// the primary catalogue has no match. Never wait for an empty inventory.
const _animationLookupWindow = Duration(seconds: 5);
const _mirrorSettleWindow = Duration(milliseconds: 2400);
const _rememberedSettleWindow = Duration(milliseconds: 220);

enum _LookupStep {
  backend,
  probe,
  rules,
  preferred,
  fallback,
  headStart,
  settle,
  adGrace,
  primaryWait,
  hedge,
  cancelled,
}

typedef _LookupEvent = ({_LookupStep kind, List<PlaybackLine> lines});

/// One lifetime for a lookup, including its delayed decisions. Closing the
/// winner also cancels pending timers, probes and the caller subscription.
final class _LookupRace {
  _LookupRace(
    this.owner,
    this.scope,
    this.subject,
    this.episode, {
    this.forceRefresh = false,
    RulePlaybackCancellationToken? caller,
  }) {
    owner._activeLookupTokens.add(token);
    token.register(
      () => cancelled.complete((
        kind: _LookupStep.cancelled,
        lines: const <PlaybackLine>[],
      )),
    );
    _unlink = caller?.register(token.cancel);
  }

  final PlaybackDiscoveryController owner;
  final _PlaybackDiscoveryScope scope;
  final AnimeSubject subject;
  final AnimeEpisode episode;
  final bool forceRefresh;
  final token = RulePlaybackCancellationToken();
  final cancelled = Completer<_LookupEvent>();
  final pending = <_LookupStep, Future<_LookupEvent>>{};
  late final void Function()? _unlink;
  late final anime = usesAnimationSources(subject);
  var backend = const <PlaybackLine>[];
  var probes = const <PlaybackLine>[];

  bool get current => !token.isCancelled && owner._scope.isCurrent(scope);

  // Start the grace period with the request it protects. Only subscribe
  // when a backup is ready. With no backup the normal timeout still applies.
  Future<_LookupEvent>? _primaryDeadline;

  Future<_LookupEvent> loadBackend({bool expandAll = false}) {
    if (anime && !expandAll) {
      _primaryDeadline = delay(_LookupStep.primaryWait, _animationLookupWindow);
    }
    return tagged(
      _LookupStep.backend,
      owner
          ._backendLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: expandAll,
            forceRefresh: forceRefresh,
            cancellationToken: token,
          )
          .timeout(
            expandAll
                ? const Duration(seconds: 20)
                : PlaybackDiscoveryController._quickBackendDeadline,
            onTimeout: () => const <PlaybackLine>[],
          ),
    );
  }

  bool holdForAnimationSource() {
    final deadline = _primaryDeadline;
    if (deadline == null) return false;
    pending[_LookupStep.primaryWait] = deadline;
    return true;
  }

  void inspectBackend(List<PlaybackLine> lines, {String? preferredProviderId}) {
    pending.remove(_LookupStep.primaryWait);
    final quickAnimation = _primaryDeadline != null;
    _primaryDeadline = null;
    backend = lines;
    if (lines.isEmpty) return;
    final threshold = owner._now().add(const Duration(seconds: 15));
    final candidates = lines.where(
      (line) => PlaybackDiscoveryController._canProbeAtStartup(line, threshold),
    );
    if (candidates.isEmpty) return;
    if (quickAnimation &&
        candidates.any(PlaybackDiscoveryController._preferredMirror)) {
      _primaryDeadline = delay(_LookupStep.primaryWait, _mirrorSettleWindow);
    }
    start(
      _LookupStep.probe,
      owner._probeBackendClientCandidates(
        scope,
        lines,
        catalogKey: subject.identityKey,
        anime: anime,
        preferredProviderId: preferredProviderId,
        cancellationToken: token,
      ),
    );
  }

  // A route ID only narrows the search. All updates still match the
  // submitted request, including headers, signed URLs and rejections.
  // The last check of a repeated request wins, as in sequential updates.
  void applyProbes(List<PlaybackLine> lines) {
    pending.remove(_LookupStep.primaryWait);
    _primaryDeadline = null;
    probes = lines;
    if (lines.isEmpty) return;
    if (lines.length == 1) {
      backend = _replaceBackendRouteProbe(backend, lines.single);
      return;
    }
    final byId = <String, Map<Object, PlaybackLine>>{};
    for (final line in lines) {
      (byId[line.id] ??= {})[_backendProbeRequestKey(line)] = line;
    }
    backend = List<PlaybackLine>.unmodifiable([
      for (final line in backend)
        byId[line.id]?[_backendProbeRequestKey(line)] ?? line,
    ]);
  }

  void cacheBackend(Iterable<PlaybackLine> lines, {bool expandAll = false}) =>
      owner._cacheBackendPlaybackLines(
        scope,
        subject,
        episode,
        lines,
        expandAll: expandAll,
      );

  bool _settleStarted = false;

  void settle() {
    if (_settleStarted || pending.isEmpty) return;
    _settleStarted = true;
    schedule(_LookupStep.settle, _interactiveAlternativeSettleWindow);
  }

  void start(_LookupStep kind, Future<List<PlaybackLine>> work) {
    pending[kind] = tagged(kind, work);
  }

  void schedule(_LookupStep kind, Duration duration) {
    pending.putIfAbsent(kind, () => delay(kind, duration));
  }

  Future<_LookupEvent> tagged(
    _LookupStep kind,
    Future<List<PlaybackLine>> work,
  ) async {
    try {
      return (kind: kind, lines: await work);
    } catch (_) {
      return (kind: kind, lines: const <PlaybackLine>[]);
    }
  }

  Future<_LookupEvent> delay(_LookupStep kind, Duration duration) {
    if (token.isCancelled) return cancelled.future;
    final event = Completer<_LookupEvent>();
    final timer = Timer(
      duration,
      () => event.complete((kind: kind, lines: const <PlaybackLine>[])),
    );
    token.register(timer.cancel);
    return event.future;
  }

  Future<_LookupEvent> next() async {
    final result = await Future.any([...pending.values, cancelled.future]);
    pending.remove(result.kind);
    return result;
  }

  void close() {
    owner._activeLookupTokens.remove(token);
    _unlink?.call();
    token.cancel();
  }
}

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
}) => line.withEvidence(
  outcome: ClientProbeOutcome.retryable,
  sourceErrorCategory: timedOut ? 'probe_timeout' : 'probe_error',
  diagnosticStatus: PlaybackDiscoveryStatus.routeUnavailable,
  message: timedOut ? '本次线路验证超时，可重新搜索全部线路。' : '本次线路验证失败，可重新搜索全部线路。',
);

Future<List<PlaybackLine>> probeSinglePlaybackBackupSequentially(
  Iterable<PlaybackLine> candidates, {
  int maxCandidates = 3,
  String catalogKey = '',
  RulePlaybackCancellationToken? cancellationToken,
  required Future<PlaybackLine> Function(PlaybackLine line) verify,
}) async {
  if (maxCandidates <= 0 || cancellationToken?.isCancelled == true) {
    return const <PlaybackLine>[];
  }
  final checked = <PlaybackLine>[];
  final ranker = LocalRouteRanker.instance;
  int? bestPenalty;
  ReviewedRequests? conflicts;
  for (final candidate in candidates.take(maxCandidates)) {
    if (cancellationToken?.isCancelled == true) break;
    if (conflicts?.contains(candidate) == true) continue;
    if (bestPenalty != null &&
        ranker.autoplayPenalty(candidate) >= bestPenalty) {
      continue;
    }
    final verified = await verify(candidate);
    checked.add(verified);
    if (!verified.available) continue;
    if (verified.reviewedHls?.conflictsWith(catalogKey) == true) {
      conflicts = ReviewedRequests.collect(conflicts, verified);
      continue;
    }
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
            networkTier: ranker.networkOrder(line),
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
       _scope = AccountScopeGate<PlaybackDiscoveryController>(
         notLoaded: 'Playback discovery is not configured.',
         closed: 'Playback discovery is disposed.',
         isContextCurrent: isContextCurrent,
       ),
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
  final AccountScopeGate<PlaybackDiscoveryController> _scope;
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
  final _coldQuickAttempt =
      Expando<
        ({
          String episode,
          DateTime until,
          RuleStartupProgress? rules,
          bool skipQuick,
          Map<Object, PlaybackLine> failed,
        })
      >();
  final Map<String, Future<void>> _prefetches = <String, Future<void>>{};
  final Map<String, RulePlaybackCancellationToken> _prefetchTokens =
      <String, RulePlaybackCancellationToken>{};
  final Set<RulePlaybackCancellationToken> _activeLookupTokens =
      <RulePlaybackCancellationToken>{};

  ExternalServiceSettings _services = const ExternalServiceSettings();
  RulePluginState _ruleState = const RulePluginState();
  List<LibraryEntry> _history = const <LibraryEntry>[];

  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  int get cachedBackendEntries => _backendCache.length;
  int get cachedWarmupEntries => _episodeWarmupCache.length;

  /// Page-local route snapshots expire with the discovery caches, including
  /// service and rule edits that do not change the signed-in account.
  Object get cacheScope => (this, _scope.epoch);

  // A cache flush (e.g. changing playback speed with memory disabled)
  // does not revoke already discovered routes.
  Object _inventoryScope = Object();
  Object get inventoryScope => _inventoryScope;

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
    required ExternalServiceSettings services,
    required RulePluginState ruleState,
    required List<LibraryEntry> history,
  }) {
    final scope = _scope.begin(
      accountId,
      contextVersion,
      retire: _retireAccount,
    );
    _services = services;
    _ruleState = ruleState;
    _history = List<LibraryEntry>.unmodifiable(history);
    _scope.ready(scope);
  }

  void applyServices(
    ExternalServiceSettings services, {
    required int contextVersion,
  }) {
    final scope = _scope.capture();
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
    final scope = _scope.capture();
    if (scope.contextVersion != contextVersion) return;
    final prior = _ruleState;
    if (identical(prior, ruleState)) return;
    _ruleState = ruleState;
    // A bootstrap revision with exactly the same rule inputs shares these
    // collections. Existing searches and prefetches can finish in this scope.
    if (prior.communitySeedVersion != ruleState.communitySeedVersion &&
        identical(prior.customRules, ruleState.customRules) &&
        identical(prior.installedIds, ruleState.installedIds) &&
        identical(prior.enabledIds, ruleState.enabledIds) &&
        identical(prior.uninstalledIds, ruleState.uninstalledIds) &&
        identical(
          prior.approvedPermissionDigests,
          ruleState.approvedPermissionDigests,
        )) {
      return;
    }
    _invalidateAsyncWork();
    _retireRuleRuntimeScope();
  }

  void updateHistory(
    List<LibraryEntry> history, {
    required int contextVersion,
  }) {
    final scope = _scope.capture();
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
    final scope = _scope.capture();
    if (line is MediaLibraryPlaybackLine) return line;
    final verified = await _verifyLine(
      line,
      enrichMetadata: enrichMetadata,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
    if (!_scope.isCurrent(scope) || cancellationToken?.isCancelled == true) {
      return line;
    }
    // Terminal rejections omit their URL. A resolved chapter changes URL,
    // headers and sometimes query location. Remember only the submitted
    // request key for these results, never all rows with a similar id.
    rememberPlaybackRejection(line, verified);
    if (isPendingPlaybackResolver(line) &&
        !identical(line, verified) &&
        playbackSourceSlot(line) == playbackSourceSlot(verified)) {
      _submittedProbeKeys[verified] = playbackProbeKey(line);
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
    final scope = _scope.capture();
    if (cancellationToken?.isCancelled ?? false) return const [];
    final preferred = LocalRouteRanker.instance.preferredProvider(
      preferredProviderId,
    );
    RuleStartupProgress? startup;
    _LookupRace? quickRace;
    Future<List<PlaybackLine>> discoverOnline(
      RulePlaybackCancellationToken? token,
    ) {
      final race = _LookupRace(
        this,
        scope,
        subject,
        episode,
        forceRefresh: forceRefresh,
        caller: token,
      );
      quickRace = race;
      // Full discovery keeps the inventory even when a provider was remembered.
      if (expandAll ||
          (preferred == null || preferred.isEmpty) &&
              lookupIntent == PlaybackLookupIntent.interactive) {
        return _inventoryForEpisode(
          race,
          expandAll: expandAll,
          startup: startup,
        );
      }
      return _verifiedShortlist(race, preferred, lookupIntent);
    }

    Future<List<PlaybackLine>> discover(
      RulePlaybackCancellationToken? token,
    ) async {
      final adapter = _mediaLibrary;
      if (adapter == null || !_usesBackendPlayback(subject)) {
        return discoverOnline(token);
      }
      bool isCurrent() => _scope.isCurrent(scope) && token?.isCancelled != true;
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
      if (!forceRefresh &&
          (preferredProviderId?.trim().isEmpty ?? true) &&
          subjectContentTypeOf(subject) == SubjectContentType.series) {
        startup = operation.rules = RuleStartupProgress();
      }
      final owned = operation;
      owned.future =
          Future<List<PlaybackLine>>.sync(() async {
            final lines = await discover(owned.token);
            owned.probes = quickRace?.probes ?? const [];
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
        _scope.isCurrent(scope)) {
      // The server can return a row for every registered provider even
      // when none supplied a URL or a chapter that the device can resolve.
      final noCandidates = result.every(
        (line) =>
            !line.available &&
            !line.requiresClientProbe &&
            line.clientResolver == null &&
            (line.url?.trim().isEmpty ?? true),
      );
      // The player also expands a shortlist consisting entirely of manual
      // routes. In that case keep polling the server, but qualify the first
      // domestic alternatives just as we do for a ready quick response.
      final waiting =
          usesAnimationSources(subject) &&
          !result.any(
            (line) =>
                line.available &&
                (line.url?.trim().isNotEmpty ?? false) &&
                !LocalRouteRanker.instance.manualOnly(line),
          );
      _coldQuickAttempt[cancellationToken] = noCandidates || waiting
          ? (
              skipQuick: noCandidates,
              failed: {
                for (final line in operation.probes)
                  if (!line.available &&
                      result.contains(line) &&
                      !line.isLive &&
                      line is! MediaLibraryPlaybackLine &&
                      line.clientResolver == null &&
                      _submittedProbeKeys[line] == null &&
                      (rejectedPlaybackProbeKey(line) != null ||
                          line.requiresClientProbe &&
                              line.sourceErrorCategory.isNotEmpty))
                    _backendProbeRequestKey(line): line,
              },
              episode: _episodePrefetchKey(scope, subject, episode),
              until: _now().add(const Duration(seconds: 2)),
              rules: operation.rules,
            )
          : null;
    }
    return result;
  }

  /// Offline jobs persist routes. Only search the public/rule inventory here.
  Future<List<PlaybackLine>> downloadLinesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode,
  ) => _inventoryForEpisode(
    _LookupRace(this, _scope.capture(), subject, episode),
    expandAll: true,
  );

  Future<List<PlaybackLine>> _rankInteractiveCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines,
    String? preferredProviderId,
    RulePlaybackCancellationToken token, {
    bool domesticOnly = false,
  }) async {
    if (!_scope.isCurrent(scope) || token.isCancelled) return const [];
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
    final pool = preferred.isEmpty || _preferredMirror(ready.first)
        ? ready
        : preferred;
    final first = pool.firstOrNull;
    if (first == null || !LocalRouteRanker.canRace(first)) {
      return domesticOnly ? lines : ranked;
    }
    final tier = ranker.cleanlinessTierOf(first);
    final availabilityGroup = _startupAvailabilityGroup(first);
    final verification = _startupVerificationRank(first);
    final networkTier = ranker.networkOrder(first);
    final profile = _startupProfileRank(first);
    if (first.animeMirror &&
        networkTier == 1 &&
        !first.clientVerified &&
        !ranker.avoidForAutoplay(first)) {
      final eligible = pool.where(
        (line) =>
            line.animeMirror &&
            line.serverVerified &&
            !line.clientVerified &&
            LocalRouteRanker.canRace(line) &&
            ranker.networkOrder(line) == networkTier &&
            !ranker.avoidForAutoplay(line) &&
            ranker.cleanlinessTierOf(line) == tier &&
            (first.videoHeight == null ||
                line.videoHeight == null ||
                line.videoHeight! >= first.videoHeight!),
      );
      final requests = <PlaybackRequestKey>{};
      final choices = _prioritizeProbeHosts(eligible, prioritizeAll: true)
          .where((line) => requests.add(playbackMediaRequestKey(line)))
          .take(3)
          .toList();
      if (choices.length < 2) return domesticOnly ? lines : ranked;
      return _qualifyDomesticMirrors(scope, ranked, choices, token);
    }
    if (domesticOnly) return lines;
    // Only compare peers. A quicker response must not outrank a cleaner line,
    // a higher-priority domestic CDN, an already checked route, or a container
    // that starts more efficiently.
    final peers = pool.where(
      (line) =>
          LocalRouteRanker.canRace(line) &&
          _startupAvailabilityGroup(line) == availabilityGroup &&
          ranker.networkOrder(line) == networkTier &&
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
      if (!_scope.isCurrent(scope) || token.isCancelled) return const [];
      return winner == null
          ? ranked
          : [winner, ...ranked.where((line) => !identical(line, winner))];
    } finally {
      unregister();
      if (!token.isCancelled) client.close();
    }
  }

  // CDN nodes sharing a hostname can serve different mirrors or have a
  // broken object. Race the actual media checks, with one deadline for all
  // requests. A hostname timing alone cannot promote a different mirror.
  Future<List<PlaybackLine>> _qualifyDomesticMirrors(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> ranked,
    List<PlaybackLine> choices,
    RulePlaybackCancellationToken token,
  ) async {
    final work = RulePlaybackCancellationToken();
    final detach = token.register(work.cancel);
    final ranker = LocalRouteRanker.instance;
    const ceiling = Duration(milliseconds: 800);
    try {
      await for (final hit in probePlaybackLinesProgressively(
        choices,
        maxConcurrent: choices.length,
        cancellationToken: work,
        verify: (line) => _verifyWithinBudget(
          line,
          parent: work,
          enrichMetadata: false,
          budget: _interactiveProbeBudget < ceiling
              ? _interactiveProbeBudget
              : ceiling,
        ),
      )) {
        if (token.isCancelled || !_scope.isCurrent(scope)) return const [];
        if (!hit.clientVerified ||
            !hit.available ||
            ranker.avoidForAutoplay(hit) ||
            !_isVerifiedLookupLine(
              hit,
              _now().add(const Duration(seconds: 15)),
            )) {
          continue;
        }
        if (choices.any((line) => samePlaybackRoute(line, hit))) {
          return [hit, ...ranked.where((l) => !samePlaybackRoute(l, hit))];
        }
      }
      return token.isCancelled || !_scope.isCurrent(scope) ? const [] : ranked;
    } finally {
      detach();
      work.cancel();
    }
  }

  Future<List<PlaybackLine>> _inventoryForEpisode(
    _LookupRace race, {
    required bool expandAll,
    RuleStartupProgress? startup,
  }) async {
    final pending = race.pending;
    final backendEvent = race.loadBackend(expandAll: expandAll);
    var ruleLines = const <PlaybackLine>[];
    final ranker = LocalRouteRanker.instance;
    bool playable(PlaybackLine line) =>
        line.available && (line.url?.trim().isNotEmpty ?? false);
    List<PlaybackLine> currentLines() =>
        mergePlaybackLines([...race.backend, ...race.probes, ...ruleLines]);

    // A stale server URL can still be marked available. Keep it in the
    // inventory, but don't let it stop a parallel search for a usable route.
    bool hasReadyRoute(
      List<PlaybackLine> lines,
      bool Function(PlaybackLine) exclude,
    ) {
      final threshold = _now().add(const Duration(seconds: 15));
      return lines.any(
        (line) =>
            playable(line) &&
            !_needsDeviceCheck(line) &&
            (line.expiresAt == null || line.expiresAt!.isAfter(threshold)) &&
            !exclude(line),
      );
    }

    bool hasOrdinaryRoute(List<PlaybackLine> lines) =>
        hasReadyRoute(lines, ranker.needsAlternative);

    bool waitForDomesticProbe(List<PlaybackLine> lines) {
      return race.anime &&
          hasOrdinaryRoute(lines) &&
          !hasReadyRoute(lines, (line) => !_preferredMirror(line)) &&
          race.holdForAnimationSource();
    }

    void allowAdGrace(List<PlaybackLine> lines) {
      if (pending.isNotEmpty && hasReadyRoute(lines, ranker.isLastResort)) {
        race.schedule(_LookupStep.adGrace, LocalRouteRanker.alternativeWait);
      }
    }

    try {
      // Cold movie/series catalogues often return an empty quick response
      // after several seconds. Give enabled local rules an earlier start,
      // retaining the existing head start for direct anime and full scans.
      final hedgeDelay = !expandAll && !race.anime
          ? const Duration(milliseconds: 300)
          : const Duration(milliseconds: 900);
      final firstEvent = await Future.any([
        backendEvent,
        race.delay(_LookupStep.hedge, hedgeDelay),
        race.cancelled.future,
      ]);
      if (!race.current) return const [];
      List<PlaybackLine>? first;
      if (firstEvent.kind == _LookupStep.backend) {
        race.inspectBackend(firstEvent.lines);
        if (!expandAll) first = currentLines();
        if (first != null &&
            hasOrdinaryRoute(first) &&
            !pending.containsKey(_LookupStep.probe)) {
          // Keep the original low-latency path for a single already usable
          // server route. The settle window is only needed when device-side
          // verification or an independent route can actually improve it.
          return first;
        }
      } else {
        pending[_LookupStep.backend] = backendEvent;
      }
      race.start(
        _LookupStep.rules,
        _ruleLinesForEpisode(
          race.scope,
          race.subject,
          race.episode,
          startup: startup,
          expandAll: expandAll,
          forceRefresh: race.forceRefresh,
          cancellationToken: race.token,
        ),
      );
      if (first != null && !waitForDomesticProbe(first)) {
        if (hasOrdinaryRoute(first)) race.settle();
        allowAdGrace(first);
      }

      while (pending.isNotEmpty) {
        final event = await race.next();
        if (!race.current) return const [];
        switch (event.kind) {
          case _LookupStep.backend:
            race.inspectBackend(event.lines);
          case _LookupStep.probe:
            race.applyProbes(event.lines);
            if (race.probes.any(playable)) {
              race.cacheBackend(
                mergePlaybackLines([...race.backend, ...race.probes]),
                expandAll: expandAll,
              );
            }
          case _LookupStep.rules:
            ruleLines = event.lines;
          default:
            break;
        }
        if (expandAll) continue;
        final merged = currentLines();
        final ready = merged.where(playable).firstOrNull;
        if (ready != null) {
          // Several ad mirrors are still only a fallback. Wait for genuine
          // independent work, never for a timer after all sources finished.
          if (!hasOrdinaryRoute(merged)) {
            final searching = pending.keys.any(
              (key) =>
                  key == _LookupStep.backend ||
                  key == _LookupStep.probe ||
                  key == _LookupStep.rules,
            );
            if (!searching || event.kind == _LookupStep.adGrace) {
              return ranker.fallbacksLast(merged);
            }
            allowAdGrace(merged);
            continue;
          }
          if (event.kind == _LookupStep.primaryWait) {
            return ranker.fallbacksLast(merged);
          }
          if (waitForDomesticProbe(merged)) continue;
          if (merged.any((line) => line.id != ready.id && playable(line)) ||
              event.kind == _LookupStep.rules ||
              event.kind == _LookupStep.settle ||
              event.kind == _LookupStep.adGrace ||
              pending.keys.every((key) => key == _LookupStep.adGrace)) {
            return ranker.fallbacksLast(merged);
          }
          // Once the backend has replied a playable route must not wait for
          // the entire timeout of an unrelated provider.
          if (!pending.containsKey(_LookupStep.backend)) race.settle();
          allowAdGrace(merged);
        }
      }

      return race.current ? currentLines() : const <PlaybackLine>[];
    } finally {
      race.close();
    }
  }

  Future<List<PlaybackLine>> _verifiedShortlist(
    _LookupRace race,
    String? preferredProviderId,
    PlaybackLookupIntent intent, {
    void Function(List<PlaybackLine>)? onVerifiedLines,
  }) async {
    final pending = race.pending;
    final warmup = intent == PlaybackLookupIntent.warmup;
    final compatible = _compatibleEdition(race.subject);
    final ranker = LocalRouteRanker.instance;
    var preferredHeadStartElapsed = warmup;
    var alternativeSettleElapsed = false;
    var fallbackWorkStarted = false;
    var backendStarted = false;
    var preferredRuleLines = const <PlaybackLine>[];
    var fallbackRuleLines = const <PlaybackLine>[];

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

    void startBackend() {
      if (backendStarted) return;
      backendStarted = true;
      pending[_LookupStep.backend] = race.loadBackend();
    }

    void startRule(
      _LookupStep name,
      Future<List<PlaybackLine>> Function(RulePlaybackCancellationToken) load,
    ) {
      race.start(name, _guardRuleLookup(ruleRepository!, race.token, load));
    }

    bool startPreferredRule() {
      if (!hasPreferredSignal || providerAware == null) return false;
      try {
        if (!providerAware.canResolveProvider(
          race.subject,
          providerId: preferredProviderId!,
        )) {
          return false;
        }
      } catch (_) {
        return false;
      }
      startRule(
        _LookupStep.preferred,
        (token) => providerAware.verifiedLinesForProvider(
          race.subject,
          race.episode,
          providerId: preferredProviderId,
          forceRefresh: race.forceRefresh,
          cancellationToken: token,
        ),
      );
      return true;
    }

    void startFallbackWork() {
      if (fallbackWorkStarted) return;
      fallbackWorkStarted = true;
      startBackend();
      final repository = ruleRepository;
      if (repository == null) return;
      startRule(
        _LookupStep.fallback,
        (token) => providerAware == null
            ? repository.linesForEpisodeMode(
                race.subject,
                race.episode,
                expandAll: false,
                cancellationToken: token,
              )
            : providerAware.verifiedFallbackLinesExcludingProvider(
                race.subject,
                race.episode,
                excludedProviderId: preferredProviderId ?? '',
                forceRefresh: race.forceRefresh,
                cancellationToken: token,
              ),
      );
    }

    List<PlaybackLine> currentVerifiedLines({bool automatic = false}) {
      final minExpiry = _now().add(const Duration(seconds: 15));
      final merged =
          mergePlaybackLines(<PlaybackLine>[
                ...preferredRuleLines,
                ...fallbackRuleLines,
                ...race.probes,
                ...race.backend,
              ])
              .where(
                (line) =>
                    !_needsDeviceCheck(line) &&
                    _isVerifiedLookupLine(line, minExpiry) &&
                    (!automatic || compatible(line)),
              )
              .toList();
      if (warmup ||
          !hasPreferredSignal ||
          (race.anime && merged.any(_preferredMirror))) {
        return _warmupShortlist(merged, preferredProviderId);
      }
      final preferred = rankPlaybackLinesForStartup(
        merged.where((line) => line.providerId == preferredProviderId),
      );
      final fallbacks = rankPlaybackLinesForStartup(
        merged.where((line) => line.providerId != preferredProviderId),
      );
      return ranker.fallbacksLast(<PlaybackLine>[
        ...preferred.take(1),
        ...fallbacks.take(1),
      ]);
    }

    // Settle on the original evidence, including completed manual rows.
    // Filter before applying the two-slot cap at handoff, not when timing
    // the lookup: otherwise an unrelated stalled provider can hold it open.
    List<PlaybackLine> handoff(List<PlaybackLine> lines) {
      if (lines.every(compatible)) return lines;
      final proven = currentVerifiedLines(automatic: true);
      if (warmup || proven.length >= 2) return proven;
      if (proven.isEmpty) return lines;
      return [proven.first, lines.firstWhere((line) => !compatible(line))];
    }

    bool shouldReturn(List<PlaybackLine> lines) {
      if (!hasPreferredSignal) return lines.length >= 2;
      final hasPreferred = lines.any(
        (line) => line.providerId == preferredProviderId,
      );
      if (warmup) {
        return hasPreferred &&
            lines.any((line) => line.providerId != preferredProviderId);
      }
      return hasPreferred || (preferredHeadStartElapsed && lines.isNotEmpty);
    }

    try {
      final hasRuleProvider = startPreferredRule();
      if (warmup) {
        startFallbackWork();
      } else {
        if (!hasRuleProvider || race.anime) startBackend();
        race.schedule(_LookupStep.headStart, _interactivePreferredHeadStart);
      }

      while (pending.isNotEmpty) {
        final event = await race.next();
        if (!race.current) return const [];
        switch (event.kind) {
          case _LookupStep.backend:
            race.inspectBackend(
              event.lines,
              preferredProviderId: preferredProviderId,
            );
          case _LookupStep.probe:
            race.applyProbes(event.lines);
            if (race.probes.isNotEmpty) race.cacheBackend(race.backend);
          case _LookupStep.preferred:
            preferredRuleLines = event.lines;
            if (preferredProviderId != null &&
                event.lines.every(
                  (line) => line.providerId != preferredProviderId,
                )) {
              preferredHeadStartElapsed = true;
              pending.remove(_LookupStep.headStart);
              startFallbackWork();
            }
          case _LookupStep.fallback:
            fallbackRuleLines = event.lines;
          case _LookupStep.headStart:
            preferredHeadStartElapsed = true;
            startFallbackWork();
          case _LookupStep.settle:
            alternativeSettleElapsed = true;
          default:
            break;
        }
        final lines = currentVerifiedLines();
        final choices = handoff(lines);
        if (lines.isNotEmpty && race.anime && !lines.any(_preferredMirror)) {
          if (event.kind == _LookupStep.primaryWait) {
            onVerifiedLines?.call(choices);
            return choices;
          }
          if (race.holdForAnimationSource()) continue;
        }
        if (lines.isNotEmpty) onVerifiedLines?.call(choices);
        if (lines.isNotEmpty && lines.every(ranker.avoidForAutoplay)) {
          if (event.kind == _LookupStep.adGrace) return choices;
          startFallbackWork();
          if (pending.keys.every((key) => key == _LookupStep.adGrace)) {
            return choices;
          }
          if (!lines.every(ranker.isLastResort)) {
            race.schedule(
              _LookupStep.adGrace,
              LocalRouteRanker.alternativeWait,
            );
          }
          continue;
        }
        // Only verified ordinary alternatives should start the settle window.
        if (!warmup && fallbackWorkStarted && lines.isNotEmpty) {
          race.settle();
        }
        if (shouldReturn(lines) &&
            (alternativeSettleElapsed ||
                event.kind == _LookupStep.preferred ||
                (event.kind == _LookupStep.probe &&
                    !warmup &&
                    lines.first.providerId == preferredProviderId) ||
                (event.kind == _LookupStep.backend &&
                    !pending.containsKey(_LookupStep.probe)) ||
                lines.length > 1 && lines.first.id != lines.last.id)) {
          return choices;
        }
      }

      return race.current
          ? handoff(currentVerifiedLines())
          : const <PlaybackLine>[];
    } finally {
      race.close();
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
        LocalRouteRanker.instance.firstReady(
          ranked,
          preferredProviderId: preferredProviderId,
        ) ??
        ranked.first;
    final distinct = ranked.where((line) {
      if (playbackRepeatsMediaRequest(primary, line)) return false;
      // A device check supersedes the server's older trust version of
      // that exact request. Do not count it as an independent backup.
      return !primary.clientVerified ||
          line.clientVerified ||
          line.id != primary.id ||
          _backendRouteRequestKey(line) != _backendRouteRequestKey(primary);
    });
    final second =
        distinct
            .where(
              (line) =>
                  line.providerId != primary.providerId &&
                  !LocalRouteRanker.instance.avoidForAutoplay(line),
            )
            .firstOrNull ??
        distinct.firstOrNull;
    return List<PlaybackLine>.unmodifiable([primary, ?second]);
  }

  static bool _needsDeviceCheck(PlaybackLine line) =>
      !line.clientVerified &&
      (line.requiresClientProbe || line.cacheState == 'stale');

  // Called only after matching the submitted route and access policy.
  static bool _samePendingEvidence(PlaybackLine line, PlaybackLine failed) =>
      _needsDeviceCheck(line) &&
      !line.isLive &&
      line.expiresAt == failed.expiresAt &&
      line.captionEvidence == failed.captionEvidence &&
      line.adFallback == failed.adFallback &&
      line.catalogRuntime == failed.catalogRuntime &&
      (!failed.requiresClientProbe ||
          line.serverVerified == failed.serverVerified);

  static bool _canProbeAtStartup(PlaybackLine line, DateTime minExpiry) =>
      _needsDeviceCheck(line) &&
      (line.requiresClientProbe || (line.available && line.serverVerified)) &&
      ((line.url?.trim().isNotEmpty ?? false) || line.clientResolver != null) &&
      (line.expiresAt == null || line.expiresAt!.isAfter(minExpiry));

  static bool _isVerifiedLookupLine(PlaybackLine line, DateTime minExpiry) =>
      NextEpisodeWarmupCache.isVerifiedReusable(line, minExpiry);

  /// A recent decode is a hint only. Consult existing episode-scoped
  /// evidence without initiating work, extending lifetimes or granting access.
  bool allowsRecentRoute(
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine line,
  ) {
    if (!_scope.loaded) return true;
    final scope = _scope.capture();
    return !_scope.isCurrent(scope) ||
        _cachedVetoes(scope, subject, episode)?.contains(line) != true;
  }

  ReviewedRequests? _cachedVetoes(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
  ) {
    final key = subject.identityKey;
    if (!ReviewedHls.hasConflictFor(key)) return null;
    ReviewedRequests? vetoes;
    for (final full in const [false, true]) {
      final lookup = _backendPlaybackLookupKey(
        scope,
        _services,
        subject,
        episode,
        expandAll: full,
      );
      if (lookup == null) break;
      final rows = _backendCache.read(lookup, minValidity: Duration.zero);
      if (rows == null) continue;
      for (final row in rows) {
        if (row.episodeId == episode.id &&
            row.reviewedHls?.conflictsWith(key) == true) {
          vetoes = ReviewedRequests.collect(vetoes, row, now: _now());
        }
      }
    }
    return vetoes;
  }

  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope.capture();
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
    final minExpiry = _now().add(minValidity);
    return LocalRouteRanker.instance.firstReady(
      (_cachedVetoes(scope, subject, episode)?.project(cached) ?? cached)
          .where(_compatibleEdition(subject))
          .where(
            (line) =>
                line.episodeId == episode.id &&
                _isVerifiedLookupLine(line, minExpiry),
          ),
      preferredProviderId: preferredProviderId,
    );
  }

  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope.capture();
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
    final scope = _scope.capture();
    if (!_scope.isCurrent(scope) || cancellationToken?.isCancelled == true) {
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
    final compatible = _compatibleEdition(subject);
    bool suitable(PlaybackLine line) =>
        line.episodeId == episode.id &&
        compatible(line) &&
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
        compatible,
      ).onError((_, _) => const <PlaybackLine>[]);
      if (rules == null) return await server;
      final early = await server.timeout(
        const Duration(milliseconds: 900),
        onTimeout: () => const [],
      );
      if (!_scope.isCurrent(scope) || token.isCancelled) return const [];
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
                return ReviewedRequests.view(lines, subject.identityKey)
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
      return _scope.isCurrent(scope) && !token.isCancelled ? result : const [];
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
    bool Function(PlaybackLine) compatible,
  ) async {
    final attempted = <Object>{};
    var checked = const <PlaybackLine>[];
    bool active() => _scope.isCurrent(scope) && !token.isCancelled;
    bool isOther(PlaybackLine line) =>
        line.episodeId == episode.id &&
        compatible(line) &&
        !playbackRepeatsMediaRequest(currentLine, line);
    bool ready(PlaybackLine line) =>
        isOther(line) &&
        _isVerifiedLookupLine(line, _now().add(const Duration(seconds: 15))) &&
        !_needsDeviceCheck(line);

    // The first partial response can still contain just the current route and
    // failed quick candidates. Collect at most one more snapshot, sharing the
    // same three sequential device checks rather than restarting the scan.
    final progress = PlaybackScanProgress();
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
        progress: progress,
        readCache: round == 0,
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
            !attempted.contains(_backendProbeRequestKey(line)),
      );
      final probed = await probeSinglePlaybackBackupSequentially(
        ranker.fallbacksLast(_prioritizeProbeHosts(candidates)),
        maxCandidates: 3 - attempted.length,
        catalogKey: subject.identityKey,
        cancellationToken: token,
        verify: (candidate) {
          attempted.add(_backendProbeRequestKey(candidate));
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
      checked = ReviewedRequests.view(checked, subject.identityKey);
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
    final scope = _scope.capture();
    final token = cancellationToken ?? RulePlaybackCancellationToken();
    if (!_scope.isCurrent(scope) || token.isCancelled) return;
    final previous = _coldQuickAttempt[token];
    _coldQuickAttempt[token] = null;
    final coldStart =
        previous != null &&
        previous.episode == _episodePrefetchKey(scope, subject, episode) &&
        previous.until.isAfter(_now());
    final skipQuick = coldStart && previous.skipQuick;
    final waitingForAnime = coldStart && usesAnimationSources(subject);
    var qualify = waitingForAnime && _createStartupProbeClient != null;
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
      final withdrawnProbes = <PlaybackLine>{};
      final inFlightProbes =
          <
            PlaybackLine,
            (RulePlaybackCancellationToken, Future<PlaybackLine>)
          >{};
      Future<PlaybackLine> verify(PlaybackLine line) async {
        while (inFlightProbes.length >= _maxBackgroundProbeConcurrency) {
          await Future.any(inFlightProbes.values.map((entry) => entry.$2));
          if (token.isCancelled || !_scope.isCurrent(scope)) return line;
        }
        if (token.isCancelled ||
            !_scope.isCurrent(scope) ||
            withdrawnProbes.contains(line)) {
          return line;
        }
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
        final owner = RulePlaybackCancellationToken();
        final release = token.register(owner.cancel);
        final work = _verifyWithinBudget(
          line,
          parent: owner,
          budget: _backgroundProbeTimeout,
          enrichMetadata: true,
        );
        inFlightProbes[line] = (owner, work);
        try {
          return await work;
        } finally {
          release();
          inFlightProbes.remove(line);
        }
      }

      Stream<(List<PlaybackLine>?, PlaybackLine?)> probes(
        List<PlaybackLine> lines,
      ) async* {
        final rawCandidates = _backendLinesNeedingBackgroundProbe(lines);
        final httpCandidates = <PlaybackLine>[];
        final webViewCandidates = <PlaybackLine>[];
        for (final line in rawCandidates) {
          final key = _backendProbeRequestKey(line);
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
          final key = _backendProbeRequestKey(line);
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
            final key = _backendProbeRequestKey(line);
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

      final progress = waitingForAnime
          ? PlaybackScanProgress.early()
          : PlaybackScanProgress();
      var provisional = const <Object>{};
      Stream<(List<PlaybackLine>?, PlaybackLine?)> expandedEvents() async* {
        // A bounded HTTP response may precede the shared server scan finishing.
        // Keep collecting its snapshots; partial data is never a complete list.
        for (
          var attempt = 0;
          attempt < _backendFullRefreshAttempts;
          attempt++
        ) {
          if (!_scope.isCurrent(scope) || token.isCancelled) return;
          final expanded = await _backendLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: true,
            progress: progress,
            // A different reader's cached list has no snapshot or withdrawal
            // receipt. Only a real continuation can finish a pending scan.
            readCache: attempt == 0,
            cancellationToken: token,
          );
          if (!_scope.isCurrent(scope) || token.isCancelled) return;
          // A transport timeout is also returned as an empty list. It cannot
          // certify completion of a previously pending server scan.
          if (expanded.isNotEmpty ||
              progress.pending ||
              progress.provisional != null) {
            discoveryPending =
                progress.pending ||
                expanded.any((line) => line.cacheState == 'partial');
            if (expanded.isNotEmpty || progress.provisional != null) {
              yield (expanded, null);
            }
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
          if (!_scope.isCurrent(scope) || token.isCancelled) return;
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
        if (!_scope.isCurrent(scope) || token.isCancelled) return;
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
          if (!_scope.isCurrent(scope) || token.isCancelled) return;
          if (!hasNext) continue;
          final (discovered, verified) = iterators[index].current;
          var withdrawn = const <PlaybackLine>[];
          if (discovered != null) {
            // The provisional set belongs to this expanded scan. A server
            // timeout or a sibling quick result is not a revocation.
            final early = progress.provisional;
            if (index == expandedIndex &&
                early != null &&
                (early.isNotEmpty || provisional.isNotEmpty)) {
              final next = early.map(_backendProbeRequestKey).toSet();
              final retired = provisional.difference(next);
              for (final line in discovered) {
                if (!early.contains(line) &&
                    (line.available || line.requiresClientProbe)) {
                  final key = _backendProbeRequestKey(line);
                  next.remove(key);
                  retired.remove(key);
                  // A final server confirmation may legitimately promote
                  // this exact URL from the public-only provisional policy.
                  if (line.available &&
                      line.serverVerified &&
                      !line.requiresClientProbe &&
                      line.cacheState != 'stale' &&
                      !line.publicHttpOnly) {
                    retired.remove((_backendRouteRequestKey(line), true));
                  }
                }
              }
              if (retired.isNotEmpty || next.isNotEmpty) {
                final keep = <PlaybackLine>[];
                withdrawn = [];
                for (final line in checked) {
                  final key = _backendProbeRequestKey(line);
                  if (retired.contains(key)) {
                    withdrawnProbes.add(line);
                    inFlightProbes[line]?.$1.cancel();
                    withdrawn.add(line);
                  } else {
                    // A later snapshot cannot borrow an existing quick
                    // route and then remove it as if it were temporary.
                    if (!provisional.contains(key)) next.remove(key);
                    keep.add(line);
                  }
                }
                if (withdrawn.isNotEmpty) checked = keep;
              }
              provisional = next;
            }
            // A late shortlist may add a route, but cannot resurrect a
            // rejected request or overwrite fresher full-scan metadata.
            Iterable<PlaybackLine> incoming = discovered;
            if (index == quickIndex && checked.isNotEmpty) {
              final existing = checked.map(_backendProbeRequestKey).toSet();
              incoming = discovered.where(
                (line) => !existing.contains(_backendProbeRequestKey(line)),
              );
            }
            // The same stale snapshot cannot restore a request which this
            // player just checked. A failed transfer still gets its normal
            // background retry. A genuinely fresh result takes precedence.
            if (waitingForAnime && previous.failed.isNotEmpty) {
              final confirmed = <Object, PlaybackLine>{};
              for (final line in incoming) {
                if (!line.available && !line.requiresClientProbe) continue;
                final key = _backendProbeRequestKey(line);
                final old = previous.failed[key];
                if (old == null || _samePendingEvidence(line, old)) continue;
                previous.failed.remove(key);
                if (line.available && !_needsDeviceCheck(line)) {
                  confirmed[key] = line;
                }
                if (checked.contains(old)) {
                  checked = _replaceBackendRouteProbe(checked, line);
                }
              }
              incoming = incoming.map((line) {
                if ((!line.available && !line.requiresClientProbe) ||
                    !_needsDeviceCheck(line)) {
                  return line;
                }
                final key = _backendProbeRequestKey(line);
                return confirmed[key] ?? previous.failed[key] ?? line;
              });
            }
            checked = _mergeBackendRouteUpdates(checked, incoming);
            if (qualify &&
                checked.any(
                  (line) =>
                      line.available &&
                      !LocalRouteRanker.instance.manualOnly(line),
                )) {
              qualify = false;
              if (checked.any(
                (line) => line.animeMirror && line.serverVerified,
              )) {
                checked = await _rankInteractiveCandidates(
                  scope,
                  checked,
                  null,
                  token,
                  domesticOnly: true,
                );
                if (!_scope.isCurrent(scope) || token.isCancelled) return;
              }
            }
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
            final key = _backendProbeRequestKey(verified);
            // An authoritative full response may have upgraded this request
            // while the quick candidate was in flight. Ignore that old probe,
            // even on success: it cannot downgrade or replace the new version.
            if (checked.any(
              (line) =>
                  _backendProbeRequestKey(line) == key &&
                  identical(line, scheduled[key]),
            )) {
              checked = _replaceBackendRouteProbe(checked, verified);
            }
            completed++;
          }
          yield PlaybackLineLookupUpdate(
            lines: checked,
            withdrawn: withdrawn,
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
      if (!_scope.isCurrent(scope) || token.isCancelled) return;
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
    final repository = _ruleRepository(ruleState);
    final ruleIterator = StreamIterator<PlaybackLineLookupUpdate>(
      skipQuick && repository is RulePlaybackSourceRepository
          ? repository.lineUpdatesForEpisode(
              subject,
              episode,
              cancellationToken: token,
              startup: previous.rules,
            )
          : repository.lineUpdatesForEpisode(
              subject,
              episode,
              cancellationToken: token,
            ),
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
          withdrawn: latestBackendUpdate?.withdrawn ?? const [],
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
        if (!_scope.isCurrent(scope) || token.isCancelled) return;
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
    if (!_scope.isCurrent(scope) || token.isCancelled) return;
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
    final scope = _scope.capture();
    if (episodes.isEmpty || !_usesBackendPlayback(subject)) return;
    final history = _history
        .where((item) => sameSubjectIdentity(item.subject, subject))
        .firstOrNull;
    final episode = episodeToStart(episodes, history);
    if (episode == null) return;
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
    final scope = _scope.capture();
    if (cancellationToken?.isCancelled == true ||
        !_isPrefetchableSubject(subject)) {
      return;
    }
    final key = _prefetchJobKey(scope, subject, episode, episodeCache: true);
    if (forceRefresh) {
      _prefetches.remove(key);
      _episodeWarmupCache.remove(_episodePrefetchKey(scope, subject, episode));
      _prefetchTokens.remove(key)?.cancel();
      if (!_scope.isCurrent(scope) || cancellationToken?.isCancelled == true) {
        return;
      }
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

  void clearCaches() => _invalidateAsyncWork(retireInventory: false);

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _retireAccount();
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
    void publishReady(List<PlaybackLine> lines) {
      if (!cacheEpisode ||
          !_scope.isCurrent(scope) ||
          cancellationToken.isCancelled) {
        return;
      }
      _cacheEpisodeWarmup(
        scope,
        subject,
        episode,
        ReviewedRequests.view(
          lines,
          subject.identityKey,
        ).where((line) => line.clientVerified),
        preferredProviderId: preferred,
      );
    }

    final lines = cacheEpisode
        ? await _verifiedShortlist(
            _LookupRace(
              this,
              scope,
              subject,
              episode,
              forceRefresh: forceRefresh,
              caller: cancellationToken,
            ),
            preferred,
            PlaybackLookupIntent.warmup,
            onVerifiedLines: publishReady,
          )
        : await linesForEpisode(
            subject,
            episode,
            forceRefresh: forceRefresh,
            preferredProviderId: preferred,
            cancellationToken: cancellationToken,
          );
    if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
    var candidates = cacheEpisode
        ? lines.toList(growable: true)
        : lines
              .where(_compatibleEdition(subject))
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
      if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
      candidates = _replaceBackendRouteProbe(candidates, verified);
      publishReady(candidates);
    }
    if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
    final ranked = rankPlaybackLinesForStartup(candidates);
    if (cacheEpisode) {
      _cacheEpisodeWarmup(
        scope,
        subject,
        episode,
        ReviewedRequests.view(ranked, subject.identityKey),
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
    final vetoes = _cachedVetoes(scope, subject, episode);
    final ordered = _warmupShortlist(
      lines
          .where(_compatibleEdition(subject))
          .where(
            (line) =>
                line.episodeId == episode.id &&
                vetoes?.contains(line) != true &&
                _isVerifiedLookupLine(line, minExpiry),
          ),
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
    PlaybackScanProgress? progress,
    bool readCache = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    if (!_scope.isCurrent(scope) || cancellationToken?.isCancelled == true) {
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
    progress?.provisional = null;
    // A long poll waiting for a later revision must never delay a newcomer.
    final operationKey = progress == null
        ? lookupKey
        : '$lookupKey#${progress.revision}:${progress.earlyProbe}';
    if (forceRefresh) {
      _backendLookups.removeWhere((key, operation) {
        if (key != lookupKey && !key.startsWith('$lookupKey#')) return false;
        operation.cancel();
        return true;
      });
      _backendCache.remove(lookupKey);
    }

    var operation = _backendLookups[operationKey];
    if (operation == null && readCache && !forceRefresh) {
      final cached = _backendCache.read(lookupKey);
      if (cached != null) {
        return Future.value(
          _cachedVetoes(scope, subject, episode)?.project(cached) ?? cached,
        );
      }
    }
    if (operation == null) {
      operation = _PlaybackLookupOperation();
      _backendLookups[operationKey] = operation;
      final ownedOperation = operation;
      if (progress != null) {
        ownedOperation.scan = progress.earlyProbe
            ? PlaybackScanProgress.early(progress.revision)
            : PlaybackScanProgress(progress.revision);
      }
      ownedOperation.future =
          Future<List<PlaybackLine>>.sync(() {
                final repository = _backendRepository(services);
                if (repository == null) return const <PlaybackLine>[];
                if (repository is ZelunaBackendPlaybackRepository &&
                    progress != null) {
                  return repository.linesForEpisodeMode(
                    subject,
                    episode,
                    expandAll: true,
                    progress: ownedOperation.scan,
                    cancellationToken: ownedOperation.token,
                  );
                }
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
                if (identical(_backendLookups[operationKey], ownedOperation)) {
                  _backendLookups.remove(operationKey);
                  if (_scope.isCurrent(scope) &&
                      !ownedOperation.token.isCancelled) {
                    _cacheBackendPlaybackLines(
                      scope,
                      subject,
                      episode,
                      lines,
                      expandAll: expandAll,
                      lookupKey: lookupKey,
                    );
                    lines =
                        _cachedVetoes(
                          scope,
                          subject,
                          episode,
                        )?.project(lines) ??
                        lines;
                  }
                }
                return List<PlaybackLine>.unmodifiable(lines);
              });
    }

    final result = _subscribeToLookup(
      operationKey,
      operation,
      lookups: _backendLookups,
      cancellationToken: cancellationToken,
    );
    final scan = operation.scan;
    if (progress == null || scan == null) return result;
    return result.then((lines) {
      progress.revision = scan.revision;
      progress.pending = scan.pending;
      progress.provisional = scan.provisional;
      return lines;
    });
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
    required bool expandAll,
    required bool forceRefresh,
    RuleStartupProgress? startup,
    required RulePlaybackCancellationToken cancellationToken,
  }) async {
    if (!_scope.isCurrent(scope) || !_mayHaveRuleProviders(_ruleState)) {
      return const [];
    }
    final repository = _ruleRepository(_ruleState);
    final lines = await _guardRuleLookup(
      repository,
      cancellationToken,
      (token) => repository is RulePlaybackSourceRepository
          ? repository.linesForEpisodeMode(
              subject,
              episode,
              startup: startup,
              expandAll: expandAll,
              forceRefresh: forceRefresh,
              cancellationToken: token,
            )
          : repository.linesForEpisodeMode(
              subject,
              episode,
              expandAll: expandAll,
              cancellationToken: token,
            ),
      expandAll: expandAll,
    );
    return _scope.isCurrent(scope) && !cancellationToken.isCancelled
        ? lines
        : const [];
  }

  // The built-in scheduler owns the deadline and can return partially
  // verified results. Only adapters without that scheduler need a watchdog.
  static Future<List<PlaybackLine>> _guardRuleLookup(
    PlaybackSourceRepository repository,
    RulePlaybackCancellationToken parent,
    Future<List<PlaybackLine>> Function(RulePlaybackCancellationToken) start, {
    bool expandAll = false,
  }) async {
    if (parent.isCancelled) return const [];
    if (repository is RulePlaybackSourceRepository) return start(parent);
    final token = RulePlaybackCancellationToken();
    final unlink = parent.register(token.cancel);
    try {
      final budget = expandAll
          ? RulePlaybackSourceRepository.expandedLookupBudget
          : const Duration(seconds: 12);
      return await token.waitFor(start(token), budget) ?? const [];
    } finally {
      unlink();
      token.cancel();
    }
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
    final unlink = parent.register(child.cancel);
    _activeLookupTokens.add(child);
    try {
      final work = verifyPlaybackLine(
        line,
        enrichMetadata: enrichMetadata,
        cancellationToken: child,
      );
      return await child.waitFor(work, budget) ?? line;
    } catch (error) {
      return _failedPlaybackProbe(line, timedOut: error is TimeoutException);
    } finally {
      unlink();
      child.cancel();
      _activeLookupTokens.remove(child);
    }
  }

  static bool _preferredMirror(PlaybackLine line) =>
      LocalRouteRanker.instance.isAnimationPrimary(line);

  Future<List<PlaybackLine>> _probeBackendClientCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines, {
    required bool anime,
    required String catalogKey,
    String? preferredProviderId,
    required RulePlaybackCancellationToken cancellationToken,
  }) async {
    final threshold = _now().add(const Duration(seconds: 15));
    final eligible = ReviewedRequests.view(
      lines,
      catalogKey,
    ).where((line) => _canProbeAtStartup(line, threshold));
    final ranker = LocalRouteRanker.instance;
    final ordered = ranker.fallbacksLast(_prioritizeProbeHosts(eligible));
    final domestic = anime && ordered.any(_preferredMirror);
    final remembered =
        !domestic &&
        preferredProviderId != null &&
        ordered.any(
          (line) =>
              line.providerId == preferredProviderId &&
              !ranker.avoidForAutoplay(line),
        );
    bool preferred(PlaybackLine line) => remembered
        ? line.providerId == preferredProviderId &&
              !ranker.avoidForAutoplay(line)
        : anime && _preferredMirror(line);

    // The first batch should still have a way out if every mirror is
    // unreachable from this device. Keep exact requests and their headers.
    const slots = 4;
    final primary = ordered.where(preferred).take(slots - 1).toList();
    final spare = primary.isEmpty
        ? null
        : ordered
              .where((l) => !preferred(l) && !ranker.avoidForAutoplay(l))
              .firstOrNull;
    final candidates = [
      ...primary,
      ?spare,
      ...ordered.where((l) => !primary.contains(l) && !identical(l, spare)),
    ].take(_maxBackendClientProbeCandidates).toList(growable: false);
    if (candidates.isEmpty || cancellationToken.isCancelled) return const [];
    // A stuck first wave must leave time to try later hosts. Preserve the
    // whole startup allowance when the shortlist fits in a single wave.
    final waves = (candidates.length + slots - 1) ~/ slots;
    final perProbe = _interactiveProbeBudget ~/ waves;
    final checked = <PlaybackLine>[];
    final group = RulePlaybackCancellationToken();
    final unlink = cancellationToken.register(group.cancel);
    Timer? backupDeadline;
    Timer? preferenceDeadline;
    PlaybackLine? backup;
    PlaybackLine? ordinary;
    ReviewedRequests? conflicts;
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
        if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) {
          return const [];
        }
        if (group.isCancelled) break;
        checked.add(line);
        if (line.available) {
          // A confirmed but misfiled stream is still a manual choice. Do
          // not let it cancel a real alternative already being checked.
          if (line.reviewedHls?.conflictsWith(catalogKey) == true ||
              conflicts?.contains(line) == true) {
            conflicts = ReviewedRequests.collect(conflicts, line);
            backupDeadline ??= Timer(
              LocalRouteRanker.alternativeWait,
              group.cancel,
            );
            continue;
          }
          if (!ranker.avoidForAutoplay(line)) {
            if (primary.isEmpty || preferred(line)) {
              return conflicts == null ? [line, ?ordinary] : checked;
            }
            ordinary ??= line;
            // A verified alternate should not wait through a full timeout.
            // Start only once. A second ordinary result cannot extend it.
            preferenceDeadline ??= Timer(
              domestic ? _mirrorSettleWindow : _rememberedSettleWindow,
              group.cancel,
            );
            continue;
          }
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
      if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) {
        return const [];
      }
      if (conflicts != null) return checked;
      if (ordinary != null) return [ordinary];
      // Keep completed failures alongside the chosen fallback. Otherwise
      // the unverified server row reappears as playable before the next scan.
      return backup == null
          ? checked
          : [backup, if (anime) ...checked.where((line) => !line.available)];
    } finally {
      preferenceDeadline?.cancel();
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
    return jsonEncode([
      _episodePrefetchKey(scope, subject, episode),
      endpoint.toString(),
      service.name,
      services.allowInsecurePlaybackBackend,
      expandAll,
    ]);
  }

  void _cacheBackendPlaybackLines(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
    Iterable<PlaybackLine> lines, {
    bool expandAll = false,
    String? lookupKey,
  }) {
    // A verified playable route is not proof that every source was scanned.
    // Keep this guard at both raw and verified-result cache write boundaries.
    if (!_scope.isCurrent(scope)) return;
    var partial = false;
    var changed = false;
    ReviewedRequests? vetoes;
    late final key = subject.identityKey;
    for (final row in lines) {
      partial |= row.cacheState == 'partial';
      if (row.reviewedHls?.conflictsWith(key) == true) {
        vetoes = ReviewedRequests.collect(vetoes, row, now: _now());
      } else if (row.reviewedHls == ReviewedHls.other &&
          ReviewedHls.hasConflictFor(key)) {
        changed = true;
      }
    }
    if (vetoes != null) {
      // Warmups can outlive both snapshots. Retire only affected slots.
      _episodeWarmupCache.removeWhere(
        _episodePrefetchKey(scope, subject, episode),
        vetoes.contains,
      );
    }
    if (partial) return;
    if (changed) {
      final other = _backendPlaybackLookupKey(
        scope,
        _services,
        subject,
        episode,
        expandAll: !expandAll,
      );
      final corrections = ReviewedRequests.corrections(lines);
      if (other != null && corrections != null) {
        _backendCache.removeWhere(
          other,
          (line) =>
              ReviewedRequests.flagged(line) && corrections.contains(line),
        );
      }
    }
    lookupKey ??= _backendPlaybackLookupKey(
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
  }) =>
      '${episodeCache ? 'next' : 'detail'}:${_episodePrefetchKey(scope, subject, episode)}';

  String _episodePrefetchKey(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
  ) => jsonEncode([
    scope.accountId,
    scope.contextVersion,
    scope.epoch,
    subject.title,
    ...playbackLookupContext(subject, episode),
  ]);

  static bool _isPrefetchableSubject(AnimeSubject subject) {
    final source = subject.source.trim().toLowerCase();
    return source != 'direct' && source != 'offline';
  }

  // Spend the limited probe budget on usable alternatives before optional
  // timings. Give independent hosts a turn before checking more mirrors on a
  // single host. This only orders probes; request identities stay distinct.
  static Iterable<PlaybackLine> _prioritizeProbeHosts(
    Iterable<PlaybackLine> candidates, {
    bool prioritizeAll = false,
  }) sync* {
    final hosts = <String>{};
    final mirrors = <PlaybackLine>[];
    final timingOnly = <PlaybackLine>[];
    for (final line in candidates) {
      if (!prioritizeAll &&
          line.available &&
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

  void _retireAccount() {
    _invalidateAsyncWork(incrementEpoch: false);
    _retireRuleRuntimeScope();
  }

  void _retireRuleRuntimeScope() {
    // Retire discovery's repository caches before resetting the injected
    // resolver's account-scoped state. Ordinary refreshes do not enter here.
    RulePlaybackSourceRepository.clearRuntimeCaches();
    _clearRuleRuntimeCaches();
  }

  void _invalidateAsyncWork({
    bool incrementEpoch = true,
    bool retireInventory = true,
  }) {
    if (retireInventory) _inventoryScope = Object();
    if (incrementEpoch) _scope.invalidate();
    // Detach the entire old generation before notifying anyone. A synchronous
    // cancellation callback can start new work in the freshly cleared caches.
    final tokens = [..._prefetchTokens.values, ..._activeLookupTokens];
    final operations = [..._quickLookups.values, ..._backendLookups.values];
    _prefetchTokens.clear();
    _prefetches.clear();
    _quickLookups.clear();
    _activeLookupTokens.clear();
    _backendLookups.clear();
    _backendCache.clear();
    _episodeWarmupCache.clear();
    for (final token in tokens) {
      token.cancel();
    }
    for (final operation in operations) {
      operation.cancel();
    }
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

final _submittedProbeKeys = Expando<Object>();

// Verification flags describe a version of one backend route, but are still
// security distinctions between independent routes in mergePlaybackLines.
Object _backendRouteRequestKey(PlaybackLine line) =>
    _submittedProbeKeys[line] ?? playbackProbeKey(line);

// Probe results, including failures, belong to the submitted access policy.
Object _backendProbeRequestKey(PlaybackLine line) =>
    (_backendRouteRequestKey(line), line.publicHttpOnly);

List<PlaybackLine> _mergeBackendRouteUpdates(
  Iterable<PlaybackLine> previous,
  Iterable<PlaybackLine> updates,
) {
  // Only a single previous policy can be upgraded by a later snapshot. If
  // both were offered together, a faster device check must not hide its peer.
  final prior = <Object, PlaybackLine?>{};
  var reviewed = false;
  for (final line in previous) {
    final key = _backendRouteRequestKey(line);
    prior[key] = prior.containsKey(key) ? null : line;
    reviewed |= ReviewedRequests.flagged(line);
  }
  if (reviewed) {
    if (updates is! List<PlaybackLine>) updates = updates.toList();
    final corrections = ReviewedRequests.corrections(updates);
    if (corrections != null) {
      previous = previous.map(
        (row) => ReviewedRequests.flagged(row) ? corrections.apply(row) : row,
      );
    }
  }
  bool confirmed(PlaybackLine line) =>
      line.available &&
      (line.clientVerified ||
          line.serverVerified &&
              !line.requiresClientProbe &&
              line.cacheState != 'stale');
  return mergePlaybackLines(
    _usableVersions(previous.followedBy(updates), (line) {
      final key = _backendRouteRequestKey(line);
      final old = prior[key];
      if (old != null &&
          old.publicHttpOnly != line.publicHttpOnly &&
          rejectedPlaybackProbeKey(old) == null &&
          rejectedPlaybackProbeKey(line) == null &&
          (confirmed(old) || confirmed(line))) {
        // Keep the winning row intact. Never transfer its access policy.
        return (key, old.publicHttpOnly);
      }
      return (key, line.publicHttpOnly);
    }),
  );
}

List<PlaybackLine> _replaceBackendRouteProbe(
  Iterable<PlaybackLine> lines,
  PlaybackLine probe,
) {
  final key = _backendProbeRequestKey(probe);
  return List<PlaybackLine>.unmodifiable([
    for (final line in lines)
      line.id == probe.id && _backendProbeRequestKey(line) == key
          ? probe
          : line,
  ]);
}

List<PlaybackLine> mergePlaybackLines(Iterable<PlaybackLine> lines) =>
    List<PlaybackLine>.unmodifiable(
      _usableVersions(lines, playbackInventoryKey),
    );

// Both inventories and probe results upgrade an unavailable row in place.
// Only the caller knows which request and trust distinctions apply.
Iterable<PlaybackLine> _usableVersions(
  Iterable<PlaybackLine> lines,
  Object Function(PlaybackLine) keyOf,
) {
  final merged = <Object, PlaybackLine>{};
  ReviewedRequests? reviews;
  for (final line in lines) {
    reviews = ReviewedRequests.collect(reviews, line);
    final key = keyOf(line);
    final previous = merged[key];
    if (previous != null) {
      if (previous.available || !line.available) continue;
      // A repeated server snapshot cannot undo a terminal device rejection.
      // A changed request has a distinct key. A new device check may win.
      if (!line.clientVerified &&
          previous.publicHttpOnly == line.publicHttpOnly &&
          rejectedPlaybackProbeKey(previous) != null) {
        continue;
      }
    }
    merged[key] = line;
  }
  return reviews == null ? merged.values : merged.values.map(reviews.apply);
}

List<PlaybackLine> replacePlaybackLine(
  Iterable<PlaybackLine> lines,
  PlaybackLine replacement,
) => upsertPlaybackLine(lines, replacement);

final class _PlaybackLookupOperation {
  PlaybackScanProgress? scan;
  List<PlaybackLine> probes = const [];
  RuleStartupProgress? rules;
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

typedef _PlaybackDiscoveryScope = AccountScope<PlaybackDiscoveryController>;
