import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/subject_content_type.dart';
import '../playback/live_action_routes.dart';
import '../playback/local_route_ranker.dart';
import '../playback/playback_request_identity.dart';
import '../playback/verified_vod_manifests.dart';
import '../rules/rule_models.dart';
import '../rules/rule_playback_resolver.dart';
import '../rules/rule_plugin_repository.dart';

const _maxRulesPerQuickLookup = 12;
const _maxRulesPerGroupPerLookup = 6;
const _maxRulesPerExpandedLookup = 24;
const _maxWebViewRulesPerExpandedLookup = 3;
const _maxVerificationUnmatchedRevisitRules = 16;
const _quickLookupConcurrency = 4;
const _expandedLookupConcurrency = 6;
const _progressiveVerificationConcurrency = 4;
const _expandedRuleTimeout = Duration(seconds: 14);
// A useful Animeko rule often needs one detail request plus one play-page
// request. The old 4.5/4.8 second edge repeatedly cancelled a nearly-finished
// rule and made the progressive scan start the same work again from scratch.
const _quickLookupTotalBudget = Duration(milliseconds: 7000);
const _defaultProgressiveDiscoveryRuleTimeout = Duration(seconds: 10);
const _defaultProgressiveDiscoveryTimeSlice = Duration(seconds: 16);
const _defaultProgressiveVerificationTimeSlice = Duration(seconds: 24);
const _availableRuleCacheTtl = Duration(minutes: 3);
const _unavailableRuleCacheTtl = Duration(seconds: 20);
const _ruleHealthTtl = Duration(days: 2);
const _maxCachedRuleLookups = 256;
const _maxRuleHealthEntries = 256;
const _ruleHealthSettingsKey = 'playback.ruleHealth';

enum PlaybackLineLookupPhase { discovery, verification, complete }

/// Discard foreign rows before a cache, verifier or shortlist can use them.
List<PlaybackLine> linesMatchingEpisode(
  List<PlaybackLine> lines,
  int episodeId,
) => lines.every((line) => line.episodeId == episodeId)
    ? lines
    : List.unmodifiable(lines.where((line) => line.episodeId == episodeId));

/// Only the rule producer knows its authorized candidate pool. A completed
/// attempt (including a miss or timeout) counts once, even after verification.
final class PlaybackRuleCoverage {
  PlaybackRuleCoverage._(this._scope, Set<String> checked, this.remaining)
    : _checked = Set.unmodifiable(checked);

  final Object _scope;
  final Set<String> _checked;
  int get checked => _checked.length;
  final int remaining;
}

class PlaybackLineLookupUpdate {
  const PlaybackLineLookupUpdate({
    required this.lines,
    required this.completedRules,
    required this.totalRules,
    required this.phase,
    this.timedOut = false,
    this.resolvedProviderId,
    this.ruleCoverage,
    this.withdrawn = const [],
    this.panelChecks = const {},
  });

  final List<PlaybackLine> lines;
  final int completedRules;
  final int totalRules;
  final PlaybackLineLookupPhase phase;
  final bool timedOut;
  final String? resolvedProviderId;
  final PlaybackRuleCoverage? ruleCoverage;
  final List<PlaybackLine> withdrawn;

  /// Public anime requests outside the discovery cap, keyed by episode,
  /// headers and transport policy. Empty unless the producer releases them.
  final Set<PlaybackRequestKey> panelChecks;

  bool get isComplete => phase == PlaybackLineLookupPhase.complete;
}

abstract class PlaybackSourceRepository {
  const PlaybackSourceRepository();

  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    return linesForEpisodeMode(
      subject,
      episode,
      cancellationToken: cancellationToken,
    );
  }

  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  });

  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async* {
    final lines = await linesForEpisodeMode(
      subject,
      episode,
      expandAll: true,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken?.isCancelled ?? false) return;
    yield PlaybackLineLookupUpdate(
      lines: lines,
      completedRules: 1,
      totalRules: 1,
      phase: PlaybackLineLookupPhase.complete,
    );
  }
}

/// Optional capability for sources that can put a remembered provider first
/// without changing the existing source-repository contract.
abstract interface class PreferredPlaybackSourceRepository {
  Future<List<PlaybackLine>> linesForEpisodeWithPreferredProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String preferredProviderId,
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  });
}

/// Optional capability used by background warmup to resolve the remembered
/// provider independently from a bounded, verified fallback lookup.
abstract interface class ProviderAwarePlaybackSourceRepository {
  bool canResolveProvider(AnimeSubject subject, {required String providerId});

  Future<List<PlaybackLine>> verifiedLinesForProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String providerId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  });

  Future<List<PlaybackLine>> verifiedFallbackLinesExcludingProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String excludedProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  });
}

class EmptyPlaybackSourceRepository extends PlaybackSourceRepository {
  const EmptyPlaybackSourceRepository();

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    return [
      PlaybackLine(
        id: 'placeholder:${subject.id}:${episode.id}',
        episodeId: episode.id,
        providerId: 'custom',
        providerName: '暂无来源',
        title: '${subject.title} - 第${episode.number}集',
        quality: '暂无',
        format: '视频',
        available: false,
        message: '暂时没有可用的播放地址。',
      ),
    ];
  }
}

/// Whether [rule] represents a bulk MacCMS / TVBox resource collection site
/// (e.g. iKun资源, 量子资源, 360资源, 极速资源) whose anime streams frequently carry
/// burned-in subtitle ads and should only be used as lower-priority fallback
/// when dedicated anime sites are insufficient.
@visibleForTesting
bool isAnimeResourceCollectionRule(RulePlugin rule) {
  bool collection(String text) {
    final id = text.toLowerCase();
    return id.contains('maccms') ||
        id.contains('tvbox') ||
        id.contains('lunatv');
  }

  return const {
        'tvbox',
        'maccms',
        'vod-json',
      }.contains(rule.engine.trim().toLowerCase()) ||
      collection(rule.id) ||
      collection(rule.groupId) ||
      rule.effectiveManifest.sourceRepository.toLowerCase().contains(
        'lunatv-config',
      ) ||
      rule.name.contains('资源');
}

/// Inputs that change episode matching or verification. Callers add the
/// translated title for exact requests. A previous success may survive
/// title enrichment, but never a change of season, origin or runtime.
List<Object?> playbackLookupContext(
  AnimeSubject subject,
  AnimeEpisode episode,
) {
  final type = subjectContentTypeOf(subject);
  return [
    subject.identityKey,
    subject.source,
    subject.id,
    subject.originalTitle,
    if (subject.originalTitle.trim().isEmpty) subject.title,
    seasonNumberInLabel(
      subject.title,
      animeTitle: type == SubjectContentType.anime,
    ),
    if (type == SubjectContentType.anime)
      animeBroadcastPart(subject.title)?.part,
    type.name,
    if (type == SubjectContentType.movie) usesAnimationSources(subject),
    // A detail page can confirm a final episode count missing on a card.
    if (type == SubjectContentType.series) hasFinishedSeriesCount(subject),
    subject.date,
    subject.region,
    subject.totalEpisodes,
    episode.stableKey,
    episode.subjectId,
    episode.id,
    episode.number,
    episode.seasonNumber,
    episode.seasonEpisodeNumber,
    episode.title,
    episode.duration,
  ];
}

typedef _RuleScore = ({
  int penalty,
  int feedOrder,
  int health,
  int latency,
  bool cooling,
  bool resource,
});

typedef _RuleLookupScope = ({
  Object resolver,
  String namespace,
  String config,
  String media,
  String? probeScope,
});
typedef _RuleLookupKey = ({
  _RuleLookupScope scope,
  String? title,
  bool verified,
});

