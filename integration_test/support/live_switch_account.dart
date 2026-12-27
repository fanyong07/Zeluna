import 'dart:convert';

import 'package:anime/src/catalog/catalog_detail.dart';
import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/core/network/network_http_client.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;

/// Select one public subscription before the normal install, permission and
/// platform filters run. Do not let rules in another group mask an outage.
class _ScopedBootstrap extends BundledCommunitySubscriptionRepository {
  _ScopedBootstrap(this.group);

  final int group;
  int supplied = 0;

  @override
  Future<BundledCommunitySubscriptionSeed> loadSeed({
    String? backendBaseUrl,
    http.Client? client,
    bool forceRefresh = false,
  }) async {
    final live = await super.loadSeed(
      backendBaseUrl: backendBaseUrl,
      client: client,
      forceRefresh: forceRefresh,
    );
    final bundles = group == 0 ? live.bundles : [live.bundles[group - 1]];
    for (final bundle in bundles) {
      if (!bundle.managedInternal ||
          bundle.rules.any(
            (rule) =>
                rule.requiresPrivateAuth ||
                (rule.animeko?.cookies.trim().isNotEmpty ?? false) ||
                rule.requestHeaders.keys.any(
                  (key) => RegExp(
                    r'authorization|cookie|api-key',
                    caseSensitive: false,
                  ).hasMatch(key),
                ),
          )) {
        throw StateError('Expected anonymous managed rules');
      }
      supplied += bundle.rules.length;
    }
    return BundledCommunitySubscriptionSeed(
      version: live.version,
      generatedAt: live.generatedAt,
      bundles: bundles,
    );
  }
}

// Observe the parsed inventory without changing ranking or logging URLs.
// Opt in only for release-identity runs. The regular performance runs never
// buffer a second copy of the response. Do not retain addresses or headers.
const _observeSeasons = bool.fromEnvironment('ZELUNA_QA_SEASONS');

class _SeasonAudit extends http.BaseClient {
  _SeasonAudit(this.inner, this.owner);
  final http.Client inner;
  final LiveSwitchAccount owner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await inner.send(request);
    if (response.statusCode != 200 ||
        !request.url.pathSegments.any(
          const {'playback', 'quick-playback'}.contains,
        )) {
      return response;
    }
    final bytes = await response.stream.toBytes();
    final counts = <String, int>{};
    int? number(String? value) => int.tryParse(value ?? '', radix: 10);
    try {
      final items = switch (jsonDecode(utf8.decode(bytes))) {
        final List rows ||
        {'lines': final List rows} ||
        {'data': final List rows} => rows,
        _ => const [],
      };
      for (final row in items.whereType<Map>()) {
        if ((row['url']?.toString().trim().isEmpty ?? true) &&
            row['client_resolver'] is! Map) {
          continue;
        }
        final season = number(row['season_number']?.toString());
        final key = season != null && season > 0 && season <= 999
            ? '$season'
            : 'unknown';
        counts.update(key, (n) => n + 1, ifAbsent: () => 1);
      }
      owner.observe?.call({
        'season_inventory': counts,
        'target': number(request.url.queryParameters['episode']),
        'sent_season': number(request.url.queryParameters['season_number']),
        'ack_season': number(response.headers['x-zeluna-season-number']),
      });
    } on FormatException {
      owner.observe?.call({'season_unreadable': true});
    }
    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      request: response.request,
      headers: response.headers,
      contentLength: response.contentLength,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }
}

class _ObservedBackend extends ZelunaBackendPlaybackRepository {
  _ObservedBackend({
    required super.baseUrl,
    required super.client,
    required this.owner,
  });

