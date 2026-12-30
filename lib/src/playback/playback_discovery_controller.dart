import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/account_scope.dart';
import '../data/playback_prefetch_cache.dart';
import '../data/playback_source_repository.dart';
import '../data/playback_backend_endpoint.dart';
import '../data/zeluna_backend_playback_repository.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/reviewed_hls.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_models.dart';
import '../rules/rule_playback_resolver.dart';
import '../settings/settings_controller.dart';
import '../sources/media_library_adapter.dart';
import 'anime_route_order.dart';
import 'catalog_short_clip.dart';
import 'live_action_routes.dart';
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
  headStart,
  settle,
  adGrace,
  primaryWait,
  cancelled,
}

typedef _LookupEvent = ({_LookupStep kind, List<PlaybackLine> lines});

typedef _InventoryEvent = ({
  StreamIterator<List<PlaybackLine>>? source,
  ({PlaybackLine request, PlaybackLine result})? probe,
});

/// One lifetime for a lookup, including its delayed decisions. Closing the
/// winner also cancels pending timers, probes and the caller subscription.
final class _LookupRace {
  _LookupRace(
    this.owner,
    this.scope,
    this.subject,
    this.episode, {
    this.forceRefresh = false,
    this.expandAll = false,
    this.warmup = false,
    this.preferredProviderId,
    this.retryOrder,
    RulePlaybackCancellationToken? caller,
  }) : token = owner._lookupToken(subject, caller) {
    owner._track(
      token,
      caller,
      episodeKey: owner._episodePrefetchKey(scope, subject, episode),
    );
    token.register(
      () => cancelled.complete((
        kind: _LookupStep.cancelled,
        lines: const <PlaybackLine>[],
      )),
    );
  }

  final PlaybackDiscoveryController owner;
  final _PlaybackDiscoveryScope scope;
  final AnimeSubject subject;
  final AnimeEpisode episode;
  final bool forceRefresh;
  final bool expandAll;
  final bool warmup;
  final String? preferredProviderId;
  final AnimeRouteOrder? retryOrder;
  final RulePlaybackCancellationToken token;
  final cancelled = Completer<_LookupEvent>();
  final pending = <_LookupStep, Future<_LookupEvent>>{};
  late final anime = usesAnimationSources(subject);
  var backend = const <PlaybackLine>[];
  final answers = <_LookupStep, List<PlaybackLine>>{};
  final ranker = LocalRouteRanker.instance;
  late final compatible = _compatibleEdition(subject);
  late final shortlist = !expandAll && (warmup || preferredProviderId != null);

  List<PlaybackLine> get probes => answers[_LookupStep.probe] ?? const [];
  bool started(_LookupStep step) =>
      pending.containsKey(step) || answers.containsKey(step);

  bool get current => !token.isCancelled && owner._scope.isCurrent(scope);

  bool get awaitingAnimationProbe =>
      current &&
      _primaryDeadline != null &&
      pending.containsKey(_LookupStep.probe);

  // Start the grace period with the request it protects. Only subscribe
  // when a backup is ready. With no backup the normal timeout still applies.
  Future<_LookupEvent>? _primaryDeadline;

