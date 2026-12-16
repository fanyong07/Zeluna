import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/core/network/network_http_client.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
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
  int supplied = 0;
  RulePluginState ruleState = const RulePluginState();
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
  final _mediaEpisodes = <String, int>{};
  bool conflictingMedia = false;
  PlaybackLine? lastSuccessful;
  String? _preferred;

  @override
  Future<AnimeState> build() async {
    final client = ref.read(zelunaBackendHttpClientProvider);
    final resolver = ref.read(rulePlaybackResolverProvider);
    final endpoint = _services.playbackBackendEndpoint;
    final catalog = ZelunaBackendCatalogRepository(
      baseUrl: endpoint,
      client: client,
      requestTimeout: const Duration(seconds: 15),
    );
    final backend = ZelunaBackendPlaybackRepository(
      baseUrl: endpoint,
      client: client,
    );
    ref.onDispose(backend.dispose);
    final withBackend = source == 'server' || source == 'combined';
    final services = _services.copyWith(playbackBackendEnabled: withBackend);
    if (source != 'server') {
      final bootstrap = _ScopedBootstrap(
        source == 'combined' ? 0 : int.parse(source),
      );
      final storage = await Hive.openBox<dynamic>('live_public_sources');
      final sources = SourceController(
        storage: HiveSourceStorage(storage),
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
          }) => resolver.verifyPlaybackLine(
            line: line,
            enrichMetadata: enrichMetadata,
            forceRefresh: forceRefresh,
            cancellationToken: cancellationToken,
          ),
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
    final hits = await catalog.search(query);
    final sample = hits
        .where((hit) => stableSubjectId(hit) == catalogId)
        .firstOrNull;
    if (sample == null) throw StateError('live_search_unavailable');
    final result = await catalog.detail(sample);
    if (result == null || stableSubjectId(result.subject) != catalogId) {
      throw StateError('live_catalog_unavailable');
    }
    detailBundle = result;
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
    decodedEpisodes.add(episode.id);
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
  }) async {}
}