  final LiveSwitchAccount owner;

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    PlaybackScanProgress? progress,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final watch = Stopwatch()..start();
    final rows = await super.linesForEpisodeMode(
      subject,
      episode,
      expandAll: expandAll,
      progress: progress,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken?.isCancelled == true) return rows;
    final category = subjectContentTypeOf(subject);
    final count = rows.where((line) => line.animeMirror).length;
    final animation = usesAnimationSources(subject);
    if (!animation && count != 0) {
      owner.unexpectedMirrors += count;
    }
    final mirrors = rows
        .where(
          (l) =>
              l.animeMirror &&
              l.available &&
              LocalRouteRanker.isDomesticDirectCdnLine(l),
        )
        .toList();
    owner.observe?.call({
      'inventory': expandAll ? 'full' : 'quick',
      'target': episode.number,
      'category': category.name,
      'animation': animation,
      'family_rows': count,
      'family_status': {
        for (final line in rows)
          if (line.animeMirror &&
              const {
                'search_timeout',
                'search_miss',
                'search_error',
                'search_hit_no_match',
                'matched_no_episode',
                'route_unavailable',
                'unsupported_content_type',
                'circuit_suppressed',
                'matched',
                'not_queried',
                'searching',
                'source_disabled',
                'server_verified',
                'client_probe_required',
              }.contains(line.diagnosticStatus))
            line.diagnosticStatus,
      }.toList(),
      'lookup_ms': watch.elapsedMilliseconds,
      'ready_count': rows.where((l) => l.available).length,
      'mirror_count': mirrors.length,
      'stale_mirrors': mirrors.where((l) => l.cacheState == 'stale').length,
      'probe_mirrors': mirrors.where((l) => l.requiresClientProbe).length,
      'verified_mirrors': mirrors.where((l) => l.serverVerified).length,
      'client_probe_count': rows.where((l) => l.requiresClientProbe).length,
      'no_match': rows
          .where((l) => l.diagnosticStatus == 'search_hit_no_match')
          .length,
      'no_episode': rows
          .where((l) => l.diagnosticStatus == 'matched_no_episode')
          .length,
      'upstream_timeout': rows
          .where((l) => l.diagnosticStatus == 'search_timeout')
          .length,
      'enabled_mirrors': [
        for (final l in mirrors)
          if (RegExp(r'^源[A-Za-z](?:-\d{1,3})?$').hasMatch(l.providerName))
            l.providerName,
      ],
      'partial': progress?.pending == true,
      if (progress?.earlyProbe == true)
        'provisional': progress?.provisional?.length,
    });
    return rows;
  }
}

/// Isolate storage and account effects only. The page still owns quick and
/// expanded discovery, device verification, warmup, fallback and media opens.
/// No installed rules, credentials, local sources or history are loaded.
class LiveSwitchAccount extends AnimeController {
  LiveSwitchAccount({
    required this.query,
    required this.catalogId,
    this.source = 'server',
    this.autoNext = false,
  });

  final String query;
  final String catalogId;
  final String source;
  final bool autoNext;
  void Function(Map<String, Object?>)? observe;
  int supplied = 0;
  RulePluginState ruleState = const RulePluginState();
  String loadStage = 'initializing';
  late final LibraryController library;
  RulePluginRepository get rules =>
      RulePluginRepository(extraRules: ruleState.customRules);

  static const _services = ExternalServiceSettings(
    playbackBackendEnabled: true,
    playbackBackendEndpoint: 'https://api.zeluna.top',
    autoMatchSubtitle: false,
    dandanplayDanmakuEnabled: false,
    bilibiliDanmakuEnabled: false,
  );

  late AnimeDetailBundle detailBundle;
  late PlaybackDiscoveryController _discovery;
  @override
  PlaybackDiscoveryController get playbackDiscovery => _discovery;
  @override
  Object get playbackCacheScope => _discovery.cacheScope;
  final decodedEpisodes = <int>[];
  void Function(int)? observeDecoded;
  final _mediaEpisodes = <String, int>{};
  bool conflictingMedia = false;
  int unexpectedMirrors = 0;
  PlaybackLine? lastSuccessful;
  String? _preferred;

