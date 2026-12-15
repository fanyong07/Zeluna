import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/core/network/network_http_client.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/rules/rule_models.dart';

/// Isolate storage and account effects only. The page still owns quick and
/// expanded discovery, device verification, warmup, fallback and media opens.
/// No installed rules, credentials, local sources or history are loaded.
class LiveSwitchAccount extends AnimeController {
  static const _services = ExternalServiceSettings(
    playbackBackendEnabled: true,
    playbackBackendEndpoint: 'https://api.zeluna.top',
    autoMatchSubtitle: false,
    dandanplayDanmakuEnabled: false,
    bilibiliDanmakuEnabled: false,
  );
  static const _sample = AnimeSubject(
    id: 400602,
    stableKey: 'bangumi:400602',
    source: 'bangumi',
    title: '葬送的芙莉莲',
    originalTitle: '葬送のフリーレン',
    summary: '',
    coverUrl: null,
    bannerUrl: null,
    date: '2023-09-29',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '完结',
    categories: [],
    tags: [],
    totalEpisodes: 28,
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
    final discovery = _discovery = PlaybackDiscoveryController(
      backendRepository: (_) => backend,
      ruleRepository: (_) => const EmptyPlaybackSourceRepository(),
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
    ref.onDispose(() {
      discovery.dispose();
      backend.dispose();
    });
    discovery.loadForAccount(
      accountId: null,
      contextVersion: accountContextVersion,
      services: _services,
      ruleState: const RulePluginState(),
      history: const [],
    );
    final result = await catalog.detail(_sample);
    if (result == null || result.subject.identityKey != _sample.identityKey) {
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
      settings: const PlaybackSettings(volumeBoost: -1, autoNext: false),
      danmaku: const DanmakuSettings(enabled: false),
      services: _services,
    );
  }

  @override
  String? rememberedPlaybackProvider(AnimeSubject subject) => _preferred;

  @override
  Future<void> rememberPlaybackProvider({
    required AnimeSubject subject,
    required PlaybackLine line,
    required int expectedAccountContextVersion,
  }) async {
    _preferred = line.providerId;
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