/// Scoped to a single interactive attempt. No URL or in-flight work survives
/// the quick deadline. Only full per-provider timeouts count as stalls.
final class RuleStartupProgress {
  final _stalled = <String>{};
}

class RulePlaybackSourceRepository extends PlaybackSourceRepository
    implements
        PreferredPlaybackSourceRepository,
        ProviderAwarePlaybackSourceRepository {
  static const expandedLookupBudget = Duration(seconds: 24);

  RulePlaybackSourceRepository({
    required RulePluginRepository repository,
    required RulePluginState ruleState,
    RulePlaybackResolver? resolver,
    Duration quickLookupBudget = _quickLookupTotalBudget,
    Duration progressiveDiscoveryTimeSlice =
        _defaultProgressiveDiscoveryTimeSlice,
    Duration progressiveVerificationTimeSlice =
        _defaultProgressiveVerificationTimeSlice,
    Duration progressiveDiscoveryRuleTimeout =
        _defaultProgressiveDiscoveryRuleTimeout,
    Duration progressiveVerificationRuleTimeout = _expandedRuleTimeout,
    String cacheNamespace = 'shared',
    Box<dynamic>? settings,
  }) : assert(progressiveDiscoveryTimeSlice > Duration.zero),
       assert(progressiveVerificationTimeSlice > Duration.zero),
       assert(progressiveDiscoveryRuleTimeout > Duration.zero),
       assert(progressiveVerificationRuleTimeout > Duration.zero),
       _repository = repository,
       _ruleState = ruleState,
       _resolver = resolver ?? _sharedResolver,
       _quickLookupBudget = quickLookupBudget,
       _progressiveDiscoveryTimeSlice = progressiveDiscoveryTimeSlice,
       _progressiveVerificationTimeSlice = progressiveVerificationTimeSlice,
       _progressiveDiscoveryRuleTimeout = progressiveDiscoveryRuleTimeout,
       _progressiveVerificationRuleTimeout = progressiveVerificationRuleTimeout,
       _cacheNamespace = cacheNamespace {
    if (settings != null) loadRuleHealthFromSettings(settings);
  }

  final RulePluginRepository _repository;
  final RulePluginState _ruleState;
  final RulePlaybackResolver _resolver;
  final Duration _quickLookupBudget;
  final Duration _progressiveDiscoveryTimeSlice;
  final Duration _progressiveVerificationTimeSlice;
  final Duration _progressiveDiscoveryRuleTimeout;
  final Duration _progressiveVerificationRuleTimeout;
  final String _cacheNamespace;

  static final RulePlaybackResolver _sharedResolver = RulePlaybackResolver();
  static final _resolverKeys = Expando<Object>();
  static final _ruleLookupCache = <_RuleLookupKey, _CachedRuleLookup>{};
  static final _inFlightRuleLookups = <_RuleLookupKey, _RuleFlight>{};
  static final LinkedHashMap<String, _RuleHealth> _ruleHealth =
      LinkedHashMap<String, _RuleHealth>();
  static Box<dynamic>? _ruleHealthSettings;
  final _preparedForceRefreshOperations = Expando<String>();

  static void clearRuntimeCaches() {
    _ruleLookupCache.clear();
    _inFlightRuleLookups.clear();
    // The durable Hive snapshot is kept. A newly created repository reloads it
    // while tests and account switches get a clean in-memory cache.
    _ruleHealth.clear();
  }

  /// Restores bounded, anonymous rule health from the existing Hive settings
  /// box. No playback URL, header or credential is persisted.
  void loadRuleHealthFromSettings(Box<dynamic> settings) {
    if (!settings.isOpen) return;
    _ruleHealthSettings = settings;
    // Reloading the same box must be idempotent. Clear the in-memory view so
    // removed or malformed persisted entries cannot survive a later refresh.
    _ruleHealth.clear();
    final saved = settings.get(_ruleHealthSettingsKey);
    if (saved is! Map) return;
    final latestAllowed = DateTime.now().add(const Duration(days: 1));
    for (final entry in saved.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! Map) continue;
      final failures = (_nonNegativeInt(value['consecutiveFailures']) ?? 0)
          .clamp(0, 255)
          .toInt();
      DateTime? validDate(Object? raw) {
        final date = _dateFromMs(raw);
        return date == null || date.isAfter(latestAllowed) ? null : date;
      }

      final successAt = validDate(value['lastSuccessAtMs']);
      final failureAt = validDate(value['lastFailureAtMs']);
      final rawLatency = _nonNegativeInt(value['emaLatencyMs']);
      final latencyMs = rawLatency != null && rawLatency >= 10
          ? rawLatency.clamp(10, 30000).toInt()
          : null;
      if (successAt == null && failureAt == null && failures == 0) continue;
      _ruleHealth[key] = _RuleHealth(
        lastSuccessAt: successAt,
        lastFailureAt: failureAt,
        latency: latencyMs == null ? null : Duration(milliseconds: latencyMs),
        consecutiveFailures: failures,
      );
    }
    while (_ruleHealth.length > _maxRuleHealthEntries) {
      _ruleHealth.remove(_ruleHealth.keys.first);
    }
  }

  static int? _nonNegativeInt(Object? value) {
    final parsed = value is num ? value.toInt() : int.tryParse('$value');
    return parsed == null || parsed < 0 ? null : parsed;
  }

  static DateTime? _dateFromMs(Object? value) {
    final parsed = _nonNegativeInt(value);
    return parsed == null || parsed == 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(parsed);
  }

  void _persistRuleHealth() {
    final settings = _ruleHealthSettings;
    if (settings == null || !settings.isOpen) return;
    final now = DateTime.now();
    _ruleHealth.removeWhere((_, health) {
      final latest = health.lastFailureAt ?? health.lastSuccessAt;
      return latest != null && now.difference(latest) > _ruleHealthTtl;
    });
    final encoded = <String, Map<String, Object?>>{};
    for (final entry in _ruleHealth.entries) {
      final health = entry.value;
      encoded[entry.key] = {
        'consecutiveFailures': health.consecutiveFailures,
        'lastSuccessAtMs': health.lastSuccessAt?.millisecondsSinceEpoch,
        'lastFailureAtMs': health.lastFailureAt?.millisecondsSinceEpoch,
        'emaLatencyMs': health.latency?.inMilliseconds,
      };
    }
    unawaited(settings.put(_ruleHealthSettingsKey, encoded).onError((_, _) {}));
  }

  @override
  bool canResolveProvider(AnimeSubject subject, {required String providerId}) {
    final provider = providerId.trim();
    if (provider.isEmpty) return false;
    final type = _contentTypeFor(subject);
    return _rulesForSubject(subject, type).any((rule) => rule.id == provider);
  }

  List<RulePlugin> _rulesForSubject(
    AnimeSubject subject,
    RuleContentType type,
  ) {
    final rules = _repository.playbackRulesFor(_ruleState, type);
    if (usesLiveActionRoutes(subject) ||
        !rules.any((rule) => rule.liveActionOnly)) {
      return rules;
    }
    return rules.where((rule) => !rule.liveActionOnly).toList(growable: false);
  }

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    bool forceRefresh = false,
    RuleStartupProgress? startup,
    RulePlaybackCancellationToken? cancellationToken,
  }) => linesForEpisodeWithPreferredProvider(
    subject,
    episode,
    preferredProviderId: '',
    expandAll: expandAll,
    forceRefresh: forceRefresh,
    startup: startup,
    cancellationToken: cancellationToken,
  );

  @override
  Future<List<PlaybackLine>> linesForEpisodeWithPreferredProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String preferredProviderId,
    bool expandAll = false,
    bool forceRefresh = false,
    RuleStartupProgress? startup,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancelled ?? false) return const [];
    final type = _contentTypeFor(subject);
    final rules = _selectLookupRules(
      subject,
      _rulesForSubject(subject, type),
      expandAll: expandAll,
      preferredProviderId: preferredProviderId,
      contentType: type,
      forceRefresh: forceRefresh,
    );
    if (rules.isEmpty) {
      return const EmptyPlaybackSourceRepository().linesForEpisode(
        subject,
        episode,
        cancellationToken: cancellationToken,
      );
    }
    return _resolveRules(
      rules,
      subject,
      episode,
      expandAll: expandAll,
      startup: startup,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
  }

  @override
  Future<List<PlaybackLine>> verifiedLinesForProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String providerId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => _verifiedRules(
    subject,
    episode,
    providerId.trim(),
    fallback: false,
    forceRefresh: forceRefresh,
    cancellationToken: cancellationToken,
  );

  @override
  Future<List<PlaybackLine>> verifiedFallbackLinesExcludingProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String excludedProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => _verifiedRules(
    subject,
    episode,
    excludedProviderId.trim(),
    fallback: true,
    forceRefresh: forceRefresh,
    cancellationToken: cancellationToken,
  );

  Future<List<PlaybackLine>> _verifiedRules(
    AnimeSubject subject,
    AnimeEpisode episode,
    String provider, {
    required bool fallback,
    required bool forceRefresh,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancelled == true ||
        (!fallback && provider.isEmpty)) {
      return const [];
    }
    final type = _contentTypeFor(subject);
    final enabled = _rulesForSubject(subject, type);
    bool matches(String id) =>
        fallback ? provider.isEmpty || id != provider : id == provider;
    final requested = enabled.where((r) => matches(r.id)).toList();
    // A cooling preferred provider should yield to a healthy sibling.
    if (!fallback &&
        !forceRefresh &&
        requested.any(_isCooling) &&
        enabled.any((r) => r.id != provider && !_isCooling(r))) {
      return const [];
    }
    final rules = _selectLookupRules(
      subject,
      requested,
      expandAll: false,
      contentType: type,
      forceRefresh: forceRefresh,
    );
    if (rules.isEmpty) return const [];

    // Stop the race only on a route the caller can actually consume.
    bool usable(PlaybackLine line) =>
        line.episodeId == episode.id &&
        matches(line.providerId) &&
        _isVerifiedPlayableLine(line);
    final lines = await _resolveRules(
      rules,
      subject,
      episode,
      usable: usable,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken?.isCancelled == true) return const [];
    final eligible = lines.where(usable);
    return List<PlaybackLine>.unmodifiable(
      fallback ? eligible.take(1) : eligible,
    );
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
    RuleStartupProgress? startup,
    Object? inventoryScope,
    PlaybackRuleCoverage? continueFrom,
  }) {
    // A producer owns its child cancellation. StreamController invokes onCancel
    // even after normal close: using the caller's token there would cancel the
    // parallel backend producer and prevent the page's final scan update.
    final sessionToken =
        cancellationToken?.fork() ?? RulePlaybackCancellationToken();
    void Function()? unlinkSession;
    late final StreamController<PlaybackLineLookupUpdate> controller;
    var started = false;

    Future<void> run() async {
      try {
        if (sessionToken.isCancelled) return;
        final scope = (
          inventoryScope ?? this,
          _cacheNamespace,
          jsonEncode(playbackLookupContext(subject, episode)),
        );
        if (continueFrom != null &&
            (continueFrom._scope != scope || continueFrom.remaining <= 0)) {
          return;
        }
        final type = _contentTypeFor(subject);
        final enabledRules = _rulesForSubject(subject, type);
        final scores = _scoresFor(subject, enabledRules, type);
        final eligible = _selectLookupRules(
          subject,
          enabledRules,
          expandAll: true,
          contentType: type,
          scores: scores,
        );
        final checked = continueFrom?._checked ?? const <String>{};
        final remaining = eligible
            .where((r) => !checked.contains(r.id))
            .toList();
        final allRules = _boundProgressiveLookupRules(
          remaining,
          continuing: continueFrom != null,
          contentType: type,
          scores: scores,
        );
        if (allRules.isEmpty) {
          if (!sessionToken.isCancelled && !controller.isClosed) {
            controller.add(
              const PlaybackLineLookupUpdate(
                lines: <PlaybackLine>[],
                completedRules: 0,
                totalRules: 0,
                phase: PlaybackLineLookupPhase.complete,
              ),
            );
          }
          return;
        }

        final quickRules = _selectLookupRules(
          subject,
          enabledRules,
          scores: scores,
          expandAll: false,
          contentType: type,
        );
        final allowedRuleIds = allRules.map((rule) => rule.id).toSet();
        final prioritizedQuickRules = quickRules
            .where((rule) => allowedRuleIds.contains(rule.id))
            .toList(growable: false);
        final quickRuleIds = prioritizedQuickRules
            .map((rule) => rule.id)
            .toSet();
        final orderedRules = <RulePlugin>[
          ...prioritizedQuickRules,
          ...allRules.where((rule) => !quickRuleIds.contains(rule.id)),
        ];
        if (startup != null && type == RuleContentType.series) {
          _balanceStalledRetries(
            orderedRules,
            prioritizedQuickRules.length,
            scores,
            startup,
          );
        }
        final inventory = <Object, PlaybackLine>{};

        final timedOut = await _scanProgressively(
          controller: controller,
          sessionToken: sessionToken,
          rules: orderedRules,
          subject: subject,
          episode: episode,
          inventory: inventory,
        );
        if (sessionToken.isCancelled || controller.isClosed) return;
        controller.add(
          PlaybackLineLookupUpdate(
            lines: List<PlaybackLine>.unmodifiable(inventory.values),
            completedRules: orderedRules.length,
            totalRules: orderedRules.length,
            phase: PlaybackLineLookupPhase.complete,
            timedOut: timedOut,
            ruleCoverage: PlaybackRuleCoverage._(
              scope,
              {...checked, ...allowedRuleIds},
              remaining
                  .map((rule) => rule.id)
                  .toSet()
                  .difference(allowedRuleIds)
                  .length,
            ),
          ),
        );
      } catch (error, stackTrace) {
        if (!sessionToken.isCancelled && !controller.isClosed) {
          controller.addError(error, stackTrace);
        }
      } finally {
        unlinkSession?.call();
        if (!controller.isClosed) await controller.close();
      }
    }

    controller = StreamController<PlaybackLineLookupUpdate>(
      onListen: () {
        if (started) return;
        started = true;
        unlinkSession = cancellationToken?.register(sessionToken.cancel);
        unawaited(run());
      },
      onCancel: () {
        unlinkSession?.call();
        sessionToken.cancel();
      },
    );
    return controller.stream;
  }

  // Keep the two highest-ranked retries. After at least three first-wave
  // timeouts, lend one slot to an independent part of the same bounded
  // inventory. The displaced source still receives its full second attempt.
  void _balanceStalledRetries(
    List<RulePlugin> rules,
    int quickCount,
    Map<RulePlugin, _RuleScore> scores,
    RuleStartupProgress startup,
  ) {
    if (startup._stalled.length < 3 ||
        quickCount < _maxRulesPerQuickLookup ||
        rules.length <= quickCount ||
        rules.any((rule) => !rule.managedInternal)) {
      return;
    }
    final stalled = rules
        .take(_quickLookupConcurrency)
        .where((rule) => startup._stalled.contains(_ruleHealthKey(rule)))
        .toList();
    if (stalled.length < 3) return;
    final retry = stalled.last;
    // A contiguous prefix can contain many similar feeds. Sample the
    // midpoint of the untried tail, never a riskier or cooling source.
    final sample = rules[(quickCount + rules.length) ~/ 2];
    final score = scores[sample]!;
    if (sample.engine != 'tvbox-json-api' ||
        _ruleContainsPrivateCredentials(sample) ||
        score.cooling ||
        sample.qualityScore < retry.qualityScore ||
        score.health > scores[retry]!.health ||
        score.penalty > scores[retry]!.penalty) {
      return;
    }
    rules.remove(sample);
    rules[rules.indexOf(retry)] = sample;
    rules.insert(quickCount, retry);
  }

  // Share the existing six slots. A candidate can be verified as soon as
  // its own discovery finishes, even if other sources are still searching.
  Future<bool> _scanProgressively({
    required StreamController<PlaybackLineLookupUpdate> controller,
    required RulePlaybackCancellationToken sessionToken,
    required List<RulePlugin> rules,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required Map<Object, PlaybackLine> inventory,
  }) async {
    final pending = <int, Future<_RuleResolution>>{};
    final verifying = <int>{};
    final candidates = Queue<int>();
    final revisits = Queue<int>();
    final revisitUnmatched =
        rules.length <= _maxVerificationUnmatchedRevisitRules;
    // A verification retry can clear an earlier failure, but must not count
    // the same failed attempt twice toward the provider cooldown.
    final failedDiscovery = <int>{};
    final slice = Stopwatch()..start();
    var nextRule = 0;
    var discovered = 0;
    var verified = 0;
    var timedOut = false;

    void fillSlots() {
      while (!sessionToken.isCancelled &&
          pending.length < _expandedLookupConcurrency) {
        // Retain discovery capacity for slower providers. Do not spend slots
        // on a second pass over misses while new candidates can still arrive.
        final searching = nextRule < rules.length;
        final limit = searching ? 2 : _progressiveVerificationConcurrency;
        final canVerify = verifying.length < limit;
        final int index;
        if (canVerify && candidates.isNotEmpty) {
          index = candidates.removeFirst();
          verifying.add(index);
        } else if (searching) {
          index = nextRule++;
        } else if (canVerify &&
            discovered == rules.length &&
            revisits.isNotEmpty) {
          index = revisits.removeFirst();
          verifying.add(index);
        } else {
          break;
        }
        final verify = verifying.contains(index);
        pending[index] = _resolveBoundedRule(
          index,
          rules[index],
          subject,
          episode,
          verifyPlayable: verify,
          countFailure: !failedDiscovery.contains(index),
          reportTimeout: true,
          timeout: verify
              ? _progressiveVerificationRuleTimeout
              : _progressiveDiscoveryRuleTimeout,
          cancellationToken: sessionToken,
        );
      }
    }

    fillSlots();
    while (pending.isNotEmpty && !sessionToken.isCancelled) {
      final timeSlice = discovered < rules.length
          ? _progressiveDiscoveryTimeSlice
          : _progressiveVerificationTimeSlice;
      // Source deadlines and parent cancellation already settle each
      // pending future. Yield between snapshots, never reattach a race to
      // the same unfinished requests every time a scheduling slice ends.
      if (slice.elapsed >= timeSlice) {
        slice.reset();
        await Future<void>.delayed(Duration.zero);
        if (sessionToken.isCancelled || controller.isClosed) break;
      }
      final resolution = await Future.any(pending.values);
      if (sessionToken.isCancelled || controller.isClosed) break;
      final index = resolution.index;
      pending.remove(index);
      final isVerification = verifying.remove(index);
      final rule = rules[index];
      timedOut |= resolution.timedOut;
      if (!resolution.timedOut) {
        inventory.removeWhere((_, line) => line.providerId == rule.id);
      }
      for (final line in resolution.lines) {
        // A provider may use one displayed ID for multiple request headers.
        final key = playbackRouteKey(line);
        if (line.available || inventory[key]?.available != true) {
          inventory[key] = line;
        }
      }
      if (isVerification) {
        verified++;
      } else {
        discovered++;
        final hasCandidate = resolution.lines.any(
          (line) =>
              line.available ||
              (line.url?.trim().isNotEmpty ?? false) ||
              line.requiresClientProbe ||
              _deferredSeriesCut(line),
        );
        final missing = _catalogueMiss(resolution.lines);
        if (!missing &&
            !resolution.timedOut &&
            !resolution.lines.any((line) => line.available)) {
          failedDiscovery.add(index);
        }
        if (hasCandidate) {
          candidates.add(index);
        } else if (revisitUnmatched && !missing) {
          revisits.add(index);
        }
      }
      final verifyingOnly = isVerification && discovered == rules.length;
      controller.add(
        PlaybackLineLookupUpdate(
          lines: List<PlaybackLine>.unmodifiable(inventory.values),
          completedRules: verifyingOnly ? verified : discovered,
          totalRules: verifyingOnly
              ? verified +
                    verifying.length +
                    candidates.length +
                    revisits.length
              : rules.length,
          phase: isVerification
              ? PlaybackLineLookupPhase.verification
              : PlaybackLineLookupPhase.discovery,
          timedOut: resolution.timedOut,
          resolvedProviderId: rule.id,
        ),
      );
      // Allow a listener that switches episodes on this snapshot to cancel
      // before starting more network work.
      if (!isVerification && candidates.isNotEmpty) {
        await Future<void>.delayed(Duration.zero);
      } else {
        // Publish a miss or a verification before refilling its slot.
        // The stream listener can cancel without waiting for an event timer.
        await Future<void>.value();
      }
      fillSlots();
    }
    slice.stop();
    return timedOut;
  }

  Future<_RuleResolution> _resolveBoundedRule(
    int index,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
    required Duration timeout,
    required RulePlaybackCancellationToken cancellationToken,
    bool reportTimeout = false,
    bool countFailure = true,
  }) async {
    final token = cancellationToken.fork();
    final unlink = cancellationToken.register(token.cancel);
    try {
      final lines = await token.waitFor(
        _resolveRuleCached(
          rule,
          subject,
          episode,
          verifyPlayable: verifyPlayable,
          countFailure: countFailure,
          cancellationToken: token,
        ),
        timeout,
      );
      return _RuleResolution(index, lines ?? const []);
    } on TimeoutException {
      return _RuleResolution(index, [
        if (reportTimeout)
          _timedOutPlaybackLine(
            rule: rule,
            subject: subject,
            episode: episode,
            verifyPlayable: verifyPlayable,
          ),
      ], timedOut: true);
    } finally {
      unlink();
      token.cancel();
    }
  }

  // One cancellable deadline covers all waves. An individual source can
  // leave earlier without claiming a sibling's slot or resetting the clock.
  Future<List<PlaybackLine>> _resolveRules(
    List<RulePlugin> rules,
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    bool Function(PlaybackLine)? usable,
    RuleStartupProgress? startup,
    required bool forceRefresh,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final budget = expandAll ? expandedLookupBudget : _quickLookupBudget;
    if (budget <= Duration.zero || cancellationToken?.isCancelled == true) {
      return const [];
    }
    if (forceRefresh) {
      _prepareForceRefresh(subject, episode, cancellationToken);
    } else if (startup != null && !expandAll) {
      final hit = _verifiedPeerHit(
        rules,
        subject,
        episode,
        cancellationToken?.probeCacheScope,
      );
      if (hit != null) return hit;
    }
    final concurrency = expandAll
        ? _expandedLookupConcurrency
        : _quickLookupConcurrency;
    final ranker = LocalRouteRanker.instance;
    final token = cancellationToken?.fork() ?? RulePlaybackCancellationToken();
    final unlink = cancellationToken?.register(token.cancel);
    final deadline = Timer(budget, token.cancel);
    Timer? alternative;
    final results = List<List<PlaybackLine>?>.filled(rules.length, null);
    var next = 0;

    Future<void> worker() async {
      while (!token.isCancelled && next < rules.length) {
        final index = next++;
        final result = await _resolveBoundedRule(
          index,
          rules[index],
          subject,
          episode,
          // Quick lookups still probe media, but skip metadata enrichment.
          verifyPlayable: expandAll,
          timeout: expandAll
              ? _expandedRuleTimeout
              : RulePlaybackResolver.quickRuleTimeout,
          cancellationToken: token,
        );
        if (token.isCancelled) return;
        results[index] = result.lines;
        if (expandAll) continue;
        if (startup != null &&
            result.timedOut &&
            index < _quickLookupConcurrency) {
          final rule = rules[index];
          if (rule.managedInternal &&
              rule.engine == 'tvbox-json-api' &&
              !_ruleContainsPrivateCredentials(rule)) {
            startup._stalled.add(_ruleHealthKey(rule));
          }
        }
        final ready = result.lines.where(usable ?? (line) => line.available);
        if (ready.any((line) => !ranker.avoidForAutoplay(line))) {
          token.cancel();
        } else if (ready.any((line) => !ranker.isLastResort(line))) {
          // A last-resort mirror must never shorten the original budget.
          alternative ??= Timer(LocalRouteRanker.alternativeWait, token.cancel);
        }
        // A sibling already completing in this turn may have won. Let it
        // cancel the race before starting another provider on a miss.
        if (!token.isCancelled && next < rules.length) {
          await Future<void>.value();
        }
      }
    }

    try {
      await Future.wait([
        for (var i = 0; i < concurrency && i < rules.length; i++) worker(),
      ]);
    } finally {
      deadline.cancel();
      alternative?.cancel();
      token.cancel();
      unlink?.call();
    }
    if (cancellationToken?.isCancelled == true) return const [];
    final ordered = [for (final lines in results) ...?lines];
    return expandAll ? ordered : ranker.fallbacksLast(ordered);
  }

  _RuleLookupScope _cacheScope(
    RulePlugin rule,
    String media,
    String? probeScope,
  ) => (
    resolver: _resolverKeys[_resolver] ??= Object(),
    namespace: _cacheNamespace,
    config: _ruleConfigDigest(rule),
    media: media,
    probeScope: probeScope,
  );

  // A verified peer already in the quick shortlist needs no network slot.
  // Never skip past another subscription, policy, priority or quality tier.
  List<PlaybackLine>? _verifiedPeerHit(
    List<RulePlugin> rules,
    AnimeSubject subject,
    AnimeEpisode episode,
    String? probeScope,
  ) {
    if (rules.length <= _quickLookupConcurrency ||
        _ruleLookupCache.isEmpty ||
        _contentTypeFor(subject) != RuleContentType.series) {
      return null;
    }
    final media = jsonEncode(playbackLookupContext(subject, episode));
    if (!_ruleLookupCache.keys.any(
      (k) => k.title == null && !k.verified && k.scope.media == media,
    )) {
      return null;
    }
    final first = rules.first;
    final liveAction = usesLiveActionRoutes(subject);
    final minimum = DateTime.now().add(const Duration(minutes: 1));
    for (final rule in rules) {
      if (!rule.managedInternal ||
          !rule.quickSearch ||
          rule.engine != 'tvbox-json-api' ||
          rule.groupId != first.groupId ||
          rule.priority != first.priority ||
          rule.qualityScore != first.qualityScore ||
          (!liveAction &&
              (rule.adFallback ||
                  LocalRouteRanker.deprioritizeManagedFeed(rule.name))) ||
          rule.requestHeaders.isNotEmpty ||
          _ruleContainsPrivateCredentials(rule)) {
        return null;
      }
      final hit =
          _ruleLookupCache[(
            scope: _cacheScope(rule, media, probeScope),
            title: null,
            verified: false,
          )];
      if (hit == null) continue;
      if (!hit.expiresAt.isAfter(minimum) || hit.lines.length != 1) return null;
      final line = hit.lines.single;
      final uri = Uri.tryParse(line.url ?? '');
      if (line.providerId != rule.id ||
          line.episodeId != episode.id ||
          !line.clientVerified ||
          line.cacheState == 'stale' ||
          line.clientResolver != null ||
          uri == null ||
          !LocalRouteRanker.canRace(line) ||
          LocalRouteRanker.instance.avoidForAutoplay(line) ||
          !VerifiedVodManifests.isPlainResource(uri, line.headers)) {
        return null;
      }
      return hit.lines;
    }
    return null;
  }

  bool _deferredSeriesCut(PlaybackLine line) {
    final counts = line.seriesEpisodeCounts;
    return line.diagnosticStatus == PlaybackDiscoveryStatus.matched &&
        !line.available &&
        line.url == null &&
        counts != null &&
        counts.release > counts.catalog;
  }

  bool _catalogueMiss(List<PlaybackLine> lines) =>
      lines.isNotEmpty &&
      lines.every(
        (line) =>
            line.diagnosticStatus == PlaybackDiscoveryStatus.searchMiss ||
            line.diagnosticStatus == PlaybackDiscoveryStatus.matchedNoEpisode ||
            _deferredSeriesCut(line),
      );

  Future<List<PlaybackLine>> _resolveRuleCached(
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
    required bool countFailure,
    required RulePlaybackCancellationToken cancellationToken,
  }) {
    final budget = cancellationToken.probeBudget;
    final epoch = budget?.generation;
    bool retired() => budget?.disposed == true || budget?.generation != epoch;
    if (cancellationToken.isCancelled || retired()) {
      return Future.value(const []);
    }
    Future<List<PlaybackLine>> resolve(
      RulePlaybackCancellationToken token,
    ) async => linesMatchingEpisode(
      await _resolver.resolveRule(
        rule: rule,
        subject: subject,
        episode: episode,
        verifyPlayable: verifyPlayable,
        cancellationToken: token,
      ),
      episode.id,
    );
    if (_ruleContainsPrivateCredentials(rule)) {
      return resolve(cancellationToken)
          .then<List<PlaybackLine>>((lines) => retired() ? const [] : lines)
          .onError((_, _) => const []);
    }
    final now = DateTime.now();
    final scope = _cacheScope(
      rule,
      jsonEncode(playbackLookupContext(subject, episode)),
      cancellationToken.probeCacheScope,
    );
    // Refresh retires both modes. An ordinary lookup must only reuse a
    // response obtained with the same verification policy.
    _RuleLookupKey keyFor(String? title) =>
        (scope: scope, title: title, verified: verifyPlayable);
    final key = keyFor(subject.title);
    final successfulCacheKey = keyFor(null);
    for (final candidate in [successfulCacheKey, key]) {
      final cached = _ruleLookupCache.remove(candidate);
      if (cached != null && cached.expiresAt.isAfter(now)) {
        _ruleLookupCache[candidate] = cached;
        return Future.value(cached.lines);
      }
    }

    // Cancellation belongs to readers. A short startup request can leave
    // a matching progressive discovery running and vice versa. The last
    // reader retires the entry before cancelling even a non-cooperative
    // transport, so a new lookup can never inherit an abandoned request.
    final flight = _inFlightRuleLookups.putIfAbsent(
      key,
      () => _RuleFlight(cancellationToken.fork()),
    );
    final first = ++flight.readers == 1;
    cancellationToken.register(() {
      if (--flight.readers != 0) return;
      if (identical(_inFlightRuleLookups[key], flight)) {
        _inFlightRuleLookups.remove(key);
      }
      flight.token.cancel();
    });
    if (!first) return flight.result.future;

    bool current() =>
        !flight.token.isCancelled &&
        !retired() &&
        identical(_inFlightRuleLookups[key], flight);

    Future<List<PlaybackLine>> run() async {
      final stopwatch = Stopwatch()..start();
      try {
        final lines = await resolve(flight.token);
        stopwatch.stop();
        if (retired()) return const [];
        final immutable = List<PlaybackLine>.unmodifiable(
          _withFallbackLatency(lines, stopwatch.elapsed),
        );
        // Refresh retires the shared cache write, not a different reader's
        // original response. Each reader owns its cancellation and deadline.
        if (!current()) return flight.readers == 0 ? const [] : immutable;
        final available = immutable.any((line) => line.available);
        // A missing title or episode belongs to this lookup, not to the
        // provider. Keep the short negative cache, but do not cool it down.
        if (available || (countFailure && !_catalogueMiss(immutable))) {
          _rememberRuleHealth(rule, available, stopwatch.elapsed);
        }
        final completedAt = DateTime.now();
        final expiresAt = _boundedRuleCacheExpiry(
          immutable,
          completedAt.add(
            available ? _availableRuleCacheTtl : _unavailableRuleCacheTtl,
          ),
        );
        if (expiresAt.isAfter(completedAt)) {
          _storeCachedRuleLookup(
            available ? successfulCacheKey : key,
            immutable,
            expiresAt,
          );
        }
        return immutable;
      } catch (error) {
        if (countFailure && current() && error is! TimeoutException) {
          _rememberRuleHealth(rule, false, stopwatch.elapsed);
        }
        return const [];
      }
    }

    flight.result.complete(run());
    return flight.result.future;
  }

  void _prepareForceRefresh(
    AnimeSubject subject,
    AnimeEpisode episode,
    RulePlaybackCancellationToken? cancellationToken,
  ) {
    final media = jsonEncode(playbackLookupContext(subject, episode));
    if (cancellationToken != null) {
      // Preferred and fallback passes share one operation.
      if (_preparedForceRefreshOperations[cancellationToken] == media) return;
      _preparedForceRefreshOperations[cancellationToken] = media;
    }
    final resolver = _resolverKeys[_resolver];
    bool matches(_RuleLookupKey key) =>
        key.scope.resolver == resolver &&
        key.scope.namespace == _cacheNamespace &&
        key.scope.media == media;
    _ruleLookupCache.removeWhere((key, _) => matches(key));
    // Unlink old flights before the next lookup. Only readers can cancel
    // their transport. Another active caller may still need its own result.
    _inFlightRuleLookups.removeWhere((key, _) => matches(key));
    _resolver.clearCaches();
  }

  DateTime _boundedRuleCacheExpiry(
    List<PlaybackLine> lines,
    DateTime defaultExpiry,
  ) {
    var expiry = defaultExpiry;
    for (final line in lines) {
      final lineExpiry = line.expiresAt;
      if (line.available && lineExpiry != null && lineExpiry.isBefore(expiry)) {
        expiry = lineExpiry;
      }
    }
    return expiry;
  }

  void _storeCachedRuleLookup(
    _RuleLookupKey key,
    List<PlaybackLine> lines,
    DateTime expiresAt,
  ) {
    _ruleLookupCache.remove(key);
    _ruleLookupCache[key] = _CachedRuleLookup(lines, expiresAt);
    while (_ruleLookupCache.length > _maxCachedRuleLookups) {
      _ruleLookupCache.remove(_ruleLookupCache.keys.first);
    }
  }

  void _rememberRuleHealth(RulePlugin rule, bool available, Duration latency) {
    final key = _ruleHealthKey(rule);
    final previous = _ruleHealth.remove(key);
    _ruleHealth[key] = available
        ? _RuleHealth(
            lastSuccessAt: DateTime.now(),
            latency: previous?.latency == null
                ? latency
                : Duration(
                    milliseconds:
                        (previous!.latency!.inMilliseconds * 0.7 +
                                latency.inMilliseconds * 0.3)
                            .round(),
                  ),
            consecutiveFailures: 0,
          )
        : _RuleHealth(
            lastSuccessAt: previous?.lastSuccessAt,
            lastFailureAt: DateTime.now(),
            latency: previous?.latency,
            consecutiveFailures: (previous?.consecutiveFailures ?? 0) + 1,
          );
    while (_ruleHealth.length > _maxRuleHealthEntries) {
      _ruleHealth.remove(_ruleHealth.keys.first);
    }
    _persistRuleHealth();
  }

  List<RulePlugin> _selectLookupRules(
    AnimeSubject subject,
    List<RulePlugin> rules, {
    required bool expandAll,
    String? preferredProviderId,
    RuleContentType? contentType,
    bool forceRefresh = false,
    Map<RulePlugin, _RuleScore>? scores,
  }) {
    if (rules.isEmpty) return const [];
    var candidates = rules.where(_isValidLookupRule).toList();
    final ranked = scores ?? _scoresFor(subject, candidates, contentType);
    if (!expandAll && !forceRefresh) {
      // Retain a fallback when all providers are cooling.
      final ready = candidates.where((r) => !ranked[r]!.cooling).toList();
      if (ready.isNotEmpty) candidates = ready;
    }
    final preferred = LocalRouteRanker.instance.preferredProvider(
      preferredProviderId,
    );
    final preferDedicatedAnime = contentType == RuleContentType.anime;
    final sorted = candidates
      ..sort((a, b) {
        final left = ranked[a]!;
        final right = ranked[b]!;
        final penalty = left.penalty.compareTo(right.penalty);
        if (penalty != 0) return penalty;
        if (preferred != null && preferred.isNotEmpty) {
          final aPreferred = a.id == preferred;
          final bPreferred = b.id == preferred;
          if (aPreferred != bPreferred) return aPreferred ? -1 : 1;
        }
        if (left.resource != right.resource) return left.resource ? 1 : -1;
        if (!expandAll && a.quickSearch != b.quickSearch) {
          return a.quickSearch ? -1 : 1;
        }
        // Keep repeatedly failed sources behind healthy siblings for deterministic
        // progressive ordering and the legacy health-demotion contract.
        final health = left.health.compareTo(right.health);
        if (health != 0) return health;
        if (!expandAll) {
          final latency = left.latency.compareTo(right.latency);
          if (latency != 0) return latency;
        }
        return _compareRulePriority(a, b, left, right);
      });
    if (expandAll) return sorted;

    List<RulePlugin> pickWithGroupFairness(List<RulePlugin> rules, int limit) =>
        _roundRobinRulesByRepository(rules, limit, quick: true);

    final List<RulePlugin> selected;
    if (preferDedicatedAnime) {
      final (dedicated, resourceFallback) = _animePools(sorted, ranked);
      selected = pickWithGroupFairness(dedicated, _maxRulesPerQuickLookup);
      // Several dedicated sites can resolve to the same captioned video.
      // Give one independent, sampled feed a slot in the first wave instead
      // of filling all twelve slots with aliases. No additional requests.
      final alternate = _managedAnimeAlternatives(
        dedicated,
        resourceFallback,
        ranked,
      ).firstOrNull;
      if (alternate != null) {
        if (selected.length == _maxRulesPerQuickLookup) selected.removeLast();
        final slot = selected.length < _quickLookupConcurrency
            ? selected.length
            : _quickLookupConcurrency - 1;
        selected.insert(slot, alternate);
      }
      if (selected.length < _maxRulesPerQuickLookup &&
          resourceFallback.isNotEmpty) {
        selected.addAll(
          pickWithGroupFairness(
            resourceFallback.where((rule) => rule != alternate).toList(),
            _maxRulesPerQuickLookup - selected.length,
          ),
        );
      }
    } else {
      selected = pickWithGroupFairness(sorted, _maxRulesPerQuickLookup);
    }
    if (preferred != null && preferred.isNotEmpty) {
      final preferredRule = sorted
          .where((rule) => rule.id == preferred)
          .firstOrNull;
      if (preferredRule != null && !selected.contains(preferredRule)) {
        selected
          ..removeLast()
          ..insert(0, preferredRule);
      }
    }
    return selected;
  }

  (List<RulePlugin>, List<RulePlugin>) _animePools(
    List<RulePlugin> sorted,
    Map<RulePlugin, _RuleScore> scores,
  ) {
    final dedicated = <RulePlugin>[];
    final fallback = <RulePlugin>[];
    for (final rule in sorted) {
      (scores[rule]!.resource ? fallback : dedicated).add(rule);
    }
    return (dedicated, fallback);
  }

  Iterable<RulePlugin> _managedAnimeAlternatives(
    List<RulePlugin> dedicated,
    List<RulePlugin> resources,
    Map<RulePlugin, _RuleScore> scores,
  ) {
    if (!dedicated.any(
      (rule) => rule.managedInternal && scores[rule]!.penalty > 0,
    )) {
      return const [];
    }
    return resources.where(
      (rule) =>
          rule.managedInternal &&
          rule.engine == 'tvbox-json-api' &&
          scores[rule]!.penalty == 0 &&
          scores[rule]!.health < 2 &&
          LocalRouteRanker.managedFeedTieBreak(rule.name) < 0,
    );
  }

  // A comparator may run hundreds of times. Read mutable health and
  // serialize each rule at most once for this entire scheduling decision.
  Map<RulePlugin, _RuleScore> _scoresFor(
    AnimeSubject subject,
    Iterable<RulePlugin> rules,
    RuleContentType? type,
  ) {
    final ranker = LocalRouteRanker.instance;
    final scores = <RulePlugin, _RuleScore>{};
    final liveAction = usesLiveActionRoutes(subject);
    for (final rule in rules) {
      final health = _activeRuleHealth(rule);
      final managedVideo = liveAction && rule.managedInternal;
      scores[rule] = (
        feedOrder: !rule.managedInternal
            ? 0
            : managedVideo
            ? LocalRouteRanker.liveActionFeedTieBreak(
                rule.name,
                supplement: rule.liveActionOnly,
              )
            : LocalRouteRanker.managedFeedTieBreak(rule.name),
        penalty: ranker.preferredProvider(rule.id) == null
            ? 3
            : managedVideo
            ? 0
            : rule.adFallback
            ? 2
            : rule.managedInternal &&
                  LocalRouteRanker.deprioritizeManagedFeed(rule.name)
            ? 1
            : 0,
        health: _ruleHealthRank(health),
        latency: health?.latency?.inMilliseconds ?? 1 << 30,
        cooling: _cooling(health),
        resource:
            type == RuleContentType.anime &&
            isAnimeResourceCollectionRule(rule),
      );
    }
    return scores;
  }

  int _compareRulePriority(
    RulePlugin a,
    RulePlugin b,
    _RuleScore left,
    _RuleScore right,
  ) {
    final priority = a.priority.compareTo(b.priority);
    if (priority != 0) return priority;
    final quality = b.qualityScore.compareTo(a.qualityScore);
    if (quality != 0) return quality;
    final tieBreak = left.feedOrder.compareTo(right.feedOrder);
    return tieBreak == 0 ? a.name.compareTo(b.name) : tieBreak;
  }

  bool _isValidLookupRule(RulePlugin rule) {
    final endpoint = Uri.tryParse(rule.baseUrl.trim());
    return endpoint != null && endpoint.hasScheme && endpoint.host.isNotEmpty;
  }

  bool _isVerifiedPlayableLine(PlaybackLine line) {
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
    return expiresAt == null || expiresAt.isAfter(DateTime.now());
  }

  List<RulePlugin> _boundProgressiveLookupRules(
    List<RulePlugin> sorted, {
    required bool continuing,
    required Map<RulePlugin, _RuleScore> scores,
    RuleContentType? contentType,
  }) {
    if (!continuing && sorted.length <= _maxRulesPerExpandedLookup) {
      return sorted;
    }
    int compareRules(RulePlugin a, RulePlugin b) {
      final left = scores[a]!;
      final right = scores[b]!;
      final penalty = left.penalty.compareTo(right.penalty);
      if (penalty != 0) return penalty;
      final health = left.health.compareTo(right.health);
      if (health != 0) return health;
      final latency = left.latency.compareTo(right.latency);
      if (latency != 0) return latency;
      return _compareRulePriority(a, b, left, right);
    }

    List<RulePlugin> selectBoundedPool(List<RulePlugin> pool, int limit) {
      if (limit <= 0 || pool.isEmpty) return const <RulePlugin>[];
      final lightweight =
          pool.where((rule) => !_isHeavyWebViewRule(rule)).toList()
            ..sort(compareRules);
      final webView = pool.where(_isHeavyWebViewRule).toList()
        ..sort(compareRules);

      // Reserve up to _maxWebViewRulesPerExpandedLookup slots for WebView anime
      // rules so a large non-WebView subscription cannot starve Kazumi/Animeko
      // repositories down to zero slots, while still strictly capping WebViews.
      final reservedWebView = _roundRobinRulesByRepository(
        webView,
        limit < _maxWebViewRulesPerExpandedLookup
            ? limit
            : _maxWebViewRulesPerExpandedLookup,
      );
      final lightweightBudget = limit - reservedWebView.length;
      final selectedLightweight = _roundRobinRulesByRepository(
        lightweight,
        lightweightBudget,
      );
      return <RulePlugin>[...selectedLightweight, ...reservedWebView];
    }

    if (contentType == RuleContentType.anime) {
      final (dedicated, resourceFallback) = _animePools(sorted, scores);
      final alternates = _managedAnimeAlternatives(
        dedicated,
        resourceFallback,
        scores,
      ).take(2).toList();
      final pickedDedicated = selectBoundedPool(
        dedicated,
        _maxRulesPerExpandedLookup - alternates.length,
      );
      final pickedFallback = selectBoundedPool(
        resourceFallback.where((rule) => !alternates.contains(rule)).toList(),
        _maxRulesPerExpandedLookup - pickedDedicated.length - alternates.length,
      );
      return <RulePlugin>[...pickedDedicated, ...alternates, ...pickedFallback];
    }

    // Keep every slot previously available to the viewer's own rules.
    // Explicit provider selection has its own lookup and remains available.
    if (sorted.any((rule) => rule.liveActionOnly)) {
      final prior = selectBoundedPool(
        sorted.where((r) => !r.liveActionOnly).toList(),
        _maxRulesPerExpandedLookup,
      );
      return [
        ...prior,
        ...selectBoundedPool(
          sorted.where((r) => r.liveActionOnly).toList(),
          _maxRulesPerExpandedLookup - prior.length,
        ),
      ];
    }
    return selectBoundedPool(sorted, _maxRulesPerExpandedLookup);
  }

  List<RulePlugin> _roundRobinRulesByRepository(
    List<RulePlugin> ranked,
    int limit, {
    bool quick = false,
  }) {
    if (limit <= 0 || ranked.isEmpty) return [];
    final buckets = <String, List<RulePlugin>>{};
    for (final rule in ranked) {
      final group = rule.groupId.trim();
      // Unlabelled managed feeds share a bucket at startup. A full scan
      // groups unlabelled rules by engine to reserve WebView capacity.
      final key = group.isNotEmpty
          ? 'group:$group'
          : !quick
          ? 'engine:${rule.engine.trim().toLowerCase()}'
          : rule.managedInternal
          ? 'managed:default'
          : 'rule:${rule.id}';
      buckets.putIfAbsent(key, () => []).add(rule);
    }
    final selected = <RulePlugin>[];
    for (
      var offset = 0;
      !quick || offset < _maxRulesPerGroupPerLookup;
      offset++
    ) {
      final previous = selected.length;
      for (final bucket in buckets.values) {
        if (offset >= bucket.length) continue;
        selected.add(bucket[offset]);
        if (selected.length >= limit) return selected;
      }
      if (selected.length == previous) return selected;
    }
    // Only borrow unused slots after every subscription has had a turn.
    final ids = selected.map((rule) => rule.id).toSet();
    for (final rule in ranked) {
      if (ids.add(rule.id)) selected.add(rule);
      if (selected.length >= limit) break;
    }
    return selected;
  }

  bool _isHeavyWebViewRule(RulePlugin rule) {
    if (rule.requiresWebView || rule.kazumi?.useWebView == true) return true;
    return rule.engine.trim().toLowerCase() == 'animeko-web-selector';
  }

  int _ruleHealthRank(_RuleHealth? health) {
    if (health == null) return 1;
    if (health.consecutiveFailures >= 2 &&
        health.lastFailureAt != null &&
        (health.lastSuccessAt == null ||
            health.lastFailureAt!.isAfter(health.lastSuccessAt!))) {
      return 2;
    }
    if (health.lastSuccessAt != null) return 0;
    return 1;
  }

  Duration _cooldownFor(int consecutiveFailures) {
    if (consecutiveFailures >= 4) return const Duration(hours: 12);
    if (consecutiveFailures >= 3) return const Duration(hours: 3);
    if (consecutiveFailures >= 2) return const Duration(minutes: 30);
    return Duration.zero;
  }

  bool _isCooling(RulePlugin rule) => _cooling(_activeRuleHealth(rule));

  bool _cooling(_RuleHealth? health) {
    final failureAt = health?.lastFailureAt;
    if (health == null || failureAt == null) return false;
    final cooldown = _cooldownFor(health.consecutiveFailures);
    return cooldown > Duration.zero &&
        DateTime.now().isBefore(failureAt.add(cooldown));
  }

  _RuleHealth? _activeRuleHealth(RulePlugin rule) {
    if (_ruleHealth.isEmpty) return null;
    final key = _ruleHealthKey(rule);
    final health = _ruleHealth[key];
    if (health == null) return null;
    final successAt = health.lastSuccessAt;
    final failureAt = health.lastFailureAt;
    final latest = successAt == null
        ? failureAt
        : failureAt == null || successAt.isAfter(failureAt)
        ? successAt
        : failureAt;
    if (latest == null || DateTime.now().difference(latest) > _ruleHealthTtl) {
      _ruleHealth.remove(key);
      return null;
    }
    return health;
  }

  String _ruleHealthKey(RulePlugin rule) {
    final raw =
        '$_cacheNamespace|${_ruleConfigDigest(rule)}|'
        '${rule.contentType.name}|${rule.id}|${rule.version}|'
        '${rule.updatedAt.microsecondsSinceEpoch}';
    return sha256.convert(utf8.encode(raw)).toString();
  }

  RuleContentType _contentTypeFor(AnimeSubject subject) {
    // Select the user's animation rules independently of release format.
    // Resolvers still receive the original film for title/year matching.
    if (usesAnimationSources(subject)) return RuleContentType.anime;
    return switch (subjectContentTypeOf(subject)) {
      SubjectContentType.anime => RuleContentType.anime,
      SubjectContentType.series => RuleContentType.series,
      SubjectContentType.movie => RuleContentType.movie,
    };
  }
}