  @override
  Future<AnimeState> build() async {
    final client = ref.read(zelunaBackendHttpClientProvider);
    final resolver = ref.read(rulePlaybackResolverProvider);
    final endpoint = _services.playbackBackendEndpoint;
    // Keep the production search and detail budgets distinct. This direct
    // observer measures the first lookup, before any retry by the detail UI.
    final catalog = ZelunaBackendCatalogRepository(
      baseUrl: endpoint,
      client: client,
    );
    final backend = _ObservedBackend(
      owner: this,
      baseUrl: endpoint,
      client: _observeSeasons ? _SeasonAudit(client, this) : client,
    );
    ref.onDispose(backend.dispose);
    final withBackend = source == 'server' || source == 'combined';
    final services = _services.copyWith(playbackBackendEnabled: withBackend);
    if (source != 'server') {
      loadStage = 'rules';
      final bootstrap = _ScopedBootstrap(
        source == 'combined' ? 0 : int.parse(source),
      );
      final storage = await Hive.openBox<dynamic>('live_public_sources');
      final sources = SourceController(
        storage: HiveStore(storage),
        catalogRepository: ref.read(sourceCatalogRepositoryProvider),
        sourceRuleBridge: ref.read(sourceRuleBridgeProvider),
        publishSnapshot: (_) {},
        communitySubscriptions: bootstrap,
        resolveBootstrapEndpoint: () => endpoint,
        bootstrapHttpClient: () => client,
      );
      ref.onDispose(sources.dispose);
      ruleState = (await sources.loadForAccount(
        accountId: null,
        contextVersion: accountContextVersion,
      )).rulePlugins;
      supplied = bootstrap.supplied;
      if (supplied == 0 || ruleState.enabledIds.isEmpty) {
        throw StateError('No enabled managed rules');
      }
    }
    // Each live case has its own transient counters. A warmup can be for a
    // different episode than the current screen. Never log raw keys or URLs.
    final requests = <PlaybackRequestKey, int>{};
    final routes = <Object, int>{};
    final discovery = _discovery = PlaybackDiscoveryController(
      backendRepository: (_) => withBackend ? backend : null,
      ruleRepository: (state) => source == 'server'
          ? const EmptyPlaybackSourceRepository()
          : RulePlaybackSourceRepository(
              repository: RulePluginRepository(extraRules: state.customRules),
              ruleState: state,
              resolver: resolver,
              cacheNamespace: 'public-qa-$source',
            ),
      verifyLine:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            final request = requests.putIfAbsent(
              playbackMediaRequestKey(line),
              () => requests.length + 1,
            );
            final route = routes.putIfAbsent(
              playbackRouteKey(line),
              () => routes.length + 1,
            );
            // Record eligibility before the result can add ad evidence.
            final manualBefore = LocalRouteRanker.instance.manualOnly(line);
            final watch = Stopwatch()..start();
            final result = await resolver.verifyPlaybackLine(
              line: line,
              enrichMetadata: enrichMetadata,
              forceRefresh: forceRefresh,
              cancellationToken: cancellationToken,
            );
            if (cancellationToken?.isCancelled != true) {
              final uri = Uri.tryParse(result.url ?? '');
              observe?.call({
                if (result.available && result.clientVerified) ...{
                  'probe_reserve': LocalRouteRanker.instance
                      .needsStartupReserve(result),
                  'probe_ad': LocalRouteRanker.instance.adRisk(result).name,
                  'probe_server': result.serverVerified,
                  'probe_adaptive': result.adaptive,
                  if (uri != null &&
                      uri.isScheme('https') &&
                      !uri.path.contains('/api/v3/playlist/') &&
                      !uri.host.contains(':') &&
                      RegExp('[a-zA-Z]').hasMatch(uri.host))
                    'probe_host': sha256
                        .convert(utf8.encode(uri.host.toLowerCase()))
                        .toString()
                        .substring(0, 16),
                },
                'probe_request': request,
                'probe_route': route,
                'probe_target': detailBundle.episodes
                    .where((episode) => episode.id == line.episodeId)
                    .firstOrNull
                    ?.number,
                'probe_manual_before': manualBefore,
                'probe_public_only': line.publicHttpOnly,
                'probe_stale_before': line.cacheState == 'stale',
                'probe_required_before': line.requiresClientProbe,
                'probe_enrich': enrichMetadata,
                'probe_refresh': forceRefresh,
                'checked_mirror': line.animeMirror,
                'probe_passed': result.available && result.clientVerified,
                if (!result.available &&
                    RegExp(
                      r'^(?:short_clip|invalid_media|manifest_invalid|hls_segment_failed|dash_segment_failed|http_[0-9]{3}|timeout|tls|policy|connection|probe_failed|incomplete_episode)$',
                    ).hasMatch(result.sourceErrorCategory))
                  'problem_kind': result.sourceErrorCategory,
                if (result.vodSeconds?.isFinite == true)
                  'probe_length_ms': (result.vodSeconds! * 1000).round(),
                'probe_ms': watch.elapsedMilliseconds,
                if (line.animeMirror &&
                    RegExp(
                      r'^源[A-Za-z](?:-\d{1,3})?$',
                    ).hasMatch(line.providerName))
                  'checked_label': line.providerName,
              });
            }
            return result;
          },
      isContextCurrent: isAccountContextCurrent,
      clearRuleRuntimeCaches: resolver.resetExecutionScope,
      createStartupProbeClient: createTrustedMediaProbeHttpClient,
    );
    ref.onDispose(discovery.dispose);
    discovery.loadForAccount(
      accountId: null,
      contextVersion: accountContextVersion,
      services: services,
      ruleState: ruleState,
      history: const [],
    );
    loadStage = 'search';
    final lookup = Stopwatch()..start();
    final hits = await catalog.search(query);
    final searchMs = lookup.elapsedMilliseconds;
    final sample = hits
        .where((hit) => stableSubjectId(hit) == catalogId)
        .firstOrNull;
    if (sample == null) throw StateError('live_search_unavailable');
    loadStage = 'detail';
    lookup.reset();
    final result = await catalog.detail(sample);
    observe?.call({
      'search_ms': searchMs,
      'detail_ms': lookup.elapsedMilliseconds,
      'detail_pending': result is CatalogDetailPending,
    });
    if (result is CatalogDetailPending) {
      loadStage = 'detail_pending';
      throw StateError('live_catalog_pending');
    }
    if (result == null || stableSubjectId(result.subject) != catalogId) {
      throw StateError('live_catalog_unavailable');
    }
    detailBundle = result;
    // This box only lives in the fresh, per-case Hive directory. Exercise
    // the actual restart and progress code without any cloud synchronizer.
    loadStage = 'session';
    library = LibraryController(
      storage: HiveStore(await Hive.openBox<dynamic>('live_public_history')),
      publishSnapshot: (snapshot) {
        final current = state.value;
        if (current == null) return;
        discovery.updateHistory(
          snapshot.history,
          contextVersion: accountContextVersion,
        );
        state = AsyncData(current.copyWith(history: snapshot.history));
      },
      syncHistory: (_, _, _) async {},
    );
    ref.onDispose(library.dispose);
    await library.loadForAccount(
      accountId: null,
      contextVersion: accountContextVersion,
    );
    loadStage = 'ready';
    return AnimeState(
      homeFeed: AnimeHomeFeed(
        hero: result.subject,
        recent: const [],
        recommended: const [],
        index: const [],
        categories: const [],
        tags: const [],
      ),
      settings: PlaybackSettings(volumeBoost: -1, autoNext: autoNext),
      danmaku: const DanmakuSettings(enabled: false),
      services: services,
    );
  }

  @override
  String? rememberedPlaybackProvider(AnimeSubject subject) =>
      LocalRouteRanker.instance.preferredProvider(_preferred);

  @override
  Future<void> rememberPlaybackProvider({
    required AnimeSubject subject,
    required PlaybackLine line,
    required int expectedAccountContextVersion,
  }) async {
    if (!LocalRouteRanker.instance.avoidForAutoplay(line)) {
      _preferred = line.providerId;
    }
    lastSuccessful = line;
    final url = line.url;
    // A loopback transport can use a different port on every open. Compare
    // the original successful media too, without emitting either identifier.
    if (url == null ||
        url.isEmpty ||
        _mediaEpisodes.putIfAbsent(stableDigest(url), () => line.episodeId) !=
            line.episodeId) {
      conflictingMedia = true;
    }
  }

  @override
  Future<void> recordRecommendationFirstFrame(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {
    observeDecoded?.call(episode.id);
    decodedEpisodes.add(episode.id);
    await library.addHistory(
      subject,
      episode,
      expectedContextVersion: expectedAccountContextVersion,
    );
  }

  @override
  Future<void> recordRecommendationEffectiveWatch(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {}

  @override
  Future<void> recordRecommendationCompleted(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {}

  @override
  Future<void> updatePlaybackProgress(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Duration position,
    required Duration duration,
    int? expectedAccountContextVersion,
  }) => library.updatePlaybackProgress(
    subject,
    episode,
    position: position,
    duration: duration,
    expectedContextVersion: expectedAccountContextVersion,
  );
}