  void startBackend() {
    if (started(_LookupStep.backend)) return;
    if (anime && !expandAll) {
      _primaryDeadline = delay(_LookupStep.primaryWait, _animationLookupWindow);
    }
    start(
      _LookupStep.backend,
      owner
          ._backendLinesForEpisode(
            scope,
            subject,
            episode,
            expandAll: expandAll,
            preferenceRetry: retryOrder != null,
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

  bool qualified(PlaybackLine line) =>
      line.episodeId == episode.id &&
      compatible(line) &&
      NextEpisodeWarmupCache.isVerifiedReusable(line, owner._minExpiry);

  bool readyPrimary(PlaybackLine line) =>
      ranker.isAnimationPrimary(line) && qualified(line);

  void inspectBackend(List<PlaybackLine> lines) {
    pending.remove(_LookupStep.primaryWait);
    final quickAnimation = _primaryDeadline != null;
    _primaryDeadline = null;
    backend = lines;
    if (lines.isEmpty) return;
    final threshold = owner._minExpiry;
    final candidates = lines.where(
      (line) => PlaybackDiscoveryController._canProbeAtStartup(line, threshold),
    );
    if (candidates.isEmpty) return;
    if (quickAnimation) {
      if (candidates.any(ranker.isAnimationPrimary)) {
        _primaryDeadline = delay(_LookupStep.primaryWait, _mirrorSettleWindow);
      } else if (!shortlist && lines.any(readyPrimary)) {
        // Leave lower-tier checks for inventory expansion after first frame.
        return;
      }
    }
    start(
      _LookupStep.probe,
      owner._probeBackendClientCandidates(
        scope,
        lines,
        catalogKey: subject.identityKey,
        anime: anime,
        animeOrder: expandAll ? null : owner._orderFor(subject, episode),
        mixReadyMirrors: anime && !expandAll,
        sharedEpisode: forceRefresh || expandAll
            ? null
            : owner._episodePrefetchKey(scope, subject, episode),
        preferredProviderId: shortlist ? preferredProviderId : null,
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

  void settle() {
    if (pending.isNotEmpty && !answers.containsKey(_LookupStep.settle)) {
      schedule(_LookupStep.settle, _interactiveAlternativeSettleWindow);
    }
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
      return (kind: kind, lines: linesMatchingEpisode(await work, episode.id));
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

  late final _rules = _ruleSource();
  late final _providers = _rules is ProviderAwarePlaybackSourceRepository
      ? _rules as ProviderAwarePlaybackSourceRepository
      : null;

  PlaybackSourceRepository? _ruleSource() {
    final state = owner._ruleState;
    if (!PlaybackDiscoveryController._mayHaveRuleProviders(state)) return null;
    try {
      return owner._ruleRepository(state);
    } catch (_) {
      return null;
    }
  }

  Future<List<PlaybackLine>> loadRules(
    Future<List<PlaybackLine>> Function(RulePlaybackCancellationToken) load,
  ) async {
    if (!current) return const [];
    if (_rules is RulePlaybackSourceRepository) return load(token);
    final child = token.fork();
    final unlink = token.register(child.cancel);
    try {
      final budget = expandAll
          ? RulePlaybackSourceRepository.expandedLookupBudget
          : const Duration(seconds: 12);
      return await child.waitFor(load(child), budget) ?? const [];
    } finally {
      unlink();
      child.cancel();
    }
  }

  bool startPreferred() {
    final source = _providers;
    final id = preferredProviderId;
    if (id == null || source == null) return false;
    try {
      if (!source.canResolveProvider(subject, providerId: id)) return false;
    } catch (_) {
      return false;
    }
    start(
      _LookupStep.preferred,
      loadRules(
        (child) => source.verifiedLinesForProvider(
          subject,
          episode,
          providerId: id,
          forceRefresh: forceRefresh,
          cancellationToken: child,
        ),
      ),
    );
    return true;
  }

  void startFallback({RuleStartupProgress? startup}) {
    if (started(_LookupStep.rules)) return;
    startBackend();
    final source = _rules;
    if (source == null) {
      // The inventory still needs a completion event if no rule is enabled.
      if (shortlist) {
        answers[_LookupStep.rules] = const [];
      } else {
        start(_LookupStep.rules, Future.value(const []));
      }
      return;
    }
    start(
      _LookupStep.rules,
      loadRules((child) {
        final providers = _providers;
        if (shortlist && providers != null) {
          return providers.verifiedFallbackLinesExcludingProvider(
            subject,
            episode,
            excludedProviderId: preferredProviderId ?? '',
            forceRefresh: forceRefresh,
            cancellationToken: child,
          );
        }
        if (!shortlist && source is RulePlaybackSourceRepository) {
          return source.linesForEpisodeMode(
            subject,
            episode,
            startup: startup,
            expandAll: expandAll,
            forceRefresh: forceRefresh,
            cancellationToken: child,
          );
        }
        return source.linesForEpisodeMode(
          subject,
          episode,
          expandAll: expandAll,
          cancellationToken: child,
        );
      }),
    );
  }

  List<PlaybackLine> inventory() => mergePlaybackLines([
    ...backend,
    ...probes,
    ...?answers[_LookupStep.rules],
  ]);

  bool playable(PlaybackLine line) => line.availableWithUrl;

  List<PlaybackLine>? inventoryDecision(
    _LookupStep step,
    RuleStartupProgress? startup,
  ) {
    // Hedge slow searches and keep scanning an expanded inventory. A ready
    // server route with no pending device check needs no competing request.
    final first = !started(_LookupStep.rules);
    if (first) pending.remove(_LookupStep.headStart);
    if (expandAll || step == _LookupStep.headStart) {
      if (first) startFallback(startup: startup);
      return null;
    }

    final merged = inventory();
    final threshold = owner._minExpiry;
    final available = merged.where(playable);
    final ready = available.where(
      (line) =>
          !line.needsDeviceCheck &&
          (line.expiresAt == null || line.expiresAt!.isAfter(threshold)),
    );
    final ordinary = ready.any((line) => !ranker.needsAlternative(line));
    if (first) {
      if (ordinary && !pending.containsKey(_LookupStep.probe)) return merged;
      startFallback(startup: startup);
    }
    final primary = available.firstOrNull;
    if (primary == null) return null;
    if (ordinary) {
      if (step == _LookupStep.primaryWait) return ranker.fallbacksLast(merged);
      // An outstanding local rule cannot outrank a qualified domestic
      // animation source. Keep real mirror checks and their grace intact.
      if (anime &&
          !pending.containsKey(_LookupStep.probe) &&
          ready.any(readyPrimary)) {
        return ranker.fallbacksLast(merged);
      }
      if (anime &&
          !ready.any(ranker.isAnimationPrimary) &&
          holdForAnimationSource()) {
        return null;
      }
      if (!first &&
          (available.any((line) => line.id != primary.id) ||
              step == _LookupStep.rules ||
              step == _LookupStep.settle ||
              step == _LookupStep.adGrace ||
              pending.keys.every((key) => key == _LookupStep.adGrace))) {
        return ranker.fallbacksLast(merged);
      }
      if (!pending.containsKey(_LookupStep.backend)) settle();
    } else {
      final searching = pending.keys.any(
        (key) =>
            key == _LookupStep.backend ||
            key == _LookupStep.probe ||
            key == _LookupStep.rules,
      );
      if (!searching || step == _LookupStep.adGrace) {
        return ranker.fallbacksLast(merged);
      }
    }
    if (pending.isNotEmpty && ready.any((line) => !ranker.isLastResort(line))) {
      schedule(_LookupStep.adGrace, LocalRouteRanker.alternativeWait);
    }
    return null;
  }

  List<PlaybackLine> currentVerifiedLines({bool automatic = false}) {
    final minExpiry = owner._minExpiry;
    final merged =
        mergePlaybackLines(<PlaybackLine>[
              ...?answers[_LookupStep.preferred],
              ...?answers[_LookupStep.rules],
              ...probes,
              ...backend,
            ])
            .where(
              (line) =>
                  NextEpisodeWarmupCache.isVerifiedReusable(line, minExpiry) &&
                  (!automatic || compatible(line)),
            )
            .toList();
    final order = owner._orderFor(subject, episode);
    if (warmup ||
        preferredProviderId == null ||
        order?.activeFor(merged) == true ||
        (anime && merged.any(ranker.isAnimationPrimary))) {
      return PlaybackDiscoveryController._warmupShortlist(
        merged,
        preferredProviderId,
        animeOrder: order,
      );
    }
    final ranked = rankPlaybackLinesForStartup(merged);
    return ranker.fallbacksLast([
      ?ranked
          .where((line) => line.providerId == preferredProviderId)
          .firstOrNull,
      ?ranked
          .where((line) => line.providerId != preferredProviderId)
          .firstOrNull,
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
    if (preferredProviderId == null) return lines.length >= 2;
    final hasPreferred = lines.any(
      (line) => line.providerId == preferredProviderId,
    );
    if (warmup) {
      return hasPreferred &&
          lines.any((line) => line.providerId != preferredProviderId);
    }
    return hasPreferred ||
        (!pending.containsKey(_LookupStep.headStart) && lines.isNotEmpty);
  }

  List<PlaybackLine>? verifiedDecision(
    _LookupStep step,
    void Function(List<PlaybackLine>)? publish,
  ) {
    if (step == _LookupStep.headStart ||
        (step == _LookupStep.preferred &&
            answers[step]!.every((l) => l.providerId != preferredProviderId))) {
      pending.remove(_LookupStep.headStart);
      startFallback();
    }

    final lines = currentVerifiedLines();
    if (lines.isEmpty) return null;
    final choices = handoff(lines);
    if (anime && !lines.any(ranker.isAnimationPrimary)) {
      if (step == _LookupStep.primaryWait) {
        publish?.call(choices);
        return choices;
      }
      if (holdForAnimationSource()) return null;
    }
    publish?.call(choices);
    if (lines.every(ranker.avoidForAutoplay)) {
      if (step == _LookupStep.adGrace) return choices;
      startFallback();
      if (pending.keys.every((key) => key == _LookupStep.adGrace)) {
        return choices;
      }
      if (!lines.every(ranker.isLastResort)) {
        schedule(_LookupStep.adGrace, LocalRouteRanker.alternativeWait);
      }
      return null;
    }
    if (!warmup) {
      // A saved mirror tag may also be a legacy provider hint. Its old
      // head start must not block playback while the version is unverified.
      final order = owner._orderFor(subject, episode);
      if (order != null &&
          (order.choice.hasPreference || order.choice.hasMemory) &&
          order.preferReady(choices) != null) {
        return choices;
      }
      if (started(_LookupStep.rules)) settle();
    }
    if (!shouldReturn(lines)) return null;
    final ready =
        answers.containsKey(_LookupStep.settle) ||
        step == _LookupStep.preferred ||
        (step == _LookupStep.probe &&
            !warmup &&
            lines.first.providerId == preferredProviderId) ||
        (step == _LookupStep.backend &&
            !pending.containsKey(_LookupStep.probe)) ||
        lines.first.id != lines.last.id;
    return ready ? choices : null;
  }

  Future<List<PlaybackLine>> run({
    RuleStartupProgress? startup,
    void Function(List<PlaybackLine>)? onVerifiedLines,
  }) async {
    final network = owner._networkFor(subject);
    try {
      final preferred = shortlist && startPreferred();
      if (retryOrder != null || (warmup && !expandAll)) {
        startFallback();
      } else {
        if (!preferred || anime) startBackend();
        final headStart = shortlist
            ? owner._interactivePreferredHeadStart
            : !expandAll && !anime
            ? const Duration(milliseconds: 300)
            : const Duration(milliseconds: 900);
        schedule(_LookupStep.headStart, headStart);
      }

      while (pending.isNotEmpty) {
        final event = await Future.any([...pending.values, cancelled.future]);
        if (!current) return const [];
        final step = event.kind;
        pending.remove(step);
        answers[step] = event.lines;
        if (retryOrder case final order?) {
          if (!order.isCurrent || network != owner._networkFor(subject)) {
            return const [];
          }
          if (step == _LookupStep.backend) backend = event.lines;
          // Review the complete response before looking for the pin. A slow
          // sibling must not hold up a match. The player verifies a pending
          // row using the same media budget, without another startup race.
          final rows = inventory();
          if (pending.isEmpty ||
              rows.any(
                (row) =>
                    order.choice.matchesPreferred(row) &&
                    (order.isReady(row) ||
                        (row.requiresClientProbe && order.canProbe(row))),
              )) {
            return rows;
          }
          continue;
        }
        if (step == _LookupStep.backend) {
          inspectBackend(event.lines);
        } else if (step == _LookupStep.probe) {
          applyProbes(event.lines);
          if (network == owner._networkFor(subject) &&
              (shortlist ? probes.isNotEmpty : probes.any(playable))) {
            owner._cacheBackendPlaybackLines(
              scope,
              subject,
              episode,
              shortlist ? backend : mergePlaybackLines([...backend, ...probes]),
              expandAll: expandAll,
            );
          }
        }
        final ready = shortlist
            ? verifiedDecision(step, onVerifiedLines)
            : inventoryDecision(step, startup);
        if (ready != null) return ready;
      }
      if (!current) return const [];
      return shortlist ? handoff(currentVerifiedLines()) : inventory();
    } finally {
      token.cancel();
    }
  }
}

/// One completion per submitted task. Racing the remaining futures after
/// each result retains callbacks on slow tasks and reorders simultaneous
/// results. Consumers pull explicitly so a winning route can stop the queue.
final class _PlaybackJobs<T> {
  _PlaybackJobs(RulePlaybackCancellationToken? token) {
    _detach = token?.register(close);
  }

  final _results = StreamController<T>(sync: true);
  late final _reader = StreamIterator(_results.stream);
  void Function()? _detach;
  int pending = 0;

  void add(Future<T> work) {
    pending++;
    work.then(
      (value) {
        if (!_results.isClosed) _results.add(value);
      },
      onError: (Object error, StackTrace trace) {
        if (!_results.isClosed) _results.addError(error, trace);
      },
    );
  }

  Future<T?> next() async {
    if (pending == 0 || _results.isClosed || !await _reader.moveNext()) {
      return null;
    }
    pending--;
    return _reader.current;
  }

  void close() {
    _detach?.call();
    unawaited(_reader.cancel());
    unawaited(_results.close());
  }
}

/// Runs every supplied playback probe with a small concurrency window and
/// emits each result as soon as it finishes. This keeps a large route
/// inventory responsive without creating a request burst.
Stream<PlaybackLine> probePlaybackLinesProgressively(
  Iterable<PlaybackLine> lines, {
  int maxConcurrent = 4,
  RulePlaybackCancellationToken? cancellationToken,
  bool reportFailures = true,
  required Future<PlaybackLine> Function(PlaybackLine line) verify,
}) async* {
  if (maxConcurrent <= 0 || cancellationToken?.isCancelled == true) return;
  final work = lines.iterator;
  final jobs = _PlaybackJobs<PlaybackLine?>(cancellationToken);
  Future<PlaybackLine?> run(PlaybackLine line) async {
    try {
      final result = await verify(line);
      return result.episodeId == line.episodeId ? result : null;
    } catch (error) {
      return reportFailures
          ? _failedPlaybackProbe(line, timedOut: error is TimeoutException)
          : null;
    }
  }

  try {
    while (cancellationToken?.isCancelled != true) {
      while (jobs.pending < maxConcurrent && work.moveNext()) {
        jobs.add(run(work.current));
        if (cancellationToken?.isCancelled == true) return;
      }
      if (jobs.pending == 0) return;
      final line = await jobs.next();
      if (line != null && cancellationToken?.isCancelled != true) yield line;
    }
  } finally {
    jobs.close();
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
  message: timedOut ? '本次线路验证超时，可重新查找线路。' : '本次线路验证失败，可重新查找线路。',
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

PlaybackTier _startupTier(PlaybackLine line) {
  final ranker = LocalRouteRanker.instance;
  return PlaybackTier(
    availability: _startupAvailabilityGroup(line),
    network: ranker.networkOrder(line),
    verification: _startupVerificationRank(line),
    cleanliness: ranker.cleanlinessTierOf(line).index,
    continuity: ranker.continuityOrder(line),
    profile: _startupProfileRank(line),
  );
}

List<PlaybackLine> rankPlaybackLinesForStartup(Iterable<PlaybackLine> lines) =>
    PlaybackTier.order(
      lines,
      _startupTier,
      unknownLatency: const Duration(days: 1),
    );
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
    bool Function(AnimeSubject)? canAccessSubject,
    AnimeRouteOrder? Function(AnimeSubject, AnimeEpisode)? animeOrder,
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
       _canAccessSubject =
           canAccessSubject ?? ((subject) => !subject.isRestricted),
       _animeOrder = animeOrder,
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
  final bool Function(AnimeSubject) _canAccessSubject;
  final AnimeRouteOrder? Function(AnimeSubject, AnimeEpisode)? _animeOrder;
  final MediaLibraryAdapter? _mediaLibrary;
  final http.Client Function()? _createStartupProbeClient;
  final DateTime Function() _now;
  DateTime get _minExpiry => _now().add(const Duration(seconds: 15));
  final Duration _interactivePreferredHeadStart;
  final Duration _backendFullRefreshDelay;
  final int _backendFullRefreshAttempts;
  final Duration _interactiveProbeBudget;
  final Duration _backgroundProbeTimeout;
  final PlaybackPrefetchCache _backendCache;
  final NextEpisodeWarmupCache _episodeWarmupCache;
  int _networkEpoch = 0;
  // In-flight only: platform scans, quick probes and warmup have separate
  // result types and keys, but exactly the same subscription lifetime.
  final _backendLookups = <String, _Lookup<_BackendRows>>{};
  final _startupProbes =
      <(String, PlaybackLine, PlaybackRequestKey), _Lookup<PlaybackLine>>{};
  final _quickLookups = <String, _Lookup<_QuickRows>>{};
  final _prefetches = <String, _Lookup<void>>{};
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
  final _activeLookupTokens = <RulePlaybackCancellationToken, String?>{};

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

  // Read at each decision, including cache hits. A prior episode's warmup
  // must not retain a superseded choice or rank a different work.
  AnimeRouteOrder? _orderFor(AnimeSubject subject, AnimeEpisode episode) {
    if (_animeOrder == null ||
        !_scope.loaded ||
        episode.subjectId != subject.id ||
        !usesAnimePlaybackPolicy(subject)) {
      return null;
    }
    final order = _animeOrder(subject, episode);
    return order != null &&
            order.episodeId == episode.id &&
            order.catalogMovie ==
                (subjectContentTypeOf(subject) == SubjectContentType.movie) &&
            order.catalogKey == subject.identityKey
        ? order
        : null;
  }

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
        SettingsController.playbackBackendSignature(_services) !=
        SettingsController.playbackBackendSignature(services);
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

  void resetVisibility(List<LibraryEntry> visibleHistory) {
    _history = List.unmodifiable(visibleHistory);
    _invalidateAsyncWork();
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

  /// A preference may only exist in the expanded inventory. Fetch it fresh
  /// without retiring this episode's current foreground or panel subscribers.
  Future<List<PlaybackLine>> refreshAnimePreference(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required RulePlaybackCancellationToken cancellationToken,
    String? preferredProviderId,
  }) async {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return const [];
    if (cancellationToken.isCancelled || !_scope.isCurrent(scope)) {
      return const [];
    }
    final order = _orderFor(subject, episode);
    if (order == null || !order.isCurrent || !order.choice.hasPreference) {
      return const [];
    }
    return _LookupRace(
      this,
      scope,
      subject,
      episode,
      expandAll: true,
      forceRefresh: true,
      preferredProviderId: preferredProviderId,
      retryOrder: order,
      caller: cancellationToken,
    ).run();
  }

  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final scope = _scope.capture();
    final budget = cancellationToken?.probeBudget;
    final epoch = budget?.generation;
    if (line is MediaLibraryPlaybackLine || budget?.disposed == true) {
      return line;
    }
    final verified = await _verifyLine(
      line,
      enrichMetadata: enrichMetadata,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
    if (!_scope.isCurrent(scope) ||
        cancellationToken?.isCancelled == true ||
        budget?.generation != epoch) {
      return line;
    }
    if (verified.episodeId != line.episodeId) {
      return _failedPlaybackProbe(line, timedOut: false);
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
    if (!_canAccessSubject(subject)) return const [];
    if (cancellationToken?.isCancelled ?? false) return const [];
    final network = _networkFor(subject);
    final previousBundle = forceRefresh && expandAll
        ? _episodeWarmupCache.read(_episodePrefetchKey(scope, subject, episode))
        : null;
    if (forceRefresh) {
      _retireEpisode(scope, subject, episode);
      if (!_scope.isCurrent(scope)) return const [];
    }
    final preferred = LocalRouteRanker.instance.preferredProvider(
      preferredProviderId,
    );
    RuleStartupProgress? startup;
    _Lookup<_QuickRows>? quickJob;
    Future<List<PlaybackLine>> discoverOnline(
      RulePlaybackCancellationToken? token,
    ) {
      final race = _LookupRace(
        this,
        scope,
        subject,
        episode,
        forceRefresh: forceRefresh,
        expandAll: expandAll,
        preferredProviderId: preferred,
        warmup: lookupIntent == PlaybackLookupIntent.warmup,
        caller: token,
      );
      quickJob?.race = race;
      return race.run(startup: startup);
    }

    Future<List<PlaybackLine>> discover(
      RulePlaybackCancellationToken? token,
    ) async {
      final adapter = _mediaLibrary;
      if (adapter == null || !_usesBackendPlayback(subject)) {
        return discoverOnline(token);
      }
      // One lifetime for both sources. A retired lookup must release the
      // library subscription even while it is waiting for its first item.
      final owner = token?.fork() ?? RulePlaybackCancellationToken();
      _track(
        owner,
        token,
        episodeKey: _episodePrefetchKey(scope, subject, episode),
      );
      bool current() => !owner.isCancelled && _scope.isCurrent(scope);
      final source = adapter.lookup(
        subject,
        episode,
        forceRefresh: forceRefresh,
      );
      final local = StreamIterator(expandAll ? source : source.take(1));
      owner.register(() => unawaited(local.cancel()));
      final matches = <PlaybackLine>[];
      Future<List<PlaybackLine>> readLibrary() async {
        while (await local.moveNext() && current()) {
          matches.add(local.current);
        }
        return matches;
      }

      try {
        final library = readLibrary();
        final online = discoverOnline(owner);
        if (expandAll) {
          final results = await Future.wait([library, online]);
          return current()
              ? mergePlaybackLines(results.expand((rows) => rows))
              : const [];
        }

        // Let both run immediately. Only a preferred private match may
        // finish the interactive lookup during its head start.
        final public = online.onError((_, _) => const <PlaybackLine>[]);
        await library.timeout(
          _interactivePreferredHeadStart,
          onTimeout: () => const [],
        );
        if (!current()) return const [];
        if (matches.any(
          (line) =>
              !LocalRouteRanker.instance.isAdDemoted(line) &&
              (preferred == null ||
                  preferred.isEmpty ||
                  preferred == line.providerId),
        )) {
          return matches;
        }
        final lines = await public;
        if (matches.isEmpty && !lines.any((line) => line.available)) {
          await library;
        }
        if (!current()) return const [];
        return matches.isEmpty
            ? lines
            : mergePlaybackLines([...matches, ...lines]);
      } finally {
        owner.cancel();
      }
    }

    if (expandAll || lookupIntent != PlaybackLookupIntent.interactive) {
      final result = await discover(cancellationToken);
      if (previousBundle != null &&
          network == _networkFor(subject) &&
          cancellationToken?.isCancelled != true &&
          _scope.isCurrent(scope)) {
        // A full refresh may replenish a prior warmup from its own verified
        // results. Never restore the old URLs or their superseded aliases.
        _cacheEpisodeWarmup(
          scope,
          subject,
          episode,
          ReviewedRequests.view(result, subject.identityKey),
          preferredProviderId: preferred ?? previousBundle.preferredProviderId,
        );
      }
      return result;
    }
    final base = '${_episodePrefetchKey(scope, subject, episode)}|';
    final checking = _pendingAnimationCheck(base);
    final join =
        !forceRefresh &&
        preferred != null &&
        // An unpinned lookup can finish with just a private match before
        // the remembered public route has finished its device check.
        _mediaLibrary?.mayHaveLibraries != true &&
        checking != null &&
        checking.backend.any(
          (line) =>
              line.providerId == preferred &&
              !checking.ranker.avoidForAutoplay(line) &&
              checking.qualified(line),
        );
    final key = join ? base : '$base${preferred ?? ''}';
    if (!_scope.isCurrent(scope)) return const [];
    final rows = await _quickLookups.share(key, cancellationToken, (job) async {
      quickJob = job;
      final token = job.token;
      if (!forceRefresh &&
          (preferredProviderId?.trim().isEmpty ?? true) &&
          subjectContentTypeOf(subject) == SubjectContentType.series) {
        startup = RuleStartupProgress();
      }
      final lines = await discover(token);
      return (
        lines: await _rankInteractiveCandidates(
          scope,
          lines,
          preferred,
          token,
          animeOrder: _orderFor(subject, episode),
        ),
        probes: job.race?.probes ?? const <PlaybackLine>[],
        rules: startup,
      );
    });
    if (rows == null ||
        cancellationToken?.isCancelled == true ||
        !_scope.isCurrent(scope)) {
      return const [];
    }
    final result = join
        ? _warmupShortlist(
            rows.lines.where(checking.qualified),
            preferred,
            animeOrder: _orderFor(subject, episode),
          )
        : rows.lines;
    if (cancellationToken != null && network == _networkFor(subject)) {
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
                line.availableWithUrl &&
                !LocalRouteRanker.instance.manualOnly(line),
          );
      _coldQuickAttempt[cancellationToken] = noCandidates || waiting
          ? (
              skipQuick: noCandidates,
              failed: {
                for (final line in rows.probes)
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
              rules: rows.rules,
            )
          : null;
    }
    return result;
  }

  /// Offline jobs persist routes. Only search the public/rule inventory here.
  Future<List<PlaybackLine>> downloadLinesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => !_canAccessSubject(subject)
      ? Future.value(const [])
      : _LookupRace(
          this,
          _scope.capture(),
          subject,
          episode,
          expandAll: true,
          caller: cancellationToken,
        ).run();

  Future<List<PlaybackLine>> _rankInteractiveCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines,
    String? preferredProviderId,
    RulePlaybackCancellationToken token, {
    required AnimeRouteOrder? animeOrder,
    bool domesticOnly = false,
  }) async {
    if (!_scope.isCurrent(scope) || token.isCancelled) return const [];
    final createClient = _createStartupProbeClient;
    if (lines.length < 2) return lines;
    final ranker = LocalRouteRanker.instance;
    final order = animeOrder?.activeFor(lines) == true ? animeOrder : null;
    if (createClient == null && order == null) {
      return ranker.fallbacksLast(lines);
    }
    final baseline = createClient == null
        ? ranker.fallbacksLast(lines)
        : rankPlaybackLinesForStartup(lines);
    final minExpiry = _minExpiry;
    final ready = baseline.where(
      (line) => NextEpisodeWarmupCache.isVerifiedReusable(line, minExpiry),
    );
    // Restrict a speed race to equally preferred, already eligible peers.
    // Pending rows can be checked earlier, never promoted on timing alone.
    final group = order?.bestReadyGroup(
      ReviewedRequests.view(ready.toList(), order.catalogKey),
    );
    final target = group == null ? null : ranker.firstReady(group);
    final ranked = target == null || identical(target, baseline.first)
        ? baseline
        : [target, ...baseline.where((line) => !identical(line, target))];
    if (createClient == null) return ranked;
    final unchanged = domesticOnly && order == null ? lines : ranked;
    final preferred = ready.where(
      (line) =>
          line.providerId == preferredProviderId &&
          !ranker.avoidForAutoplay(line),
    );
    final pool =
        group ??
        (preferred.isEmpty || ranker.isAnimationPrimary(ready.first)
            ? ready
            : preferred);
    final first = pool.firstOrNull;
    if (first == null || !LocalRouteRanker.canRace(first)) {
      return unchanged;
    }
    final tier = _startupTier(first);
    if (first.animeMirror &&
        tier.network == 1 &&
        !first.clientVerified &&
        !ranker.avoidForAutoplay(first)) {
      final eligible = pool.where(
        (line) =>
            line.animeMirror &&
            line.serverVerified &&
            !line.clientVerified &&
            LocalRouteRanker.canRace(line) &&
            ranker.networkOrder(line) == tier.network &&
            !ranker.avoidForAutoplay(line) &&
            ranker.cleanlinessTierOf(line).index == tier.cleanliness &&
            ranker.continuityOrder(line) == tier.continuity &&
            (first.videoHeight == null ||
                line.videoHeight == null ||
                line.videoHeight! >= first.videoHeight!),
      );
      final requests = <PlaybackRequestKey>{};
      final choices = _prioritizeProbeHosts(eligible, prioritizeAll: true)
          .where((line) => requests.add(playbackMediaRequestKey(line)))
          .take(3)
          .toList();
      if (choices.length < 2) return unchanged;
      return _qualifyDomesticMirrors(scope, ranked, choices, token);
    }
    if (domesticOnly) return unchanged;
    // Only compare peers. A quicker response must not outrank a cleaner line,
    // a higher-priority domestic CDN, an already checked route, or a container
    // that starts more efficiently.
    // Client verification already read the actual media. For server-only
    // evidence, paths on the same host can still deliver different results.
    if (first.clientVerified) return ranked;
    final requests = <PlaybackRequestKey>{};
    final peers = pool
        .where(
          (line) =>
              LocalRouteRanker.canRace(line) &&
              _startupTier(line).compareTo(tier) == 0 &&
              (first.videoHeight == null ||
                  line.videoHeight == null ||
                  line.videoHeight! >= first.videoHeight!),
        )
        .take(4)
        .where((line) => requests.add(playbackMediaRequestKey(line)))
        .toList();
    if (peers.length < 2) return ranked;

    final client = createClient();
    final unregister = token.register(client.close);
    try {
      final winner = await ranker.raceFastestPlayable(
        peers,
        client: client,
        cancellationToken: token,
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
    final work = token.fork();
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
            ranker.avoidForAutoplay(hit) ||
            !NextEpisodeWarmupCache.isVerifiedReusable(hit, _minExpiry)) {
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

  static List<PlaybackLine> _warmupShortlist(
    Iterable<PlaybackLine> lines,
    String? preferredProviderId, {
    required AnimeRouteOrder? animeOrder,
  }) {
    final ranked = rankPlaybackLinesForStartup(
      animeOrder == null ? lines : lines.where(animeOrder.admits),
    );
    if (ranked.length < 2) return ranked;
    final primary =
        animeOrder?.preferReady(ranked) ??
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
    var backup = second;
    if (animeOrder != null && second != null) {
      final hostPenalty = _reserveHostPenalty(primary, second);
      if (hostPenalty != null) {
        final group = animeOrder.bestReadyGroup([
          second,
          ...distinct.where((line) => hostPenalty(line) == 0),
        ], backupHostPenalty: hostPenalty);
        backup = LocalRouteRanker.instance.firstReady(group) ?? second;
      }
    }
    return List<PlaybackLine>.unmodifiable([primary, ?backup]);
  }

  // Compare eligible alternatives with the existing spare. A different
  // spelling of the same host, a different access policy or weaker evidence
  // does not qualify as an independent exit.
  static int Function(PlaybackLine)? _reserveHostPenalty(
    PlaybackLine current,
    PlaybackLine first,
  ) {
    if (!current.acceptsPublicProbe ||
        !first.acceptsPublicProbe ||
        current.isLive ||
        first.isLive ||
        first.isChapterResolution) {
      return null;
    }
    final host = AnimeRouteOrder.deliveryHost(current);
    if (host.isEmpty || host != AnimeRouteOrder.deliveryHost(first)) {
      return null;
    }
    return (line) {
      if (!line.acceptsPublicProbe ||
          line.publicHttpOnly != first.publicHttpOnly ||
          line.clientVerified != first.clientVerified ||
          line.serverVerified != first.serverVerified) {
        return 1;
      }
      final candidate = AnimeRouteOrder.deliveryHost(line);
      return candidate.isNotEmpty && candidate != host ? 0 : 1;
    };
  }

  // Called only after matching the submitted route and access policy.
  static bool _samePendingEvidence(PlaybackLine line, PlaybackLine failed) =>
      line.needsDeviceCheck &&
      !line.isLive &&
      line.expiresAt == failed.expiresAt &&
      line.captionEvidence == failed.captionEvidence &&
      line.adFallback == failed.adFallback &&
      line.catalogRuntime == failed.catalogRuntime &&
      (!failed.requiresClientProbe ||
          line.serverVerified == failed.serverVerified);

  static bool _canProbeAtStartup(PlaybackLine line, DateTime minExpiry) =>
      line.needsDeviceCheck &&
      (line.requiresClientProbe || (line.available && line.serverVerified)) &&
      (line.hasRouteUrl || line.clientResolver != null) &&
      (line.expiresAt == null || line.expiresAt!.isAfter(minExpiry));

  bool allowsRecentRoute(
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine line,
  ) {
    if (!_scope.loaded) return true;
    final scope = _scope.capture();
    return !_scope.isCurrent(scope) ||
        ((_orderFor(subject, episode)?.admits(line) ?? true) &&
            _cachedVetoes(scope, subject, episode)?.contains(line) != true);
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

  // The raw catalogue is cached before its on-device checks finish. Keep
  // Play on the same in-flight request until the preferred tier settles.
  _LookupRace? _pendingAnimationCheck(String key) {
    final race = _quickLookups[key]?.race;
    return race != null && race.awaitingAnimationProbe ? race : null;
  }

  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return null;
    final episodeKey = _episodePrefetchKey(scope, subject, episode);
    final prefetched = _episodeWarmupCache.read(
      episodeKey,
      minValidity: minValidity,
    );
    // Detail warmup runs before the remembered route is supplied. A local
    // hit from that search must not pre-empt a different saved choice.
    final respectChoice =
        prefetched != null &&
        prefetched.preferredProviderId == null &&
        (preferredProviderId?.isNotEmpty ?? false) &&
        usesLiveActionRoutes(subject);
    final cached = <PlaybackLine>[
      if (prefetched != null)
        for (final line in prefetched.allLines)
          if (!respectChoice ||
              !line.managedLiveAction ||
              line.providerId == preferredProviderId ||
              !_ruleState.isEnabled(line.providerId))
            line,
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
    final ranker = LocalRouteRanker.instance;
    final order = _orderFor(subject, episode);
    final ready =
        (_cachedVetoes(scope, subject, episode)?.project(cached) ?? cached)
            .where(_compatibleEdition(subject))
            .where(
              (line) =>
                  line.episodeId == episode.id &&
                  (order?.admits(line) ?? true) &&
                  NextEpisodeWarmupCache.isVerifiedReusable(line, minExpiry),
            );
    final selected = order != null && order.activeFor(ready)
        ? order.preferReady(ready.toList())
        : ranker.firstReady(ready, preferredProviderId: preferredProviderId);
    if (selected != null &&
        !ranker.isAnimationPrimary(selected) &&
        _pendingAnimationCheck('$episodeKey|') != null) {
      return null;
    }
    return selected;
  }

  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return null;
    final bundle = _episodeWarmupCache.read(
      _episodePrefetchKey(scope, subject, episode),
      minValidity: minValidity,
    );
    if (bundle == null) return null;
    final order = _orderFor(subject, episode);
    if (order != null && !bundle.allLines.every(order.admits)) return null;
    if (order != null &&
        order.activeFor(bundle.allLines) &&
        (!identical(order.preferReady(bundle.allLines), bundle.primary) ||
            !bundle.allLines.every(order.isReady))) {
      return null;
    }
    return bundle;
  }

  Future<List<PlaybackLine>> prepareSingleBackupForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required PlaybackLine currentLine,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return const [];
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
    final token = _lookupToken(subject, cancellationToken);
    _track(token, cancellationToken);
    final compatible = _compatibleEdition(subject);
    bool suitable(PlaybackLine line) =>
        line.episodeId == episode.id &&
        compatible(line) &&
        !line.isLive &&
        !playbackRepeatsMediaRequest(currentLine, line) &&
        NextEpisodeWarmupCache.isVerifiedReusable(line, _minExpiry) &&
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
      Future<List<PlaybackLine>> local() async {
        final rows = await token.waitFor(
          alternate.verifiedFallbackLinesExcludingProvider(
            subject,
            episode,
            excludedProviderId: currentLine.providerId,
            cancellationToken: token,
          ),
          const Duration(seconds: 8),
        );
        if (rows == null) return const [];
        return ReviewedRequests.view(rows, subject.identityKey)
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
      }

      // A failed or empty result cannot retire the other source. Preserve
      // the server inventory if neither source produced an automatic spare.
      final fallback = local().onError((_, _) => const <PlaybackLine>[]);
      var result = await Future.any([server, fallback]);
      if (!result.any(suitable)) {
        result = await fallback;
        if (result.isEmpty) result = await server;
      }
      return _scope.isCurrent(scope) && !token.isCancelled ? result : const [];
    } finally {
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
        NextEpisodeWarmupCache.isVerifiedReusable(line, _minExpiry);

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
      final order = _orderFor(subject, episode);
      final backup = ranker
          .fallbacksLast(
            checked.where(
              (line) => ready(line) && (order?.isReady(line) ?? true),
            ),
          )
          .firstOrNull;
      final penalty = backup == null ? null : ranker.autoplayPenalty(backup);
      if (penalty == 0) break;
      final candidates = _backendLinesNeedingBackgroundProbe(checked).where(
        (line) =>
            isOther(line) &&
            (line.isChapterResolution || (order?.admits(line) ?? true)) &&
            (penalty == null || ranker.autoplayPenalty(line) < penalty) &&
            (line.requiresClientProbe || line.cacheState == 'stale') &&
            !attempted.contains(_backendProbeRequestKey(line)),
      );
      final probed = await probeSinglePlaybackBackupSequentially(
        _orderedProbes(candidates, order, reserveFor: currentLine),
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
            (line) =>
                ready(line) &&
                (order?.isReady(line) ?? true) &&
                !ranker.avoidForAutoplay(line),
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
    PlaybackRuleCoverage? continueFrom,
  }) => _inventoryStream(
    _scope.epoch,
    subject,
    episode,
    cancellationToken,
    continueFrom,
  );

  // Every listener owns a scan, and all listeners share the account epoch
  // that requested the stream. Keep network work lazy until subscription.
  Stream<PlaybackLineLookupUpdate> _inventoryStream(
    int epoch,
    AnimeSubject subject,
    AnimeEpisode episode,
    RulePlaybackCancellationToken? cancellationToken,
    PlaybackRuleCoverage? continueFrom,
  ) => Stream.multi((events) {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) {
      events.close();
      return;
    }
    final token = _lookupToken(subject, cancellationToken);
    bool active() => !token.isCancelled && _scope.isCurrent(scope);
    if (epoch != scope.epoch ||
        !active() ||
        cancellationToken?.isCancelled == true) {
      events.close();
      return;
    }
    final previous = _coldQuickAttempt[cancellationToken ?? token];
    _coldQuickAttempt[cancellationToken ?? token] = null;
    final coldStart =
        previous != null &&
        previous.episode == _episodePrefetchKey(scope, subject, episode) &&
        previous.until.isAfter(_now());
    final skipQuick = coldStart && previous.skipQuick;
    final waitingForAnime = coldStart && usesAnimationSources(subject);
    var qualify = waitingForAnime && _createStartupProbeClient != null;
    // Never serialize a full scan, private media or local rules behind a
    // second network round trip. Each producer can publish independently.
    Stream<PlaybackLineLookupUpdate> backendUpdates() async* {
      var checked = const <PlaybackLine>[];
      final scheduled = <Object>{};
      var remainingHttp = _maxBackgroundHttpProbes;
      final reserved = <PlaybackRequestKey>{};
      var panelChecks = const <PlaybackRequestKey>{};
      var remainingWeb = _maxBackgroundWebViewResolves;
      var completed = 0;
      var discoveryPending = false;
      final jobs = _PlaybackJobs<_InventoryEvent>(token);
      final waiting = Queue<PlaybackLine>();
      final inFlight = <PlaybackLine, RulePlaybackCancellationToken>{};

      bool enoughRoutes() =>
          checked
              .where((line) => line.availableWithUrl)
              .take(_skipBackgroundWebViewPlayableThreshold)
              .length ==
          _skipBackgroundWebViewPlayableThreshold;

      // Quick and partial responses share one queue. Spend each request and
      // each slot once, even when a later poll repeats the entire inventory.
      void scheduleProbes() {
        final raw = _backendLinesNeedingBackgroundProbe(checked).where((line) {
          // The playback panel measures optional timings after the first
          // frame. Stale, unverified and chapter routes still need discovery.
          if (token.probeBudget?.schedulesTimings == true &&
              line.available &&
              line.serverVerified &&
              !line.needsDeviceCheck &&
              !line.isChapterResolution) {
            return false;
          }
          return !scheduled.contains(_backendProbeRequestKey(line));
        });
        final http = raw.where((line) => line.clientResolver == null);
        final ordered = _orderedProbes(http, _orderFor(subject, episode));
        int enqueue(Iterable<PlaybackLine> candidates, int remaining) {
          for (final line in candidates) {
            if (remaining == 0) break;
            if (!scheduled.add(_backendProbeRequestKey(line))) continue;
            if (token.probeBudget?.schedulesTimings == true) {
              reserved.add(playbackMediaRequestKey(line));
            }
            waiting.add(line);
            remaining--;
          }
          return remaining;
        }

        remainingHttp = enqueue(ordered, remainingHttp);
        // Once all discovery slots are assigned no future snapshot can
        // enqueue another HTTP check. Let the panel time the overflow while
        // unrelated providers finish. Aliases of a reserved request must wait.
        if (remainingHttp == 0 && token.probeBudget?.schedulesTimings == true) {
          panelChecks = Set.unmodifiable(
            http
                .where(
                  (line) => line.animePlaybackMirror && line.needsDeviceCheck,
                )
                .map(playbackMediaRequestKey)
                .where((key) => !reserved.contains(key)),
          );
        }
        if (!enoughRoutes()) {
          remainingWeb = enqueue(
            raw.where((line) => line.clientResolver != null),
            remainingWeb,
          );
        }
      }

      Future<_InventoryEvent> verify(PlaybackLine line) async {
        // Keep a slot until publication, so queued web work sees the latest
        // verified count even when all four HTTP checks finish together.
        final owner = inFlight[line] = token.fork();
        final needed =
            checked.contains(line) &&
            (line.clientResolver == null || !enoughRoutes());
        final result = needed
            ? await _verifyWithinBudget(
                line,
                parent: token,
                request: owner,
                budget: _backgroundProbeTimeout,
                enrichMetadata: true,
              )
            : line;
        return (source: null, probe: (request: line, result: result));
      }

      final progress = waitingForAnime
          ? PlaybackScanProgress.early()
          : PlaybackScanProgress();
      var provisional = const <Object>{};
      Stream<List<PlaybackLine>> expandedEvents() async* {
        // A bounded HTTP response may precede the shared server scan finishing.
        // Keep collecting its snapshots; partial data is never a complete list.
        for (
          var attempt = 0;
          attempt < _backendFullRefreshAttempts;
          attempt++
        ) {
          if (!active()) return;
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
          if (!active()) return;
          // A transport timeout is also returned as an empty list. It cannot
          // certify completion of a previously pending server scan.
          if (expanded.isNotEmpty ||
              progress.pending ||
              progress.provisional != null) {
            discoveryPending =
                progress.pending ||
                expanded.any((line) => line.cacheState == 'partial');
            if (expanded.isNotEmpty || progress.provisional != null) {
              yield expanded;
            }
          }
          if (!discoveryPending || attempt + 1 == _backendFullRefreshAttempts) {
            break;
          }
          await _waitForBackendRefresh(token);
        }
      }

      Stream<List<PlaybackLine>> quickEvents() async* {
        if (skipQuick) return;
        final quick = await _backendLinesForEpisode(
          scope,
          subject,
          episode,
          cancellationToken: token,
        );
        if (!active()) return;
        yield mergePlaybackLines(quick);
      }

      final quick = StreamIterator(quickEvents());
      final expanded = StreamIterator(expandedEvents());
      final sources = [
        quick,
        expanded,
        if (_mediaLibrary != null && _usesBackendPlayback(subject))
          StreamIterator(
            _mediaLibrary
                .lookup(subject, episode)
                .map((line) => <PlaybackLine>[line]),
          ),
      ];
      var expanding = true;
      void poll(StreamIterator<List<PlaybackLine>> source) {
        jobs.add(
          source.moveNext().then((more) {
            if (source == expanded && !more) expanding = false;
            return (source: more ? source : null, probe: null);
          }),
        );
      }

      try {
        sources.forEach(poll);
        while (jobs.pending > 0) {
          final event = await jobs.next();
          if (event == null || !active()) {
            return;
          }
          final (:source, :probe) = event;
          if (source == null && probe == null) continue;
          var withdrawn = const <PlaybackLine>[];
          if (source != null) {
            final discovered = source.current;
            // The provisional set belongs to this expanded scan. A server
            // timeout or a sibling quick result is not a revocation.
            final early = progress.provisional;
            if (source == expanded &&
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
                    inFlight[line]?.cancel();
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
            if (source == quick && checked.isNotEmpty) {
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
                if (line.available && !line.needsDeviceCheck) {
                  confirmed[key] = line;
                }
                if (checked.contains(old)) {
                  checked = _replaceBackendRouteProbe(checked, line);
                }
              }
              incoming = incoming.map((line) {
                if ((!line.available && !line.requiresClientProbe) ||
                    !line.needsDeviceCheck) {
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
                  animeOrder: _orderFor(subject, episode),
                  domesticOnly: true,
                );
                if (!active()) return;
              }
            }
            if (source == expanded || source == quick) scheduleProbes();
          }
          if (probe != null) {
            final (:request, :result) = probe;
            inFlight.remove(request);
            // Only this submission may upgrade this exact snapshot. A newer
            // confirmation can replace it while the device check is running.
            if (_backendProbeRequestKey(request) ==
                    _backendProbeRequestKey(result) &&
                checked.any((line) => identical(line, request))) {
              checked = _replaceBackendRouteProbe(checked, result);
            }
            completed++;
          }
          yield PlaybackLineLookupUpdate(
            lines: checked,
            withdrawn: withdrawn,
            panelChecks: panelChecks,
            completedRules: completed,
            totalRules:
                scheduled.length + (expanding && source != expanded ? 1 : 0),
            phase: probe == null
                ? PlaybackLineLookupPhase.discovery
                : PlaybackLineLookupPhase.verification,
          );
          if (source != null) poll(source);
          while (waiting.isNotEmpty &&
              inFlight.length < _maxBackgroundProbeConcurrency &&
              active()) {
            jobs.add(verify(waiting.removeFirst()));
          }
        }
      } finally {
        jobs.close();
        await Future.wait(sources.map((source) => source.cancel()));
      }
      if (!active()) return;
      yield PlaybackLineLookupUpdate(
        lines: checked,
        panelChecks: panelChecks,
        completedRules: scheduled.isEmpty ? 1 : scheduled.length,
        totalRules: scheduled.isEmpty ? 1 : scheduled.length,
        phase: PlaybackLineLookupPhase.complete,
        timedOut: discoveryPending,
      );
    }

    final subscriptions = <StreamSubscription<PlaybackLineLookupUpdate>>[];
    // The normal done event releases the producers in order. Only a paused
    // listener needs an earlier signal, and both paths await the same work.
    late final releasing = Future.wait(subscriptions.map((s) => s.cancel()));
    void Function()? detach;
    _track(
      token,
      cancellationToken,
      episodeKey: _episodePrefetchKey(scope, subject, episode),
    );
    token.register(events.close);
    events.onCancel = () async {
      token.cancel();
      await releasing;
    };
    events.onPause = () {
      detach = token.register(() => releasing.ignore());
      for (final s in subscriptions) {
        s.pause();
      }
    };
    events.onResume = () {
      detach?.call();
      for (final s in subscriptions) {
        s.resume();
      }
    };
    final ruleState = _ruleState;
    final hasRules = _mayHaveRuleProviders(ruleState);
    final both = continueFrom == null && hasRules;
    var remaining = both ? 2 : 1;
    PlaybackLineLookupUpdate? latestBackendUpdate;
    PlaybackLineLookupUpdate? latestRuleUpdate;

    // Inventories accumulate. Only the current event can remove a row or
    // replace a provider. Replaying the prior delta could erase a later line.
    PlaybackLineLookupUpdate combined([PlaybackLineLookupUpdate? change]) =>
        PlaybackLineLookupUpdate(
          lines: mergePlaybackLines(<PlaybackLine>[
            ...?latestBackendUpdate?.lines,
            if (latestRuleUpdate != null)
              ...linesMatchingEpisode(latestRuleUpdate!.lines, episode.id),
          ]),
          completedRules:
              (latestBackendUpdate?.completedRules ?? 0) +
              (latestRuleUpdate?.completedRules ?? 0),
          totalRules:
              (latestBackendUpdate?.totalRules ?? 1) +
              (latestRuleUpdate?.totalRules ?? 0),
          phase: change == null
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
          withdrawn: change?.withdrawn ?? const [],
          panelChecks: latestBackendUpdate?.panelChecks ?? const {},
          resolvedProviderId: change?.resolvedProviderId,
          ruleCoverage: change == null ? latestRuleUpdate?.ruleCoverage : null,
        );

    void fail(Object error, StackTrace trace) {
      if (!token.isCancelled) events.addError(error, trace);
      token.cancel();
    }

    void listen(
      Stream<PlaybackLineLookupUpdate> source, {
      bool backend = false,
    }) {
      final subscription = source.listen(
        (update) {
          if (!active()) return;
          if (backend) {
            latestBackendUpdate = update;
          } else {
            latestRuleUpdate = update;
          }
          events.addSync(both ? combined(update) : update);
        },
        onError: fail,
        onDone: () {
          if (--remaining > 0 || token.isCancelled) return;
          if (both && _scope.isCurrent(scope)) events.addSync(combined());
          events.closeSync();
        },
      );
      subscriptions.add(subscription);
    }

    try {
      if (continueFrom == null) {
        listen(backendUpdates(), backend: true);
        if (!hasRules) return;
      }
      final repository = hasRules ? _ruleRepository(ruleState) : null;
      if (repository is RulePlaybackSourceRepository) {
        listen(
          repository.lineUpdatesForEpisode(
            subject,
            episode,
            cancellationToken: token,
            startup: skipQuick ? previous.rules : null,
            inventoryScope: inventoryScope,
            continueFrom: continueFrom,
          ),
        );
      } else if (continueFrom == null && repository != null) {
        listen(
          repository.lineUpdatesForEpisode(
            subject,
            episode,
            cancellationToken: token,
          ),
        );
      } else {
        events.closeSync();
      }
    } catch (error, trace) {
      fail(error, trace);
    }
  });

  Future<void> _waitForBackendRefresh(
    RulePlaybackCancellationToken token,
  ) async {
    if (token.isCancelled || _backendFullRefreshDelay == Duration.zero) return;
    final done = Completer<void>();
    final timer = Timer(_backendFullRefreshDelay, done.complete);
    final unlink = token.register(() {
      if (!timer.isActive) return;
      timer.cancel();
      done.complete();
    });
    await done.future;
    unlink();
  }

  void prefetchPlayback(AnimeSubject subject, List<AnimeEpisode> episodes) {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return;
    if (episodes.isEmpty || !_usesBackendPlayback(subject)) return;
    final history = _history
        .where((item) => sameSubjectIdentity(item.subject, subject))
        .firstOrNull;
    final episode = episodeToStart(episodes, history);
    if (episode == null) return;
    final key = _prefetchJobKey(scope, subject, episode);
    if (_prefetches.containsKey(key)) return;
    unawaited(
      _prefetches
          .share(
            key,
            null,
            (job) => _prefetchAndRankPlayback(
              scope,
              subject,
              episode,
              job: job,
              cacheEpisode: false,
            ),
          )
          .onError((_, _) {}),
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
    if (!_canAccessSubject(subject)) return;
    if (cancellationToken?.isCancelled == true ||
        !isPrefetchableSubject(subject)) {
      return;
    }
    final key = _prefetchJobKey(scope, subject, episode, episodeCache: true);
    if (forceRefresh) {
      _retireEpisode(scope, subject, episode, prefetchOnly: true);
      if (!_scope.isCurrent(scope)) return;
    }
    await _prefetches.share(
      key,
      cancellationToken,
      (job) => _prefetchAndRankPlayback(
        scope,
        subject,
        episode,
        job: job,
        cacheEpisode: true,
        preferredProviderId: preferredProviderId,
        forceRefresh: forceRefresh,
      ),
      cancelCallerOnRetirement: true,
    );
  }

  void clearCaches() => _invalidateAsyncWork(retireInventory: false);

  // Keys starting with this prefix share the animation-only probe epoch.
  // Other keys start with a JSON array and cannot collide with this prefix.
  static const _animePrefix = 'anime|';

  /// Invalidate old choices on network or preference changes, without
  /// retiring the foreground inventory or another media type's warmup.
  void invalidateWarmupsForNetwork() {
    // Detach pending checks before cancelling background subscribers. The
    // existing foreground reader may finish, but a new one cannot join it.
    _networkEpoch++;
    final jobs = [
      for (final key in _prefetches.keys.toList())
        if (key.startsWith(_animePrefix)) _prefetches.remove(key)!,
    ];
    _backendCache.removePrefix(_animePrefix);
    _episodeWarmupCache.removePrefix(_animePrefix);
    for (final job in jobs) {
      job.cancel();
    }
  }

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _retireAccount();
  }

  Future<void> _prefetchAndRankPlayback(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required _Lookup<void> job,
    required bool cacheEpisode,
    String? preferredProviderId,
    bool forceRefresh = false,
  }) async {
    final cancellationToken = job.token;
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
        ? await _LookupRace(
            this,
            scope,
            subject,
            episode,
            forceRefresh: forceRefresh,
            caller: cancellationToken,
            preferredProviderId: preferred,
            warmup: true,
          ).run(onVerifiedLines: publishReady)
        : await linesForEpisode(
            subject,
            episode,
            forceRefresh: forceRefresh,
            preferredProviderId: preferred,
            cancellationToken: cancellationToken,
          );
    if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
    // Reuse the actual device winner when Play follows a detail lookup.
    // A mirror's public tag need not have a provider prefix. Keep the
    // original backend snapshot for remembered choices and independent exits.
    if (!cacheEpisode &&
        _mediaLibrary?.mayHaveLibraries != true &&
        prefetchedWarmupBundleForEpisode(subject, episode) == null) {
      final liveAction = usesLiveActionRoutes(subject);
      final verified = ReviewedRequests.view(lines, subject.identityKey).where(
        (line) =>
            line.clientVerified &&
            !line.isLive &&
            (liveAction
                ? line.managedLiveAction &&
                      _ruleState.isEnabled(line.providerId)
                : line.animePlaybackMirror &&
                      line.serverVerified &&
                      line.episodeId == episode.id &&
                      LocalRouteRanker.instance.isAnimationPrimary(line)),
      );
      if (verified.isNotEmpty) {
        _cacheEpisodeWarmup(
          scope,
          subject,
          episode,
          verified,
          preferredProviderId: preferred,
        );
      }
    }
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
    candidates =
        _orderFor(subject, episode)?.prioritizeForProbe(candidates) ??
        candidates;
    final refreshThreshold = _minExpiry;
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
                  // The interactive lookup already spent the domestic
                  // check's deadline. Do not immediately start it again.
                  (cacheEpisode ||
                      !line.needsDeviceCheck ||
                      !LocalRouteRanker.instance.isAnimationPrimary(line)) &&
                  (line.serverVerified || line.requiresClientProbe) &&
                  (line.hasRouteUrl || line.clientResolver != null) &&
                  (line.expiresAt == null ||
                      line.expiresAt!.isAfter(refreshThreshold)),
            )
            .take(cacheEpisode ? 2 : 3)
            .toList(growable: false);
    // A final probe belongs to its requesting player. If that player
    // leaves while another viewer is waiting, retry only unfinished probes
    // under the surviving shared request.
    var pending = probeCandidates;
    for (final token in [?job.soleCaller, cancellationToken]) {
      Future<PlaybackLine> verify(PlaybackLine line) {
        final child = _networkFor(subject) == 0 || token.probeBudget != null
            ? token
            : _lookupToken(subject, token);
        final unlink = identical(child, token)
            ? null
            : token.register(child.cancel);
        final result = verifyPlaybackLine(
          line,
          enrichMetadata: false,
          cancellationToken: child,
        );
        return unlink == null ? result : result.whenComplete(unlink);
      }

      await for (final verified in probePlaybackLinesProgressively(
        pending,
        maxConcurrent: cacheEpisode ? 2 : 3,
        cancellationToken: token,
        verify: verify,
      )) {
        if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
        candidates = _replaceBackendRouteProbe(candidates, verified);
        publishReady(candidates);
      }
      if (!_scope.isCurrent(scope) || cancellationToken.isCancelled) return;
      if (!token.isCancelled) break;
      pending = probeCandidates.where(candidates.contains).toList();
    }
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
    final minExpiry = _minExpiry;
    final vetoes = _cachedVetoes(scope, subject, episode);
    final order = _orderFor(subject, episode);
    final ready = lines
        .where(_compatibleEdition(subject))
        .where(
          (line) =>
              line.episodeId == episode.id &&
              vetoes?.contains(line) != true &&
              NextEpisodeWarmupCache.isVerifiedReusable(line, minExpiry),
        );
    final ordered = _warmupShortlist(
      order != null && order.activeFor(ready)
          ? ready.where(order.isReady)
          : ready,
      preferredProviderId,
      animeOrder: order,
    );
    if (ordered.isEmpty) return;
    _episodeWarmupCache.write(
      _episodePrefetchKey(scope, subject, episode),
      episodeIdentity: episode.scopedKey(subjectKey: subject.identityKey),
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
    PlaybackScanProgress? progress,
    bool readCache = true,
    bool preferenceRetry = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (!_scope.isCurrent(scope) || cancellationToken?.isCancelled == true) {
      return const [];
    }
    final services = _services;
    final lookupKey = _backendPlaybackLookupKey(
      scope,
      services,
      subject,
      episode,
      expandAll: expandAll,
    );
    if (lookupKey == null) return const [];
    final network = _networkFor(subject);
    progress?.provisional = null;
    // A long poll waiting for a later revision must never delay a newcomer.
    // Concurrent retries can share one request, but never join an older
    // foreground lookup or the panel's in-progress long poll.
    final operationKey = preferenceRetry
        ? '$lookupKey#preference'
        : progress == null
        ? lookupKey
        : '$lookupKey#${progress.revision}:${progress.earlyProbe}';
    if (readCache &&
        !preferenceRetry &&
        !_backendLookups.containsKey(operationKey)) {
      final cached = _backendCache.read(lookupKey);
      if (cached != null) {
        return _cachedVetoes(scope, subject, episode)?.project(cached) ??
            cached;
      }
    }
    final rows = await _backendLookups.share(operationKey, cancellationToken, (
      job,
    ) async {
      final token = job.token;
      final scan = progress == null
          ? null
          : progress.earlyProbe
          ? PlaybackScanProgress.early(progress.revision)
          : PlaybackScanProgress(progress.revision);
      var lines = const <PlaybackLine>[];
      try {
        final repository = _backendRepository(services);
        if (repository != null) {
          final request =
              repository is ZelunaBackendPlaybackRepository && scan != null
              ? repository.linesForEpisodeMode(
                  subject,
                  episode,
                  expandAll: true,
                  progress: scan,
                  cancellationToken: token,
                )
              : repository.linesForEpisodeMode(
                  subject,
                  episode,
                  expandAll: expandAll,
                  cancellationToken: token,
                );
          lines =
              await token.waitFor(request, const Duration(seconds: 20)) ??
              const [];
        }
      } on TimeoutException {
        token.cancel();
      } catch (_) {
        // A failed backend must not hide results from the local rules.
      }
      lines = linesMatchingEpisode(lines, episode.id);
      if (network == _networkFor(subject) &&
          _scope.isCurrent(scope) &&
          !token.isCancelled) {
        _cacheBackendPlaybackLines(
          scope,
          subject,
          episode,
          lines,
          expandAll: expandAll,
          lookupKey: lookupKey,
        );
        lines = _cachedVetoes(scope, subject, episode)?.project(lines) ?? lines;
      }
      return (lines: List<PlaybackLine>.unmodifiable(lines), scan: scan);
    });
    if (rows == null ||
        cancellationToken?.isCancelled == true ||
        !_scope.isCurrent(scope)) {
      return const [];
    }
    final scan = rows.scan;
    if (progress != null && scan != null) {
      progress.revision = scan.revision;
      progress.pending = scan.pending;
      progress.provisional = scan.provisional;
    }
    return rows.lines;
  }

  static bool _mayHaveRuleProviders(RulePluginState state) =>
      state.enabledIds.isNotEmpty || state.customRules.isNotEmpty;

  // Timing out a verifier must release its slot, not cancel peer routes or
  // wait for an unresponsive request to acknowledge the cancellation.
  Future<PlaybackLine> _verifyWithinBudget(
    PlaybackLine line, {
    required RulePlaybackCancellationToken parent,
    RulePlaybackCancellationToken? request,
    required Duration budget,
    required bool enrichMetadata,
    String? sharedEpisode,
  }) async {
    final mediaBudget = parent.probeBudget;
    final epoch = mediaBudget?.generation;
    if (parent.isCancelled || mediaBudget?.disposed == true) return line;
    final child = request ?? parent.fork();
    _track(child, parent);
    try {
      Future<PlaybackLine> verify(RulePlaybackCancellationToken token) =>
          verifyPlaybackLine(
            line,
            enrichMetadata: enrichMetadata,
            cancellationToken: token,
          );
      if (sharedEpisode != null &&
          !enrichMetadata &&
          line.runtimeType == PlaybackLine &&
          !line.isLive &&
          !line.isChapterResolution &&
          line.hasRouteUrl) {
        // Only the exact backend row has the same format and evidence.
        // Snapshot its mutable headers too. Each subscriber keeps its own
        // deadline; share() stops the verifier when the last one leaves.
        final probe = _startupProbes.share(
          (sharedEpisode, line, playbackMediaRequestKey(line)),
          child,
          (job) => verify(job.token),
        );
        return await probe.timeout(budget) ?? line;
      }
      return await child.waitFor(verify(child), budget) ?? line;
    } catch (error) {
      if (parent.isCancelled || mediaBudget?.generation != epoch) return line;
      return _failedPlaybackProbe(line, timedOut: error is TimeoutException);
    } finally {
      child.cancel();
    }
  }

  Future<List<PlaybackLine>> _probeBackendClientCandidates(
    _PlaybackDiscoveryScope scope,
    List<PlaybackLine> lines, {
    required bool anime,
    required AnimeRouteOrder? animeOrder,
    required bool mixReadyMirrors,
    required String catalogKey,
    required String? sharedEpisode,
    String? preferredProviderId,
    required RulePlaybackCancellationToken cancellationToken,
  }) async {
    final threshold = _minExpiry;
    final reviewed = ReviewedRequests.view(lines, catalogKey);
    final eligible = reviewed.where(
      (line) => _canProbeAtStartup(line, threshold),
    );
    final ranker = LocalRouteRanker.instance;
    final ordered = _orderedProbes(eligible, animeOrder);
    final domestic = anime && ordered.any(ranker.isAnimationPrimary);
    final versioned =
        animeOrder != null &&
            (animeOrder.choice.hasPreference || animeOrder.choice.hasMemory) &&
            animeOrder.activeFor(ordered)
        ? animeOrder
        : null;
    final remembered =
        !domestic &&
        versioned == null &&
        preferredProviderId != null &&
        ordered.any(
          (line) =>
              line.providerId == preferredProviderId &&
              !ranker.avoidForAutoplay(line),
        );
    bool preferred(PlaybackLine line) => remembered
        ? line.providerId == preferredProviderId &&
              !ranker.avoidForAutoplay(line)
        : anime && ranker.isAnimationPrimary(line);

    // The first batch should still have a way out if every mirror is
    // unreachable from this device. Keep exact requests and their headers.
    const slots = 4;
    final primary = ordered.where(preferred).take(slots - 1).toList();
    // A stale response used to spend every slot rechecking old entries,
    // excluding the very HD mirrors that were already ready on the server.
    // Keep the first original, the independent exit and the same deadline.
    if (domestic && mixReadyMirrors) {
      final ready = reviewed.where(
        (line) =>
            ranker.canJoinAnimeStartup(line) &&
            NextEpisodeWarmupCache.isVerifiedReusable(line, threshold),
      );
      final requests = {playbackMediaRequestKey(primary.first)};
      var index = 1;
      for (final line in _orderedProbes(
        ready,
        animeOrder,
        prioritizeAll: true,
      )) {
        if (!requests.add(playbackMediaRequestKey(line))) continue;
        primary.insert(index++, line);
        if (index == slots - 1) break;
      }
      if (primary.length >= slots) primary.length = slots - 1;
    }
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
    final group = cancellationToken.fork();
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
          sharedEpisode: sharedEpisode,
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
            if (primary.isEmpty ||
                preferred(line) ||
                (versioned != null &&
                    versioned.choice.hasPreference &&
                    versioned.choice.matchesPreferred(line) &&
                    versioned.isReady(line))) {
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
    final endpoint = services.activeBackendUri;
    if (endpoint == null || !_usesBackendPlayback(subject)) return null;
    final episodeKey = _episodePrefetchKey(scope, subject, episode);
    final backendKey = jsonEncode([
      endpoint.toString(),
      services.backendService.name,
      services.allowInsecurePlaybackBackend,
      expandAll,
    ]);
    return '$episodeKey|$backendKey';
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
      '${_episodePrefetchKey(scope, subject, episode)}:${episodeCache ? 'next' : 'detail'}';

  int _networkFor(AnimeSubject subject) =>
      _networkEpoch != 0 && usesAnimePlaybackPolicy(subject)
      ? _networkEpoch
      : 0;

  RulePlaybackCancellationToken _lookupToken(
    AnimeSubject subject,
    RulePlaybackCancellationToken? caller,
  ) {
    final network = _networkFor(subject);
    return caller?.fork(networkEpoch: network) ??
        RulePlaybackCancellationToken(networkEpoch: network);
  }

  String _episodePrefetchKey(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode,
  ) {
    final animation = usesAnimePlaybackPolicy(subject);
    final key = jsonEncode([
      scope.accountId,
      scope.contextVersion,
      scope.epoch,
      if (animation) _networkEpoch,
      subject.title,
      ...playbackLookupContext(subject, episode),
    ]);
    return animation ? '$_animePrefix$key' : key;
  }

  static bool isPrefetchableSubject(AnimeSubject subject) {
    final source = subject.source.trim().toLowerCase();
    return source != 'direct' && source != 'offline';
  }

  // Spend the limited probe budget on usable alternatives before optional
  // timings. Give independent hosts a turn before checking more mirrors on a
  // single host. This only orders probes; request identities stay distinct.
  // Reorder existing slots only. Keep host diversity as the tie-break and
  // leave the independent exit, concurrency and deadlines with the caller.
  static List<PlaybackLine> _orderedProbes(
    Iterable<PlaybackLine> candidates,
    AnimeRouteOrder? order, {
    bool prioritizeAll = false,
    PlaybackLine? reserveFor,
  }) {
    final rows = LocalRouteRanker.instance.fallbacksLast(
      _prioritizeProbeHosts(candidates, prioritizeAll: prioritizeAll),
    );
    if (order == null) return rows;
    final hostPenalty = reserveFor != null && rows.length > 1
        ? _reserveHostPenalty(reserveFor, rows.first)
        : null;
    if (hostPenalty == null || !rows.any((line) => hostPenalty(line) == 0)) {
      return order.prioritizeForProbe(rows);
    }
    return order.prioritizeForProbe(rows, backupHostPenalty: hostPenalty);
  }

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
          AnimeRouteOrder.deliveryHost(line);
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
    final refreshThreshold = _minExpiry;
    return lines
        .where(
          (line) =>
              (line.hasRouteUrl || line.clientResolver != null) &&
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

  // One lifetime for account, caller and operation. Whichever finishes
  // first detaches the other two, even during synchronous cancellation.
  void _track(
    RulePlaybackCancellationToken token,
    RulePlaybackCancellationToken? caller, {
    String? episodeKey,
  }) {
    _activeLookupTokens[token] = episodeKey;
    final unlink = caller?.register(token.cancel);
    token.register(() {
      _activeLookupTokens.remove(token);
      unlink?.call();
    });
  }

  // All provider preferences publish to the same cache. Detach old
  // writers before cancellation callbacks can start a new lookup. A scheduled
  // warmup must not cancel a foreground viewer's independent lookup.
  void _retireEpisode(
    _PlaybackDiscoveryScope scope,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool prefetchOnly = false,
  }) {
    final id = _episodePrefetchKey(scope, subject, episode);
    final snapshots = {
      for (final full in [false, true])
        ?_backendPlaybackLookupKey(
          scope,
          _services,
          subject,
          episode,
          expandAll: full,
        ),
    };
    for (final key in snapshots) {
      _backendCache.remove(key);
    }
    _episodeWarmupCache.remove(id);
    final tokens = [
      if (!prefetchOnly)
        for (final entry in _activeLookupTokens.entries)
          if (entry.value == id) entry.key,
    ];
    final operations = [
      _prefetches.remove(
        _prefetchJobKey(scope, subject, episode, episodeCache: true),
      ),
      if (!prefetchOnly) ...[
        _prefetches.remove(_prefetchJobKey(scope, subject, episode)),
        for (final key in _quickLookups.keys.toList())
          if (key.startsWith('$id|')) _quickLookups.remove(key),
        for (final key in _backendLookups.keys.toList())
          if (snapshots.any((k) => key == k || key.startsWith('$k#')))
            _backendLookups.remove(key),
      ],
    ];
    for (final token in tokens) {
      token.cancel();
    }
    for (final job in operations.nonNulls) {
      job.cancel();
    }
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
    final tokens = _activeLookupTokens.keys.toList();
    final operations = [
      ..._prefetches.values,
      ..._quickLookups.values,
      ..._backendLookups.values,
      ..._startupProbes.values,
    ];
    _prefetches.clear();
    _quickLookups.clear();
    _activeLookupTokens.clear();
    _backendLookups.clear();
    _startupProbes.clear();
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

typedef _BackendRows = ({List<PlaybackLine> lines, PlaybackScanProgress? scan});
typedef _QuickRows = ({
  List<PlaybackLine> lines,
  List<PlaybackLine> probes,
  RuleStartupProgress? rules,
});
typedef _LookupSubscriber = ({
  void Function()? unlink,
  RulePlaybackCancellationToken? owner,
});

/// Each waiter has its own completion. Detach the last waiter synchronously,
/// before a cancellation callback can subscribe to the same key again.
final class _Lookup<T> {
  _Lookup(this.token);

  final RulePlaybackCancellationToken token;
  final waiters = <Completer<T?>, _LookupSubscriber>{};
  // Only a quick lookup owns a race shared between detail and Play.
  _LookupRace? race;

  RulePlaybackCancellationToken? get soleCaller =>
      waiters.length == 1 ? waiters.values.single.owner : null;

  void finish({T? value, Object? error, StackTrace? stack}) {
    for (final client in waiters.values) {
      client.unlink?.call();
    }
    for (final result in waiters.keys) {
      if (error == null) {
        result.complete(value);
      } else {
        result.completeError(error, stack);
      }
    }
    waiters.clear();
  }

  void cancel() {
    token.cancel();
    for (final client in waiters.values.toList()) {
      client.owner?.cancel();
    }
    finish();
  }
}

extension _ShareLookup<K, T> on Map<K, _Lookup<T>> {
  Future<T?> share(
    K key,
    RulePlaybackCancellationToken? caller,
    Future<T> Function(_Lookup<T>) load, {
    bool cancelCallerOnRetirement = false,
  }) {
    if (caller?.isCancelled == true) return Future.value();
    final job = this[key] ??= _Lookup<T>(
      caller?.fork() ?? RulePlaybackCancellationToken(),
    );
    final first = job.waiters.isEmpty;
    // The first quick snapshot can be ready before the full scan starts.
    // An extra delivery microtask would allow that scan to overtake it.
    final result = Completer<T?>.sync();
    final unlink = caller?.register(() {
      if (job.waiters.remove(result) == null) return;
      if (job.waiters.isEmpty && identical(this[key], job)) {
        remove(key);
        job.cancel();
      }
      result.complete();
    });
    job.waiters[result] = (
      unlink: unlink,
      owner: cancelCallerOnRetirement ? caller : null,
    );

    Future<void> run() async {
      T? value;
      Object? error;
      StackTrace? stack;
      try {
        value = await load(job);
      } catch (e, trace) {
        error = e;
        stack = trace;
      }
      // A detached job is being retired by its owner. It must still notify
      // that generation's callers even when cancellation resolves load().
      if (!identical(this[key], job)) return;
      remove(key);
      job.finish(value: value, error: error, stack: stack);
    }

    // Register before invoking user code. A repository may immediately start
    // the same lookup, cancel a caller, or replace the active account.
    if (first) unawaited(run());
    return result.future;
  }
}

typedef _PlaybackDiscoveryScope = AccountScope<PlaybackDiscoveryController>;