String _ruleConfigDigest(RulePlugin rule) {
  try {
    return sha256.convert(utf8.encode(jsonEncode(rule.toJson()))).toString();
  } catch (_) {
    return identityHashCode(rule).toRadixString(16);
  }
}

bool _ruleContainsPrivateCredentials(RulePlugin rule) {
  if (rule.requiresPrivateAuth ||
      (rule.animeko?.cookies.trim().isNotEmpty ?? false) ||
      _privateEndpoint(rule.baseUrl) ||
      _privateEndpoint(rule.searchUrl)) {
    return true;
  }
  if (rule.requestHeaders.entries.any(
    (entry) => _looksSensitiveName(entry.key) && entry.value.trim().isNotEmpty,
  )) {
    return true;
  }
  return _containsSensitiveConfig(rule.rawConfig);
}

bool _privateEndpoint(String value) {
  if (!value.contains('?') && !value.contains('@')) return false;
  try {
    final uri = Uri.parse(value);
    return uri.userInfo.isNotEmpty ||
        uri.queryParameters.keys.any(_looksSensitiveName);
  } on FormatException {
    // An undecodable endpoint is never eligible for cross-reader reuse.
    return true;
  }
}

bool _containsSensitiveConfig(Object? value, [String key = '']) {
  if (_looksSensitiveName(key) && value?.toString().trim().isNotEmpty == true) {
    return true;
  }
  if (value is Map) {
    return value.entries.any(
      (entry) => _containsSensitiveConfig(entry.value, entry.key.toString()),
    );
  }
  if (value is Iterable) {
    return value.any((item) => _containsSensitiveConfig(item, key));
  }
  return value is String && value.startsWith('http') && _privateEndpoint(value);
}

bool _looksSensitiveName(String name) {
  final normalized = name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
  return normalized.contains('auth') ||
      normalized.contains('cookie') ||
      normalized.contains('credential') ||
      normalized.contains('password') ||
      normalized.contains('passwd') ||
      normalized.contains('session') ||
      normalized.contains('signature') ||
      normalized.contains('secret') ||
      normalized.contains('token') ||
      normalized.contains('apikey') ||
      normalized.contains('accesskey');
}

List<PlaybackLine> _withFallbackLatency(
  List<PlaybackLine> lines,
  Duration lookupLatency,
) {
  return lines
      .map(
        (line) => line.available && line.latency == null
            ? line.withEvidence(latency: lookupLatency)
            : line,
      )
      .toList(growable: false);
}

PlaybackLine _timedOutPlaybackLine({
  required RulePlugin rule,
  required AnimeSubject subject,
  required AnimeEpisode episode,
  required bool verifyPlayable,
}) {
  final stage = verifyPlayable ? 'verification' : 'discovery';
  return PlaybackLine(
    id: 'timeout:$stage:${rule.id}:${episode.id}',
    episodeId: episode.id,
    providerId: rule.id,
    providerName: rule.name,
    title: '${subject.title} · 第${episode.number}集',
    quality: '超时',
    format: '--',
    available: false,
    message: verifyPlayable ? '线路验证超时，已暂时标记为不可用。' : '线路检索超时，请稍后重试。',
  );
}

class _RuleResolution {
  const _RuleResolution(this.index, this.lines, {this.timedOut = false});

  final int index;
  final List<PlaybackLine> lines;
  final bool timedOut;
}

class _RuleFlight {
  _RuleFlight(this.token);
  final RulePlaybackCancellationToken token;
  final result = Completer<List<PlaybackLine>>();
  int readers = 0;
}

class _CachedRuleLookup {
  const _CachedRuleLookup(this.lines, this.expiresAt);

  final List<PlaybackLine> lines;
  final DateTime expiresAt;
}

class _RuleHealth {
  const _RuleHealth({
    this.lastSuccessAt,
    this.lastFailureAt,
    this.latency,
    required this.consecutiveFailures,
  });

  final DateTime? lastSuccessAt;
  final DateTime? lastFailureAt;
  final Duration? latency;
  final int consecutiveFailures;
}
