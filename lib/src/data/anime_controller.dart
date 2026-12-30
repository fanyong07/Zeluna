import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:wakelock_plus/wakelock_plus.dart';

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../catalog/catalog_controller.dart';
import '../catalog/catalog_sorting.dart';
import '../catalog/content_visibility.dart';
import '../accounts/cloud_account_repository.dart';
import '../core/identity/local_identity_migration.dart';
import '../core/local_store.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';
import '../domain/content_classification.dart';
import '../domain/subject_content_type.dart';
import '../downloads/download_controller.dart';
import '../downloads/download_network.dart';
import '../library/library_controller.dart';
import '../playback/anime_playback_history.dart';
import '../playback/anime_route_order.dart';
import '../playback/anime_route_preferences.dart';
import '../playback/playback_network.dart';
import '../playback/local_route_ranker.dart';
import '../playback/playback_discovery_controller.dart';
import '../recommendations/recommendations.dart';
import '../rules/bundled_community_subscriptions.dart';
import '../rules/drpy_runtime.dart';
import '../rules/rule_models.dart';
import '../rules/rule_playback_resolver.dart';
import '../rules/rule_plugin_repository.dart';
import '../rules/tvbox_xbpq_hydrator.dart';
import '../sources/external_source_adapters.dart';
import '../sources/media_library_adapter.dart';
import '../sources/source_catalog_models.dart';
import '../sources/source_catalog_repository.dart';
import '../sources/source_controller.dart';
import '../sources/source_rule_bridge.dart';
import '../settings/settings_controller.dart';
import '../sync/cloud_sync_transport.dart';
import '../sync/sync_controller.dart';
import 'bangumi_credential_store.dart';
import 'bangumi_metadata_repository.dart';
import 'chinese_metadata_repository.dart';
import 'danmaku_repository.dart';
import 'danmaku_cloud_controller.dart';
import 'external_service_repository.dart';
import 'download_locations.dart';
import 'media_download_service.dart';
import 'media_download_task.dart';
import 'playback_line_memory_store.dart';
import 'playback_prefetch_cache.dart';
import 'playback_source_repository.dart';
import 'search_history_store.dart';
import 'tmdb_credential_store.dart';
import 'zeluna_backend_catalog_repository.dart';
import 'playback_backend_endpoint.dart';
import 'zeluna_backend_playback_repository.dart';

export '../sources/source_controller.dart'
    show RuleHealthProbeResult, RuleHealthStatus, RuleRepositoryRefreshResult;
export '../playback/playback_discovery_controller.dart'
    show
        probePlaybackLinesProgressively,
        probeSinglePlaybackBackupSequentially,
        rankPlaybackLinesForStartup;

class _CredentialAccountContext {
  String? _accountId;
  int _revision = 0;

  ({String? accountId, int revision}) get snapshot =>
      (accountId: _accountId, revision: _revision);

  void selectAccount(String? accountId) {
    if (_accountId == accountId) return;
    _accountId = accountId;
    _revision++;
  }

  bool isCurrent(({String? accountId, int revision}) value) =>
      value.accountId == _accountId && value.revision == _revision;
}

final _bangumiCredentialAccountContextProvider =
    Provider<_CredentialAccountContext>((ref) => _CredentialAccountContext());

final _tmdbCredentialAccountContextProvider =
    Provider<_CredentialAccountContext>((ref) => _CredentialAccountContext());

final bangumiCredentialStoreProvider = Provider<BangumiCredentialStore>(
  (ref) => BangumiCredentialStore(),
);

final bangumiBuiltInAccessTokenProvider = Provider<String?>((ref) {
  return _normalizeBangumiAccessToken(
    const String.fromEnvironment('BANGUMI_ACCESS_TOKEN'),
  );
});

final bangumiMetadataHttpClientProvider = Provider<http.Client>((ref) {
  final client = createNetworkHttpClient(
    NetworkRequestPolicy.forService(NetworkServiceKind.metadataApi),
  );
  ref.onDispose(client.close);
  return client;
});

final tmdbCredentialStoreProvider = Provider<TmdbCredentialStore>(
  (ref) => TmdbCredentialStore(),
);

final tmdbBuiltInAccessTokenProvider = Provider<String?>((ref) {
  return _normalizeTmdbAccessToken(
    const String.fromEnvironment('TMDB_READ_ACCESS_TOKEN'),
  );
});

String? _normalizeTmdbAccessToken(String? value) {
  final token = value?.trim() ?? '';
  if (token.length < 32 ||
      token.length > 2048 ||
      RegExp(r'[\r\n\s]').hasMatch(token)) {
    return null;
  }
  return token;
}

String? _normalizeBangumiAccessToken(String? value) {
  final token = value?.trim() ?? '';
  if (token.length < 16 ||
      token.length > 512 ||
      RegExp(r'\s').hasMatch(token)) {
    return null;
  }
  return token;
}

final bangumiMetadataRepositoryProvider = Provider<BangumiMetadataRepository>((
  ref,
) {
  final client = ref.read(bangumiMetadataHttpClientProvider);
  final credentials = ref.read(bangumiCredentialStoreProvider);
  final accountContext = ref.read(_bangumiCredentialAccountContextProvider);
  final builtInToken = _normalizeBangumiAccessToken(
    ref.read(bangumiBuiltInAccessTokenProvider),
  );
  final repository = BangumiMetadataRepository(
    client: client,
    publicMetadataToken: builtInToken,
    accessCredentialProvider: () async {
      final snapshot = accountContext.snapshot;
      final token = await credentials.readAccessToken(
        accountId: snapshot.accountId,
      );
      if (token == null || !accountContext.isCurrent(snapshot)) return null;
      return BangumiAccessCredential(
        token: token,
        accountId: snapshot.accountId,
      );
    },
    onAccessTokenRejected: (credential) => credentials.markRejectedToken(
      accountId: credential.accountId,
      rejectedToken: credential.token,
    ),
  );
  ref.onDispose(repository.close);
  return repository;
});

final playbackSourceRepositoryProvider = Provider<PlaybackSourceRepository>(
  (ref) => const EmptyPlaybackSourceRepository(),
);

final rulePlaybackResolverProvider = Provider<RulePlaybackResolver>((ref) {
  final client = createTrustedMediaProbeHttpClient();
  final rulePublicClient = createUntrustedSourceHttpClient();
  final drpyPublicClient = createDrpyPublicHttpClient();
  ref.onDispose(client.close);
  ref.onDispose(rulePublicClient.close);
  ref.onDispose(drpyPublicClient.close);
  final resolver = RulePlaybackResolver(
    client: client,
    rulePublicClient: rulePublicClient,
    drpyPublicClient: drpyPublicClient,
  );
  ref.onDispose(resolver.clearCaches);
  return resolver;
});

final zelunaBackendHttpClientProvider = Provider<http.Client>((ref) {
  final client = createNetworkHttpClient(
    NetworkRequestPolicy.forService(NetworkServiceKind.officialPlaybackBackend),
  );
  ref.onDispose(client.close);
  return client;
});

final selfHostedBackendHttpClientProvider = Provider.family<http.Client, bool>((
  ref,
  allowInsecure,
) {
  final client = createNetworkHttpClient(
    NetworkRequestPolicy.forService(
      NetworkServiceKind.selfHostedPlaybackBackend,
      allowInsecureSelfHosted: allowInsecure,
    ),
  );
  ref.onDispose(client.close);
  return client;
});

final cloudAccountTokenStoreProvider = Provider<CloudAccountTokenStore>(
  (ref) => SecureCloudAccountTokenStore(),
);

final cloudAccountRepositoryProvider = Provider<CloudAccountRepository>((ref) {
  final repository = CloudAccountRepository(
    tokenStore: ref.read(cloudAccountTokenStoreProvider),
  );
  ref.onDispose(repository.close);
  return repository;
});

final cloudAccountServiceProvider = Provider<CloudAccountService>(
  (ref) => ref.read(cloudAccountRepositoryProvider),
);

final cloudDanmakuServiceProvider = Provider<CloudDanmakuService>(
  (ref) => ref.read(cloudAccountRepositoryProvider),
);

final externalServiceHttpClientProvider = Provider<http.Client>((ref) {
  final client = createNetworkHttpClient(
    NetworkRequestPolicy.forService(NetworkServiceKind.metadataApi),
  );
  ref.onDispose(client.close);
  return client;
});

final externalServiceRepositoryProvider = Provider<ExternalServiceRepository>((
  ref,
) {
  final client = ref.read(externalServiceHttpClientProvider);
  final credentials = ref.read(tmdbCredentialStoreProvider);
  final accountContext = ref.read(_tmdbCredentialAccountContextProvider);
  final builtInToken = _normalizeTmdbAccessToken(
    ref.read(tmdbBuiltInAccessTokenProvider),
  );
  return ExternalServiceRepository(
    client: client,
    tmdbAccessTokenProvider: () async {
      if (builtInToken != null) return builtInToken;
      final snapshot = accountContext.snapshot;
      final token = await credentials.readAccessToken(
        accountId: snapshot.accountId,
      );
      return token != null && accountContext.isCurrent(snapshot) ? token : null;
    },
    onTmdbAccessTokenRejected: (rejectedToken) {
      // A build-time credential is application configuration, not account
      // data. Its rejection must never mutate an account's secure storage.
      if (builtInToken != null) return Future<void>.value();
      final snapshot = accountContext.snapshot;
      return credentials.markRejectedToken(
        accountId: snapshot.accountId,
        rejectedToken: rejectedToken,
      );
    },
  );
});

final danmakuRepositoryProvider = Provider<DanmakuRepository>((ref) {
  final repository = DanmakuRepository(
    officialTokenProvider: () async {
      if (!ref.mounted || !ref.exists(animeControllerProvider)) return null;
      final owner = ref
          .read(animeControllerProvider.notifier)
          ._accountController;
      if (owner == null) return null;
      final token = await owner.officialDanmakuToken();
      return ref.mounted ? token : null;
    },
  );
  ref.onDispose(repository.close);
  return repository;
});

final chineseMetadataRepositoryProvider = Provider<ChineseMetadataRepository>(
  (ref) => ChineseMetadataRepository(
    bangumiRepository: ref.read(bangumiMetadataRepositoryProvider),
  ),
);

final sourceCatalogRepositoryProvider = Provider<SourceCatalogRepository>(
  (ref) => const SourceCatalogRepository(),
);

final m3uSourceAdapterProvider = Provider<M3uSourceAdapter>((ref) {
  final adapter = M3uSourceAdapter();
  ref.onDispose(adapter.close);
  return adapter;
});

final torrentSourceAdapterProvider = Provider<DmhySourceAdapter>((ref) {
  final adapter = DmhySourceAdapter();
  ref.onDispose(adapter.close);
  return adapter;
});

final sourceRuleBridgeProvider = Provider<SourceRuleBridge>((ref) {
  final hydrator = TvBoxXbpqHydrator();
  ref.onDispose(hydrator.close);
  return SourceRuleBridge(xbpqHydrator: hydrator);
});

final mediaDownloadServiceProvider = Provider<MediaDownloadService>((ref) {
  final service = MediaDownloadService();
  ref.onDispose(service.dispose);
  return service;
});

final recommendationClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

final animeControllerProvider =
    AsyncNotifierProvider<AnimeController, AnimeState>(AnimeController.new);

class AnimeState {
  const AnimeState({
    required this.homeFeed,
    this.animeHomeUnavailable = false,
    this.recommendationEpoch = 0,
    this.settings = const PlaybackSettings(),
    this.selectedSubjects = const {},
    this.favorites = const [],
    this.history = const [],
    this.following = const [],
    this.offlineTasks = const [],
    this.imageFavorites = const [],
    this.feedbacks = const [],
    this.profile = const UserProfileSettings(),
    this.accountSession = const LocalAccountSession(),
    this.homePreferences = const HomePreferences(),
    this.appearance = const AppearanceSettings(),
    this.danmaku = const DanmakuSettings(),
    this.misc = const MiscSettings(),
    this.showRestrictedContent = false,
    this.contentRevision = 0,
    this.services = const ExternalServiceSettings(),
    this.rulePlugins = const RulePluginState(),
    this.sourceCatalog = const SourceCatalogState(),
    this.syncStatus = const SyncStatus.localOnly(),
  });

  final AnimeHomeFeed homeFeed;
  final bool animeHomeUnavailable;
  final int recommendationEpoch;
  final PlaybackSettings settings;
  final Map<CatalogDetailKey, AnimeDetailBundle> selectedSubjects;
  final List<LibraryEntry> favorites;
  final List<LibraryEntry> history;
  final List<LibraryEntry> following;
  final List<MediaDownloadTask> offlineTasks;
  final List<LibraryEntry> imageFavorites;
  final List<LocalFeedback> feedbacks;
  final UserProfileSettings profile;
  final LocalAccountSession accountSession;
  final HomePreferences homePreferences;
  final AppearanceSettings appearance;
  final DanmakuSettings danmaku;
  final MiscSettings misc;
  final bool showRestrictedContent;
  final int contentRevision;
  (bool, int) get contentScope => (showRestrictedContent, contentRevision);
  final ExternalServiceSettings services;
  final RulePluginState rulePlugins;
  final SourceCatalogState sourceCatalog;
  final SyncStatus syncStatus;

  AnimeState copyWith({
    AnimeHomeFeed? homeFeed,
    bool? animeHomeUnavailable,
    int? recommendationEpoch,
    PlaybackSettings? settings,
    Map<CatalogDetailKey, AnimeDetailBundle>? selectedSubjects,
    List<LibraryEntry>? favorites,
    List<LibraryEntry>? history,
    List<LibraryEntry>? following,
    List<MediaDownloadTask>? offlineTasks,
    List<LibraryEntry>? imageFavorites,
    List<LocalFeedback>? feedbacks,
    UserProfileSettings? profile,
    LocalAccountSession? accountSession,
    HomePreferences? homePreferences,
    AppearanceSettings? appearance,
    DanmakuSettings? danmaku,
    MiscSettings? misc,
    bool? showRestrictedContent,
    int? contentRevision,
    ExternalServiceSettings? services,
    RulePluginState? rulePlugins,
    SourceCatalogState? sourceCatalog,
    SyncStatus? syncStatus,
  }) {
    return AnimeState(
      homeFeed: homeFeed ?? this.homeFeed,
      animeHomeUnavailable: animeHomeUnavailable ?? this.animeHomeUnavailable,
      recommendationEpoch: recommendationEpoch ?? this.recommendationEpoch,
      settings: settings ?? this.settings,
      selectedSubjects: selectedSubjects ?? this.selectedSubjects,
      favorites: favorites ?? this.favorites,
      history: history ?? this.history,
      following: following ?? this.following,
      offlineTasks: offlineTasks ?? this.offlineTasks,
      imageFavorites: imageFavorites ?? this.imageFavorites,
      feedbacks: feedbacks ?? this.feedbacks,
      profile: profile ?? this.profile,
      accountSession: accountSession ?? this.accountSession,
      homePreferences: homePreferences ?? this.homePreferences,
      appearance: appearance ?? this.appearance,
      danmaku: danmaku ?? this.danmaku,
      misc: misc ?? this.misc,
      showRestrictedContent:
          showRestrictedContent ?? this.showRestrictedContent,
      contentRevision: contentRevision ?? this.contentRevision,
      services: services ?? this.services,
      rulePlugins: rulePlugins ?? this.rulePlugins,
      sourceCatalog: sourceCatalog ?? this.sourceCatalog,
      syncStatus: syncStatus ?? this.syncStatus,
    );
  }
}

/// No account snapshot may be reused after a partially loaded activation.
final class AccountViewUnavailable implements Exception {
  const AccountViewUnavailable();
}

class AnimeController extends AsyncNotifier<AnimeState> {
  static const _settingsBox = 'anime.settings.v2';
  static const _libraryBox = 'anime.library.v2';
  late Box<dynamic> _settings;
  late Box<dynamic> _library;
  late PlaybackLineMemoryStore _playbackLineMemory;
  AnimeRoutePreferences? _animeRoutes;
  AnimePlaybackHistory? _animeHistory;
  PlaybackNetworkMonitor? _animeNetwork;
  AccountController? _accountController;
  SettingsController? _settingsController;
  SourceController? _sourceController;
  DownloadController? _downloadController;
  LibraryController? _libraryController;
  CatalogController? _catalogController;
  RecommendationController? _recommendationController;
  PlaybackDiscoveryController? _playbackDiscoveryController;
  SyncController? _syncController;
  late DateTime Function() _now;
  late RecommendationDailyRotationState _day;
  Future<void>? _openingDay;
  AnimeHomeFeed? _lastCatalogFeed;
  final _refreshShelves = <SubjectContentType, Object>{};
  final _activePlayers = <Object, int>{};
  final _screenChanges = SerialQueue();
  ({int version, CatalogSnapshot? charts})? _pendingHomeRefresh;

  T _ready<T extends Object>(T? controller, String name) =>
      controller ?? (throw StateError('$name尚未准备好'));

  AccountController get _accounts =>
      _accountController ?? (throw const AccountException('应用状态尚未准备好'));
  SettingsController get _settingsDomain => _ready(_settingsController, '应用设置');
  SourceController get _sourceDomain => _ready(_sourceController, '线路与规则');
  DownloadController get _downloadDomain => _ready(_downloadController, '下载管理');
  LibraryController get _libraryDomain => _ready(_libraryController, '媒体库');
  CatalogController get _catalogDomain => _ready(_catalogController, '内容目录');
  RecommendationController get _recommendationDomain =>
      _ready(_recommendationController, '推荐控制器');
  PlaybackDiscoveryController get playbackDiscovery =>
      _ready(_playbackDiscoveryController, '播放发现');
  AnimeRoutePreferences get animeRoutePreferences =>
      _ready(_animeRoutes, '番剧播放偏好');
  AnimePlaybackHistory get animePlaybackHistory =>
      _ready(_animeHistory, '番剧播放统计');

  bool get hasAnimeRouting =>
      _animeRoutes != null &&
      _animeHistory != null &&
      _animeRoutes!.contextVersion == accountContextVersion &&
      _animeHistory!.contextVersion == accountContextVersion &&
      isAccountViewCurrent;
  SyncController get _syncDomain => _ready(_syncController, '同步控制器');

  LocalAccount? get _activeAccount => _accountController?.activeAccount;
  int get accountContextVersion => _accountController?.contextVersion ?? 0;
  bool get hasActivePlayback => _activePlayers.isNotEmpty;
  bool get isAccountViewCurrent => _accountController?.isViewCurrent ?? true;

  bool canAccessSubject(AnimeSubject subject) =>
      _catalogController?.visibility.allows(subject) ??
      (state.value?.showRestrictedContent == true || !subject.isRestricted);

  bool canShowSearchTerm(String term) =>
      _catalogController?.visibility.allowsTerm(term) ??
      ContentVisibility(
        showRestricted: state.value?.showRestrictedContent == true,
      ).allowsTerm(term);

  // Riverpod may retain the previous value alongside an error. Never merge a
  // partial account, a late background result or an old page into that value.
  int _snapshotVersion = 0;
  AnimeState? get _currentSnapshot =>
      ref.mounted &&
          _snapshotVersion == accountContextVersion &&
          !state.hasError
      ? state.value
      : null;

  bool allowsRecentRoute(
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine line,
  ) =>
      (_playbackDiscoveryController?.allowsRecentRoute(
            subject,
            episode,
            line,
          ) ??
          true) &&
      (animeChoiceFor(subject, episode)?.matchesPreferred(line) ?? true);

  Object? get playbackCacheScope => _playbackDiscoveryController?.cacheScope;

  bool get supportsAnimeProbes =>
      _playbackDiscoveryController != null && isAccountViewCurrent;

  void invalidateAnimeWarmups() =>
      _playbackDiscoveryController?.invalidateWarmupsForNetwork();

  /// A confirmed prefetch can open directly from the detail page. Share the
  /// same coarse network state with the player so that choice can already
  /// use this network's history. Startup never waits for platform I/O.
  PlaybackNetworkMonitor? watchAnimeNetwork() {
    if (!hasAnimeRouting) return null;
    final existing = _animeNetwork;
    if (existing != null) return existing;
    final monitor = _animeNetwork = PlaybackNetworkMonitor();
    Object? previous;
    monitor.addListener(() {
      if (!identical(_animeNetwork, monitor)) return;
      final changed = previous != null && previous != monitor.key;
      previous = monitor.key;
      if (changed) {
        invalidateAnimeWarmups();
        LocalRouteRanker.instance.invalidateAnimeNetwork();
      }
      animePlaybackHistory.setNetwork(monitor.kind, changed: changed);
    });
    unawaited(monitor.start());
    return monitor;
  }

  PlaybackInventoryScope get playbackInventoryScope =>
      (accountContextVersion, _playbackDiscoveryController?.inventoryScope);

  bool isAccountContextCurrent(int version) =>
      _accountController?.isContextCurrent(version) ?? version == 0;

  @override
  Future<AnimeState> build() async {
    final boxes = await Future.wait<Box<dynamic>>([
      Hive.openBox<dynamic>(_settingsBox),
      Hive.openBox<dynamic>(_libraryBox),
      Hive.openBox<dynamic>(LocalAccountRepository.boxName),
    ]);
    _settings = boxes[0];
    _library = boxes[1];
    final settingsStore = HiveStore(_settings);
    final libraryStore = HiveStore(_library);
    ref.read(mediaDownloadServiceProvider).locations?.attach(libraryStore);
    _playbackLineMemory = PlaybackLineMemoryStore(_settings);
    _animeRoutes = AnimeRoutePreferences(_settings);
    _animeHistory = AnimePlaybackHistory(_settings);
    _now = ref.read(recommendationClockProvider);
    _recommendationController = RecommendationController(
      clock: _now,
      store: _HiveRecommendationEventStore(_library),
    );
    await LocalIdentityMigration(settings: _settings, library: _library).run();
    LocalRouteRanker.instance.loadFromSettings(_settings);
    final cloudService = ref.read(cloudAccountServiceProvider);
    final CloudSyncTransport? cloudTransport =
        cloudService is CloudSyncTransport
        ? cloudService as CloudSyncTransport
        : null;
    _accountController = AccountController(
      cloudService: cloudService,
      localRepository: LocalAccountRepository(boxes[2]),
      settings: _settings,
      library: _library,
      bangumiCredentialStore: ref.read(bangumiCredentialStoreProvider),
      tmdbCredentialStore: ref.read(tmdbCredentialStoreProvider),
      activateScope: _applyAccountScope,
      onActivationFailure: (stack) {
        if (ref.mounted) {
          state = AsyncError(const AccountViewUnavailable(), stack);
        }
      },
      quiesceDownloads: _quiesceDownloadsForAccountChange,
      readOwnedDownloads: _readAccountOwnedDownloads,
      cancelDownload: (accountId, taskId) {
        final controller = _downloadController;
        if (controller == null) {
          ref.read(mediaDownloadServiceProvider).cancel(taskId);
          return;
        }
        controller.cancelOwnedDownload(accountId, taskId);
      },
      deleteDownloadFile: (path) =>
          ref.read(mediaDownloadServiceProvider).deleteFiles([path]),
      selectCredentialContext: _selectCredentialAccountContext,
      publishSession: _publishAccountSession,
      publishProfile: _publishAccountProfile,
      searchHistoryStore: ref.read(searchHistoryStoreProvider),
    );
    final accountBootstrap = await _accounts.initialize();
    _settingsController = SettingsController(
      storage: settingsStore,
      publishSnapshot: _publishSettingsSnapshot,
      applyKeepScreenOn: (enabled) => _screenChanges.run(() async {
        await WakelockPlus.toggle(
          enable: enabled && _activePlayers.isNotEmpty,
        ).onError((_, _) {});
      }),
      onExternalServicesChanged: _handleExternalServicesChanged,
      syncPlayback: (accountId, contextVersion, settings) =>
          _syncController?.enqueuePlaybackSettings(
            accountId: accountId,
            contextVersion: contextVersion,
            settings: settings,
          ) ??
          Future<bool>.value(false),
      syncAppearance: (accountId, contextVersion, settings) =>
          _syncController?.enqueueAppearance(
            accountId: accountId,
            contextVersion: contextVersion,
            settings: settings,
          ) ??
          Future<bool>.value(false),
    );
    _sourceController = SourceController(
      isContextCurrent: _accounts.isContextCurrent,
      storage: settingsStore,
      catalogRepository: ref.read(sourceCatalogRepositoryProvider),
      sourceRuleBridge: ref.read(sourceRuleBridgeProvider),
      publishSnapshot: _publishSourceSnapshot,
      communitySubscriptions: ref.read(
        bundledCommunitySubscriptionRepositoryProvider,
      ),
      resolveBootstrapEndpoint: () =>
          _settingsDomain.snapshot.services.activeBackendUri?.toString(),
      bootstrapHttpClient: () =>
          _playbackBackendClient(_settingsDomain.snapshot.services),
    );
    _downloadController = DownloadController(
      canAccessSubject: canAccessSubject,
      storage: libraryStore,
      service: ref.read(mediaDownloadServiceProvider),
      networkCheck: checksDownloadNetwork
          ? ref.read(unmeteredNetworkCheckerProvider)
          : null,
      networkChanges: checksDownloadNetwork ? downloadNetworkChanges : null,
      wifiOnly: () => _settingsDomain.snapshot.misc.wifiOnlyCache,
      resolveLines:
          (
            subject,
            episode, {
            RulePlaybackCancellationToken? cancellationToken,
          }) => playbackDiscovery.downloadLinesForEpisode(
            subject,
            episode,
            cancellationToken: cancellationToken,
          ),
      publishSnapshot: _publishDownloadSnapshot,
    );
    _syncController = SyncController(
      isContextCurrent: _accounts.isContextCurrent,
      cloudTransport: cloudTransport,
      storage: settingsStore,
      readLocalSnapshot: _readSyncLocalSnapshot,
      applyRecord: _applyCloudSyncRecord,
      applyLibraryRecords: (records) =>
          _libraryDomain.applyRemoteRecords(records),
      publishStatus: _publishSyncStatus,
    );
    _libraryController = _syncDomain.createLibrary(
      storage: libraryStore,
      publishSnapshot: _publishLibrarySnapshot,
    );
    final playbackResolver = ref.read(rulePlaybackResolverProvider);
    _playbackDiscoveryController = PlaybackDiscoveryController(
      canAccessSubject: canAccessSubject,
      animeOrder: (subject, episode) => hasAnimeRouting
          ? AnimeRouteOrder.forEpisode(
              subject: subject,
              episode: episode,
              preferences: animeRoutePreferences,
              history: animePlaybackHistory,
              rememberLine: state.value?.settings.rememberLine ?? true,
            )
          : null,
      backendRepository: _backendPlaybackRepositoryFor,
      ruleRepository: _rulePlaybackRepositoryFor,
      verifyLine:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) => playbackResolver.verifyPlaybackLine(
            line: line,
            enrichMetadata: enrichMetadata,
            forceRefresh: forceRefresh,
            cancellationToken: cancellationToken,
          ),
      isContextCurrent: _accounts.isContextCurrent,
      clearRuleRuntimeCaches: playbackResolver.resetExecutionScope,
      mediaLibrary: ref.read(mediaLibraryAdapterProvider),
      createStartupProbeClient: createTrustedMediaProbeHttpClient,
    );
    final bangumiRepository = ref.read(bangumiMetadataRepositoryProvider);
    _catalogController = CatalogController(
      storage: libraryStore,
      now: _now,
      publishSnapshot: _publishCatalogSnapshot,
      visibleLibrary: () sync* {
        final current = _currentSnapshot;
        if (current == null) return;
        yield* current.homeFeed.visiblePicks;
        for (final rows in [
          current.history,
          current.favorites,
          current.following,
          current.imageFavorites,
        ]) {
          yield* rows.map((row) => row.subject);
        }
        yield* current.offlineTasks.map((row) => row.subject);
        yield* current.feedbacks
            .map((row) => row.subject)
            .whereType<AnimeSubject>();
      },
      search: (query, settings, scope) async {
        final repository = _backendCatalogRepositoryFor(settings);
        if (repository == null) throw StateError('片库服务未连接');
        return repository.search(query, scope: scope);
      },
      loadHome: (type, settings) async {
        final repository = _backendCatalogRepositoryFor(settings);
        return repository == null ? const [] : repository.home(type);
      },
      loadCandidates: (type, settings) async {
        final repository = _backendCatalogRepositoryFor(settings);
        return repository == null
            ? const <CatalogCandidate>[]
            : repository.homeCandidates(type);
      },
      loadSchedule: () => bangumiRepository.withPublicCatalogFallback(
        () => bangumiRepository.weeklySchedule(strict: true),
        _backendCatalogRepositoryFor(
          _settingsDomain.snapshot.services,
        )?.weeklySchedule,
        preferRelay: true,
      ),
      loadRecommendationPage: (query, settings, cursor) async =>
          await _backendCatalogRepositoryFor(
            settings,
          )?.queryRecommendationPage(query, cursor: cursor) ??
          const CatalogPageResult(subjects: []),
      loadQuery: (query, settings, cursor) async {
        if (query.contentType == SubjectContentType.anime) {
          final backend = _backendCatalogRepositoryFor(settings);
          return bangumiRepository.withPublicCatalogFallback(
            () => bangumiRepository.queryCatalog(query, cursor: cursor),
            backend == null
                ? null
                : () => backend.queryAnimeCatalog(query, cursor: cursor),
            preferRelay: true,
          );
        }
        final repository = _backendCatalogRepositoryFor(settings);
        if (repository == null) throw StateError('片库服务未连接');
        return repository.queryCatalog(query, cursor: cursor);
      },
      loadDetail: (subject, settings) async {
        final repository = _backendCatalogRepositoryFor(settings);
        return await repository?.detail(
              subject,
              visibility: _catalogDomain.visibility,
              bangumi: settings.mediaMetadataEnabled && settings.bangumiEnabled
                  ? bangumiRepository
                  : null,
            ) ??
            _fallbackDetail(subject);
      },
      enrichDetail: (bundle, _) => _enrichSparseDetail(bundle),
      prefetchPlayback: (subject, episodes) {
        if (_settingsDomain.snapshot.playback.rememberLine) {
          if (usesAnimePlaybackPolicy(subject) &&
              hasAnimeRouting &&
              animePlaybackHistory.enabled &&
              animePlaybackHistory.entryCount > 0) {
            watchAnimeNetwork();
          }
          playbackDiscovery.prefetchPlayback(subject, episodes);
        }
      },
    );
    final activation = AccountScopeActivation(
      account: accountBootstrap.activeAccount,
      session: accountBootstrap.session,
      contextVersion: _accounts.contextVersion,
    );
    var bootstrapCancelled = false;
    ref.onDispose(() {
      bootstrapCancelled = true;
      if (_activePlayers.isNotEmpty) {
        _activePlayers.clear();
        _refreshPlaybackScreen();
      }
      _pendingHomeRefresh = null;
      _sourceController?.dispose();
      _downloadController?.dispose();
      _libraryController?.dispose();
      _catalogController?.dispose();
      _recommendationController?.dispose();
      _playbackDiscoveryController?.dispose();
      _animeNetwork?.dispose();
      _animeNetwork = null;
      _animeRoutes?.dispose();
      _animeHistory?.dispose();
      _syncController?.dispose();
    });
    final initialState = await _loadAccount(activation);
    if (ref.mounted) {
      _snapshotVersion = activation.contextVersion;
      final lifecycle = AppLifecycleListener(
        onResume: () {
          unawaited(_prepareDay());
        },
      );
      ref.onDispose(lifecycle.dispose);
    }
    // Let the provider publish the restored snapshot before background work
    // can notify listeners. Both a switch and disposal retire this bootstrap.
    unawaited(
      Future<void>.delayed(Duration.zero, () {
        if (!bootstrapCancelled) return _startAccount(activation);
      }),
    );
    return initialState;
  }

  Future<void> retryAnimeHome() async {
    if (!_currentCatalog) return;
    await _catalogDomain.refreshAnimeHome();
  }

  Future<void> refreshHome() async {
    if (!_currentCatalog) return;
    final catalog = _catalogDomain;
    final version = accountContextVersion;
    if (!_day.isReadyAt(_now())) {
      await openRecommendations();
      return;
    }
    final prior = _day;
    await catalog.refreshHome();
    if (ref.mounted &&
        identical(_day, prior) &&
        isAccountContextCurrent(version)) {
      rotateRecommendations();
    }
  }

  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) => _catalogDomain.search(keyword, scope: scope);

  Future<SourceAdapterBatch<TorrentResource>> searchTorrentResources(
    String keyword,
  ) async {
    final query = keyword.trim();
    final visibility = _catalogController?.visibility;
    if (query.isEmpty || !canShowSearchTerm(query)) {
      return const SourceAdapterBatch<TorrentResource>();
    }
    final sourceCatalog =
        state.value?.sourceCatalog ?? const SourceCatalogState();
    final batch = await ref
        .read(torrentSourceAdapterProvider)
        .search(sources: sourceCatalog.sources, query: query, limit: 36);
    if (!ref.mounted ||
        !identical(visibility, _catalogController?.visibility)) {
      return const SourceAdapterBatch<TorrentResource>();
    }
    if (state.value?.showRestrictedContent == true) return batch;
    return SourceAdapterBatch(
      items: batch.items
          .where(
            (item) =>
                canShowSearchTerm(item.title) &&
                !ContentClassification.label(item.category) &&
                !ContentClassification.label(item.sourceName),
          )
          .toList(growable: false),
      failures: batch.failures,
    );
  }

  Future<List<AnimeSubject>> categorySubjects(String name) =>
      _catalogDomain.categorySubjects(name);

  Future<List<AnimeSubject>> tagSubjects(String name) =>
      _catalogDomain.tagSubjects(name);

  Future<List<AnimeSubject>> discoverSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) => _catalogSubjects(
    SubjectContentType.anime,
    sort: sort,
    waitForRefresh: waitForRefresh,
  );

  Future<List<AnimeSubject>> seriesSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) => _catalogSubjects(
    SubjectContentType.series,
    sort: sort,
    waitForRefresh: waitForRefresh,
  );

  Future<List<AnimeSubject>> movieSubjects({
    bool waitForRefresh = false,
    CatalogSortMode sort = CatalogSortMode.recommended,
  }) => _catalogSubjects(
    SubjectContentType.movie,
    sort: sort,
    waitForRefresh: waitForRefresh,
  );

  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) => _catalogDomain.queryCatalog(query, cursor: cursor);

  Future<Map<int, List<AnimeSubject>>> weeklySchedule() =>
      _catalogDomain.weeklySchedule();

  /// The unified backend only ships subject + episodes today. Characters,
  /// staff, recommendations and tags come straight from the public metadata
  /// services; failures leave the base bundle untouched.
  Future<AnimeDetailBundle> _enrichSparseDetail(
    AnimeDetailBundle bundle,
  ) async {
    if (bundle.characters.isNotEmpty ||
        bundle.staff.isNotEmpty ||
        bundle.recommendations.isNotEmpty) {
      return bundle;
    }
    final subject = bundle.subject;
    try {
      AnimeDetailBundle? rich;
      if (subject.source == 'bangumi' && subject.id > 0) {
        final backend = _backendCatalogRepositoryFor(
          _settingsDomain.snapshot.services,
        );
        rich =
            await (backend?.enrichAnimeDetail(bundle) ??
                ref
                    .read(bangumiMetadataRepositoryProvider)
                    .enrichPublicDetail(bundle));
      } else if (subject.source.startsWith('tmdb')) {
        rich = await ref
            .read(externalServiceRepositoryProvider)
            .tmdbDetail(subject)
            .timeout(const Duration(seconds: 14));
      }
      if (rich == null || identical(rich, bundle)) return bundle;
      final baseSummary = subject.summary.trim();
      final richSummary = rich.subject.summary.trim();
      return AnimeDetailBundle(
        subject: subject.copyWith(
          restrictedContent: rich.subject.isRestricted,
          summary:
              (baseSummary.isEmpty || baseSummary.startsWith('暂无')) &&
                  richSummary.isNotEmpty
              ? richSummary
              : subject.summary,
          categories: subject.categories.isEmpty
              ? rich.subject.categories
              : subject.categories,
          tags: subject.tags.isEmpty ? rich.subject.tags : subject.tags,
        ),
        // Only Bangumi enrichment supplies provider episode identities.
        // Never let descriptive metadata stand in for catalogue rows.
        episodes: subject.source == 'bangumi' && bundle.episodes.isEmpty
            ? rich.episodes
            : bundle.episodes,
        characters: rich.characters,
        staff: rich.staff,
        recommendations: rich.recommendations,
        watchLinks: bundle.watchLinks.isNotEmpty
            ? bundle.watchLinks
            : rich.watchLinks,
      );
    } on Exception {
      return bundle;
    }
  }

  Future<AnimeDetailBundle> detail(AnimeSubject subject) =>
      _catalogDomain.detail(subject);

  Future<void>? pendingDetailMetadata(AnimeSubject subject) =>
      _catalogController?.pendingDetailMetadata(subject);

  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => playbackDiscovery.linesForEpisode(
    subject,
    episode,
    preferredProviderId: _episodeProvider(subject, episode),
    cancellationToken: cancellationToken,
  );

  /// An explicit retry must be able to replace an expired URL without
  /// clearing the inventory or interrupting the stream that's playing.
  Future<List<PlaybackLine>> refreshAnimePreference(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required RulePlaybackCancellationToken cancellationToken,
  }) {
    if (animeChoiceFor(subject, episode)?.hasPreference != true ||
        episode.subjectId != subject.id) {
      return Future.value(const []);
    }
    return playbackDiscovery.refreshAnimePreference(
      subject,
      episode,
      preferredProviderId: _episodeProvider(subject, episode),
      cancellationToken: cancellationToken,
    );
  }

  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => playbackDiscovery.verifyPlaybackLine(
    line,
    enrichMetadata: enrichMetadata,
    forceRefresh: forceRefresh,
    cancellationToken: cancellationToken,
  );

  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => playbackDiscovery.linesForEpisodeMode(
    subject,
    episode,
    expandAll: expandAll,
    preferredProviderId: _episodeProvider(subject, episode),
    cancellationToken: cancellationToken,
  );

  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    final rememberLine = state.value?.settings.rememberLine ?? true;
    if (!rememberLine) return null;
    final choice = animeChoiceFor(subject, episode);
    final preferred = LocalRouteRanker.instance.preferredProvider(
      choice != null && (choice.hasPreference || choice.hasMemory)
          ? choice.preferredProviderId
          : preferredProviderId ??
                _playbackLineMemory.preferredProviderFor(subject),
    );
    final line = playbackDiscovery.prefetchedLineForEpisode(
      subject,
      episode,
      preferredProviderId: preferred,
      minValidity: minValidity,
    );
    return line != null && (choice?.matchesPreferred(line) ?? true)
        ? line
        : null;
  }

  // History normally gives private libraries and the last successful source
  // a head start. A cached public route must not bypass either preference.
  PlaybackLine? prefetchedLineForHistory(
    AnimeSubject subject,
    AnimeEpisode episode,
  ) {
    if (ref.read(mediaLibraryAdapterProvider)?.mayHaveLibraries == true) {
      return null;
    }
    final line = prefetchedLineForEpisode(subject, episode);
    if (line == null || !line.clientVerified) return null;
    final preferred = _episodeProvider(subject, episode);
    return preferred == null || line.providerId == preferred ? line : null;
  }

  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) {
    if (!(state.value?.settings.rememberLine ?? true)) return null;
    final bundle = playbackDiscovery.prefetchedWarmupBundleForEpisode(
      subject,
      episode,
      minValidity: minValidity,
    );
    if (bundle == null) return null;
    final choice = animeChoiceFor(subject, episode);
    return (choice?.matchesPreferred(bundle.primary) ?? true) ? bundle : null;
  }

  AnimeRouteChoice? animeChoiceFor(AnimeSubject subject, AnimeEpisode episode) {
    if (!hasAnimeRouting || !usesAnimePlaybackPolicy(subject)) {
      return null;
    }
    return animeRoutePreferences.choiceFor(
      subject,
      episode,
      rememberLine: state.value?.settings.rememberLine ?? true,
    );
  }

  String? _episodeProvider(AnimeSubject subject, AnimeEpisode episode) {
    final choice = animeChoiceFor(subject, episode);
    if (choice != null && (choice.hasPreference || choice.hasMemory)) {
      // An old provider-only memory cannot narrow a new explicit search.
      return LocalRouteRanker.instance.preferredProvider(
        choice.preferredProviderId,
      );
    }
    return rememberedPlaybackProvider(subject);
  }

  Future<void> resetAnimeRouteFor(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required int expectedContextVersion,
  }) async {
    if (!hasAnimeRouting ||
        !isAccountContextCurrent(expectedContextVersion) ||
        !usesAnimePlaybackPolicy(subject)) {
      return;
    }
    await Future.wait([
      animeRoutePreferences.resetForSubject(
        subject: subject,
        episode: episode,
        expectedContextVersion: expectedContextVersion,
      ),
      _playbackLineMemory.forgetSubject(
        subject,
        expectedContextVersion: expectedContextVersion,
      ),
    ]);
  }

  String? rememberedPlaybackProvider(AnimeSubject subject) {
    if (!(state.value?.settings.rememberLine ?? true)) return null;
    return LocalRouteRanker.instance.preferredProvider(
      _playbackLineMemory.preferredProviderFor(subject),
    );
  }

  Future<void> rememberPlaybackProvider({
    required AnimeSubject subject,
    required PlaybackLine line,
    required int expectedAccountContextVersion,
  }) {
    if (!(state.value?.settings.rememberLine ?? true) ||
        LocalRouteRanker.instance.avoidForAutoplay(line)) {
      return Future<void>.value();
    }
    return _playbackLineMemory.rememberSuccessfulProvider(
      subject: subject,
      line: line,
      expectedContextVersion: expectedAccountContextVersion,
    );
  }

  Future<void> prefetchPlaybackForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    if (!(state.value?.settings.rememberLine ?? true)) {
      return Future<void>.value();
    }
    final choice = animeChoiceFor(subject, episode);
    return playbackDiscovery.prefetchPlaybackForEpisode(
      subject,
      episode,
      preferredProviderId:
          choice != null && (choice.hasPreference || choice.hasMemory)
          ? choice.preferredProviderId
          : preferredProviderId,
      forceRefresh: forceRefresh,
      cancellationToken: cancellationToken,
    );
  }

  Future<List<PlaybackLine>> prepareSingleBackupForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required PlaybackLine currentLine,
    RulePlaybackCancellationToken? cancellationToken,
  }) => playbackDiscovery.prepareSingleBackupForEpisode(
    subject,
    episode,
    currentLine: currentLine,
    cancellationToken: cancellationToken,
  );
  ZelunaBackendCatalogRepository? _backendCatalogRepositoryFor(
    ExternalServiceSettings services,
  ) {
    if (services.activeBackendUri == null) return null;
    return ZelunaBackendCatalogRepository(
      baseUrl: services.playbackBackendEndpoint,
      client: _playbackBackendClient(services),
      service: services.backendService,
      allowInsecureSelfHosted: services.allowInsecurePlaybackBackend,
    );
  }

  PlaybackSourceRepository? _backendPlaybackRepositoryFor(
    ExternalServiceSettings services,
  ) {
    if (services.activeBackendUri == null) return null;
    return ZelunaBackendPlaybackRepository(
      baseUrl: services.playbackBackendEndpoint,
      client: _playbackBackendClient(services),
      service: services.backendService,
      allowInsecureSelfHosted: services.allowInsecurePlaybackBackend,
    );
  }

  AnimeDetailBundle _fallbackDetail(AnimeSubject subject) =>
      CatalogOfflineDetail(subject);

  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => playbackDiscovery.lineUpdatesForEpisode(
    subject,
    episode,
    cancellationToken: cancellationToken,
  );

  Future<DanmakuTimeline> danmakuTimelineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool forceRefresh = false,
  }) async {
    if (!isAccountViewCurrent) return const DanmakuTimeline();
    final version = accountContextVersion;
    final services = state.value?.services ?? const ExternalServiceSettings();
    final timeline = await ref
        .read(danmakuRepositoryProvider)
        .timelineForEpisode(
          subject,
          episode,
          services,
          forceRefresh: forceRefresh,
        );
    return version == accountContextVersion
        ? timeline
        : const DanmakuTimeline();
  }

  DanmakuCloudController get _danmakuCloud => DanmakuCloudController(
    service: ref.read(cloudDanmakuServiceProvider),
    repository: ref.read(danmakuRepositoryProvider),
    activeAccount: () => _activeAccount,
    contextVersion: () => accountContextVersion,
    ensureContext: _accounts.ensureContext,
  );
  Future<DanmakuComment> publishDanmaku({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required Duration position,
    required String text,
  }) async {
    _requireAccountView();
    return _danmakuCloud.publish(
      subject: subject,
      episode: episode,
      position: position,
      text: text,
    );
  }

  Future<void> deleteDanmaku(DanmakuComment comment) async {
    _requireAccountView();
    await _danmakuCloud.delete(comment);
  }

  void _requireAccountView() {
    if (!isAccountViewCurrent) {
      throw const AccountException('账号正在切换，请稍后重试');
    }
  }

  Future<void> registerAccount({
    required String email,
    required String nickname,
    required String password,
    required String verificationCode,
  }) => _accounts.register(
    email: email,
    nickname: nickname,
    password: password,
    verificationCode: verificationCode,
  );

  Future<void> requestRegistrationCode(String email) =>
      _accounts.requestRegistrationCode(email);

  Future<void> requestPasswordResetCode(String email) =>
      _accounts.requestPasswordResetCode(email);

  Future<void> resetAccountPassword({
    required String email,
    required String verificationCode,
    required String newPassword,
  }) => _accounts.resetPassword(
    email: email,
    verificationCode: verificationCode,
    newPassword: newPassword,
  );

  Future<void> loginAccount({
    required String email,
    required String password,
  }) => _accounts.login(email: email, password: password);

  Future<void> signOutAccount() => _accounts.signOut();

  Future<void> retryAccountActivation() => _accounts.retryActivation();

  Future<void> changeAccountPassword({
    required String currentPassword,
    required String newPassword,
  }) => _accounts.changePassword(
    currentPassword: currentPassword,
    newPassword: newPassword,
  );

  Future<void> deleteCurrentAccount({required String password}) =>
      _accounts.deleteCurrent(password: password);

  Future<Uint8List> exportCurrentAccountData() => _accounts.exportAccountData();

  Future<AccountDeletionSchedule> requestCloudAccountDeletion({
    required String password,
  }) => _accounts.requestCloudAccountDeletion(password: password);

  Future<void> cancelCloudAccountDeletionAndLogin({
    required String email,
    required String password,
  }) => _accounts.cancelCloudAccountDeletionAndLogin(
    email: email,
    password: password,
  );

  Future<void> retryPendingAccountCleanup() => _accounts.retryPendingCleanup();

  Future<void> _editSettings(Future<void> Function() change) async {
    _requireAccountView();
    await change();
  }

  Future<void> updateSettings(PlaybackSettings settings) =>
      _editSettings(() => _savePlayback(settings, remote: false));

  Future<void> _savePlayback(
    PlaybackSettings settings, {
    required bool remote,
  }) async {
    final version = accountContextVersion;
    if (remote) {
      await _settingsDomain.applyRemotePlayback(settings);
    } else {
      await _settingsDomain.updatePlayback(settings);
    }
    if (settings.rememberLine || !isAccountContextCurrent(version)) return;
    await _playbackLineMemory.clearForCurrentAccount(
      expectedContextVersion: version,
    );
    await _animeRoutes?.clearForCurrentAccount(expectedContextVersion: version);
    if (isAccountContextCurrent(version)) {
      _playbackDiscoveryController?.clearCaches();
    }
  }

  Future<void> updateProfile(UserProfileSettings profile) =>
      _accounts.updateProfile(profile);

  Future<void> updateHomePreferences(HomePreferences preferences) =>
      _editSettings(() => _settingsDomain.updateHomePreferences(preferences));

  Future<void> resetRecommendationPreferences() async {
    if (!_currentCatalog) return;
    final contextVersion = accountContextVersion;
    await _recommendationDomain.clearForCurrentAccount(
      expectedContextVersion: contextVersion,
    );
    if (!isAccountContextCurrent(contextVersion)) return;
    _replaceDay();
  }

  Future<void> markRecommendationNotInterested(AnimeSubject subject) async {
    if (!_currentCatalog || !_personalizedRecommendationsEnabled) return;
    final contextVersion = accountContextVersion;
    await _recordRecommendationEvent(
      RecommendationEventType.notInterested,
      subject,
      id: 'recommendation:not-interested:${canonicalWorkKey(subject)}',
      expectedContextVersion: contextVersion,
    );
    if (!isAccountContextCurrent(contextVersion) ||
        !_personalizedRecommendationsEnabled) {
      return;
    }
    final now = _now();
    if (!_day.isReadyAt(now)) {
      await _prepareDay();
    } else {
      _acceptDay(
        _day.dismiss(subject, _effectiveRecommendations(now).profile, now),
        impression: null,
      );
    }
  }

  void rotateRecommendations() {
    if (!_currentCatalog) return;
    if (_day.isReadyAt(_now())) {
      _choose(_catalogDomain.snapshot, only: 'home');
    } else {
      unawaited(openRecommendations());
    }
  }

  Future<void> recordRecommendationFirstFrame(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {
    final expected = expectedAccountContextVersion ?? accountContextVersion;
    if (!isAccountContextCurrent(expected)) return;
    try {
      await _libraryDomain.addHistory(
        subject,
        episode,
        expectedContextVersion: expected,
      );
    } catch (_) {
      // The player dispatches this without waiting. A failed first-frame
      // write can be recovered by its next qualified playback checkpoint.
      return;
    }
    await _recordPlaybackRecommendation(
      RecommendationEventType.firstFrame,
      subject,
      episode,
      expectedContextVersion: expected,
    );
  }

  Future<void> recordRecommendationEffectiveWatch(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) => _recordPlaybackRecommendation(
    RecommendationEventType.effectiveWatch,
    subject,
    episode,
    expectedContextVersion:
        expectedAccountContextVersion ?? accountContextVersion,
  );

  Future<void> recordRecommendationCompleted(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) => _recordPlaybackRecommendation(
    RecommendationEventType.completed,
    subject,
    episode,
    expectedContextVersion:
        expectedAccountContextVersion ?? accountContextVersion,
  );

  Future<void> updateAppearance(AppearanceSettings settings) =>
      _editSettings(() => _settingsDomain.updateAppearance(settings));

  Future<void> updateDanmaku(DanmakuSettings settings) =>
      _editSettings(() => _settingsDomain.updateDanmaku(settings));

  Future<void> updateMisc(MiscSettings settings) =>
      _editSettings(() => _settingsDomain.updateMisc(settings));

  Future<void> setShowRestrictedContent(bool value) =>
      _editSettings(() => _settingsDomain.setShowRestrictedContent(value));

  Future<void> updateServices(ExternalServiceSettings settings) =>
      _editSettings(() => _settingsDomain.updateServices(settings));

  http.Client _playbackBackendClient(ExternalServiceSettings settings) {
    if (!settings.playbackBackendSelfHosted) {
      return ref.read(zelunaBackendHttpClientProvider);
    }
    return ref.read(
      selfHostedBackendHttpClientProvider(
        settings.allowInsecurePlaybackBackend,
      ),
    );
  }

  void handleBangumiCredentialChanged() {
    _playbackDiscoveryController?.clearCaches();
    ref.read(bangumiMetadataRepositoryProvider).resetAccessTokenState();
    ref.read(chineseMetadataRepositoryProvider).clearMemoryCache();
    _catalogController?.clearDetailCache();
  }

  Future<void> handleTmdbCredentialChanged() async {
    ref.read(externalServiceRepositoryProvider).resetTmdbAccessTokenState();
    await _catalogDomain.invalidateTmdbCredential();
  }

  Future<void> invalidateMetadataCache(String kind) async {
    final type = SubjectContentType.values
        .where((t) => t.name == kind)
        .firstOrNull;
    if (type != null) _refreshShelves[type] = Object();
    await _catalogDomain.invalidateMetadataCache(kind);
  }

  Future<void> installRulePlugin(String id) =>
      _sourceDomain.installRulePlugin(id);

  Future<void> uninstallRulePlugin(String id) =>
      _sourceDomain.uninstallRulePlugin(id);

  Future<void> toggleRulePlugin(String id, bool enabled) =>
      _sourceDomain.toggleRulePlugin(id, enabled);

  Future<bool> approveRulePluginPermissionsAndEnable(
    String id, {
    required String expectedDigest,
    required int expectedAccountContextVersion,
  }) => _sourceDomain.approveRulePluginPermissionsAndEnable(
    id,
    expectedDigest: expectedDigest,
    expectedAccountContextVersion: expectedAccountContextVersion,
  );

  Future<void> setInstalledRulePluginsEnabled(
    Iterable<String> ids,
    bool enabled,
  ) => _sourceDomain.setInstalledRulePluginsEnabled(ids, enabled);

  Future<RuleRepositoryRefreshResult> refreshRuleRepositories() =>
      _sourceDomain.refreshRuleRepositories();

  Future<bool> refreshManagedCommunityRules() =>
      _sourceDomain.refreshManagedCommunityRules();

  Future<List<RuleHealthProbeResult>> probeEnabledRulePlugins({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) => _sourceDomain.probeEnabledRulePlugins(
    timeout: timeout,
    concurrency: concurrency,
  );

  Future<int> disableFailedRulePlugins(
    Iterable<RuleHealthProbeResult> results,
  ) => _sourceDomain.disableFailedRulePlugins(results);

  void cancelRuleHealthProbe() => _sourceDomain.cancelRuleHealthProbe();

  Future<void> setAllInstalledRulePluginsEnabled(bool enabled) =>
      _sourceDomain.setAllInstalledRulePluginsEnabled(enabled);

  Future<void> resetRulePlugins() => _sourceDomain.resetRulePlugins();

  Future<RuleImportResult> importRuleRepositoryUrl(String url) =>
      _sourceDomain.importRuleRepositoryUrl(url);

  Future<RuleImportResult> importRuleRepositoryText(String text) =>
      _sourceDomain.importRuleRepositoryText(text);

  Future<RuleImportResult> importSelectedRulePlugins({
    required String repositoryName,
    required List<RulePlugin> rules,
    String sourceUrl = '',
    bool enable = false,
    bool isComplete = true,
  }) => _sourceDomain.importSelectedRulePlugins(
    repositoryName: repositoryName,
    rules: rules,
    sourceUrl: sourceUrl,
    enable: enable,
    isComplete: isComplete,
  );

  Future<void> toggleVideoSource(String id, bool enabled) =>
      _sourceDomain.toggleVideoSource(id, enabled);

  Future<void> setVideoSourcesEnabled(Iterable<String> ids, bool enabled) =>
      _sourceDomain.setVideoSourcesEnabled(ids, enabled);

  RulePluginRepository _ruleRepositoryFor(RulePluginState value) =>
      _sourceController?.repositoryFor(value) ??
      RulePluginRepository(extraRules: value.customRules);

  PlaybackSourceRepository _rulePlaybackRepositoryFor(RulePluginState value) =>
      RulePlaybackSourceRepository(
        repository: _ruleRepositoryFor(value),
        ruleState: value,
        resolver: ref.read(rulePlaybackResolverProvider),
        settings: _settings,
      );

  void _refreshPlaybackScreen() {
    final settings = _settingsController;
    if (settings != null && settings.isLoaded) {
      unawaited(settings.applyRuntimeEffects().onError((_, _) {}));
    }
  }

  /// Continue publishing history and writing checkpoints while the full
  /// player covers home. The last player folds progress into the legacy
  /// list and rebuilds recommendations once for the account that owns it.
  Future<void> Function() beginPlaybackSession() {
    final owner = Object();
    final version = accountContextVersion;
    _activePlayers[owner] = version;
    if (_activePlayers.length == 1) _refreshPlaybackScreen();
    return () async {
      if (_activePlayers.remove(owner) == null) return;
      if (_activePlayers.isEmpty) _refreshPlaybackScreen();
      if (!ref.mounted ||
          !isAccountContextCurrent(version) ||
          _activePlayers.containsValue(version)) {
        return;
      }
      // Private player observers are gone. The shared observer still
      // receives route changes while the detail page is visible.
      _animeHistory?.setNetwork(_animeNetwork?.kind ?? 'unknown');
      final pending = _pendingHomeRefresh;
      if (pending != null && pending.version == version) {
        _pendingHomeRefresh = null;
        if (pending.charts case final charts?) {
          _choose(charts);
        } else {
          _publishLibraryHome();
          unawaited(_prepareDay());
        }
      }
      await _libraryController?.flushProgress();
    };
  }

  Future<bool> toggleFavorite(AnimeSubject subject) =>
      _libraryDomain.toggleFavorite(subject);

  Future<bool> toggleFollowing(AnimeSubject subject) =>
      _libraryDomain.toggleFollowing(subject);

  Future<(int, int)> importWatching(
    Iterable<(AnimeSubject, int)> rows,
    int version,
  ) => _libraryDomain.importWatching(rows, version);

  Future<void> synchronizeCloud() => _syncDomain.synchronize();

  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedAccountContextVersion,
  }) => _libraryDomain.addHistory(
    subject,
    episode,
    expectedContextVersion: expectedAccountContextVersion,
  );

  /// Persists the in-episode playback position onto the matching history
  /// entry. The library applies the watched threshold and credits margin.
  Future<void> updatePlaybackProgress(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Duration position,
    required Duration duration,
    int? expectedAccountContextVersion,
  }) => _libraryDomain.updatePlaybackProgress(
    subject,
    episode,
    position: position,
    duration: duration,
    expectedContextVersion: expectedAccountContextVersion,
  );

  Future<MediaDownloadTask?> verifyForPlayback(MediaDownloadTask task) =>
      _downloadDomain.verifyForPlayback(task);

  Future<String> queueOffline(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    bool allowMobile = false,
  }) =>
      _downloadDomain.queueOffline(subject, episode, allowMobile: allowMobile);

  Future<int> queueOfflineBatch(
    AnimeSubject subject,
    List<AnimeEpisode> episodes, {
    required int expectedAccountContextVersion,
    bool allowMobile = false,
  }) => isAccountContextCurrent(expectedAccountContextVersion)
      ? _downloadDomain.queueOfflineBatch(
          subject,
          episodes,
          allowMobile: allowMobile,
        )
      : Future.value(0);

  bool get supportsOfflineDownloads =>
      _downloadController?.supportsDownloads ??
      ref.read(mediaDownloadServiceProvider).supportsDownloads;

  Future<void> pauseDownload(String taskId) =>
      _downloadDomain.pauseDownload(taskId);

  Future<void> resumeDownload(String taskId, {bool allowMobile = false}) =>
      _downloadDomain.resumeDownload(taskId, allowMobile: allowMobile);

  Future<void> cancelDownload(String taskId) =>
      _downloadDomain.cancelDownload(taskId);

  Future<void> removeDownload(String taskId) =>
      _downloadDomain.removeDownload(taskId);

  Future<DownloadStorageSnapshot> downloadStorageSnapshot() =>
      _downloadDomain.storageSnapshot();

  bool get isDownloadDomainReady => _downloadController != null;

  Future<DownloadLocation?> downloadLocation() =>
      _downloadDomain.downloadLocation();
  Future<void> revealDownload(String path) =>
      _downloadDomain.revealDownload(path);
  Future<DownloadLocationPlan> planDownloadLocation(String? parent) =>
      _downloadDomain.planDownloadLocation(parent);
  Future<DownloadLocationResult> changeDownloadLocation(
    DownloadLocationPlan plan, {
    required bool migrate,
    required void Function(int done, int total) onProgress,
  }) => _downloadDomain.changeDownloadLocation(
    plan,
    migrate: migrate,
    onProgress: onProgress,
  );

  Future<void> deleteConfirmedDownloadStorageEntries(Iterable<String> paths) =>
      _downloadDomain.deleteConfirmedStorageEntries(paths);

  Future<void> addImageFavorite(AnimeSubject subject) =>
      _libraryDomain.addImageFavorite(subject);

  Future<void> clearLibrary(String key) async {
    _requireAccountView();
    if (key == 'offlineTasks') return _downloadDomain.clearDownloads();
    await _libraryDomain.clear(
      key,
      expectedHistory: key == 'history'
          ? _libraryDomain.snapshot.history
          : null,
      visible: _catalogDomain.visibility.allows,
    );
  }

  Future<void> submitFeedback({
    required String title,
    required String content,
    AnimeSubject? subject,
  }) => _libraryDomain.submitFeedback(
    title: title,
    content: content,
    subject: subject,
  );

  Future<void> _applyAccountScope(AccountScopeActivation activation) async {
    ref.read(rulePlaybackResolverProvider).resetExecutionScope();
    final next = await _loadAccount(activation);
    if (!ref.mounted ||
        !_accounts.isContextCurrent(activation.contextVersion)) {
      return;
    }
    ref.read(m3uSourceAdapterProvider).clearCache();
    ref.read(torrentSourceAdapterProvider).clearCache();
    ref.read(danmakuRepositoryProvider).invalidate();
    ref.read(sourceRuleBridgeProvider).xbpqHydrator?.clearCache();
    _snapshotVersion = activation.contextVersion;
    state = AsyncData(next);
    await _startAccount(activation);
  }

  // Initial restore and subsequent account switches must publish the same
  // fields. Reusing the previous account's state would leak future additions.
  Future<AnimeState> _loadAccount(AccountScopeActivation activation) async {
    final account = activation.account;
    final accountId = account?.id;
    final settingsSnapshot = _settingsDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    _playbackLineMemory.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    animeRoutePreferences.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    animePlaybackHistory.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    if (!settingsSnapshot.playback.rememberLine) {
      await _playbackLineMemory.clearForCurrentAccount(
        expectedContextVersion: activation.contextVersion,
      );
      await animeRoutePreferences.clearForCurrentAccount(
        expectedContextVersion: activation.contextVersion,
      );
    }
    final profileJson = _settings.get(
      AccountController.settingsKeyFor(accountId, 'profile'),
    );
    final sourceSnapshot = await _sourceDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    final downloadSnapshot = await _downloadDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
      deferVerification: true,
    );
    final storedLibrary = await _libraryDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    await _recommendationDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
    );
    _openingDay = null;
    _pendingHomeRefresh = null;
    _refreshShelves.clear();
    final catalogLoad = await _catalogDomain.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
      services: settingsSnapshot.services,
      showRestrictedContent: settingsSnapshot.showRestrictedContent,
      savedSubjects: storedLibrary.subjects.followedBy(
        downloadSnapshot.tasks.map((task) => task.subject),
      ),
      fallbackHomeFeed: ref
          .read(bangumiMetadataRepositoryProvider)
          .fallbackHomeFeed(),
    );
    final librarySnapshot = storedLibrary.visibleTo(canAccessSubject);
    playbackDiscovery.loadForAccount(
      accountId: accountId,
      contextVersion: activation.contextVersion,
      services: settingsSnapshot.services,
      ruleState: sourceSnapshot.rulePlugins,
      history: librarySnapshot.history,
    );
    _lastCatalogFeed = catalogLoad.snapshot.homeFeed;
    final preferences = settingsSnapshot.homePreferences;
    final now = _now();
    _day = RecommendationDailyRotationState.fromStorage(
      _recommendationDomain.readDailySelection(),
      now: now,
      scope: _scopeFor(preferences),
      canAccessSubject: canAccessSubject,
    );
    // An exit between the feedback write and the daily cache write leaves
    // a valid order with a stale pick. Repair only the dismissed works.
    if (_day.ready &&
        preferences.personalizedRecommendations &&
        _recommendationDomain.snapshot.behaviors.any(
          (event) =>
              event.type == RecommendationEventType.notInterested &&
              sameRecommendationDay(event.occurredAt, now),
        )) {
      final profile = _effectiveRecommendations(now).profile;
      for (final item in _day.pages.values.expand((rows) => rows)) {
        if (!_day.hidden.contains(item.identityKey) &&
            profile.isBlocked(canonicalWorkKey(item), now)) {
          _day = _day.dismiss(item, profile, now);
        }
      }
    }
    final recommendedHome = _day.ready
        ? _day.pin(catalogLoad.snapshot.homeFeed)
        : composeRecommendedHomeFeed(
            catalogSnapshot: catalogLoad.snapshot,
            librarySnapshot: librarySnapshot,
            storedRecommendationSnapshot: _recommendationDomain.snapshot,
            preferences: preferences,
            now: _now(),
            nonce: 0,
            sessionShownWorkKeys: const {},
          );
    return AnimeState(
      homeFeed: recommendedHome,
      selectedSubjects: catalogLoad.snapshot.selectedSubjects,
      settings: settingsSnapshot.playback,
      favorites: librarySnapshot.favorites,
      history: librarySnapshot.history,
      following: librarySnapshot.following,
      offlineTasks: downloadSnapshot.visibleTasks(canAccessSubject),
      imageFavorites: librarySnapshot.imageFavorites,
      feedbacks: librarySnapshot.feedbacks,
      profile: AccountController.profileFromJson(profileJson, account),
      accountSession: activation.session,
      homePreferences: settingsSnapshot.homePreferences,
      appearance: settingsSnapshot.appearance,
      danmaku: settingsSnapshot.danmaku,
      misc: settingsSnapshot.misc,
      showRestrictedContent: settingsSnapshot.showRestrictedContent,
      services: settingsSnapshot.services,
      rulePlugins: sourceSnapshot.rulePlugins,
      sourceCatalog: sourceSnapshot.sourceCatalog,
      syncStatus:
          account == null ||
              ref.read(cloudAccountServiceProvider) is! CloudSyncTransport
          ? const SyncStatus.localOnly()
          : const SyncStatus(phase: SyncPhase.checking),
    );
  }

  Future<void> _startAccount(AccountScopeActivation activation) async {
    final version = activation.contextVersion;
    if (!ref.mounted || !_accounts.isContextCurrent(version)) return;
    _syncDomain.loadForAccount(
      accountId: activation.account?.id,
      contextVersion: version,
    );
    _sourceDomain.startSubscriptionRefresh();
    unawaited(_downloadDomain.verifyRestoredDownloads());
    final effects = _settingsDomain.applyRuntimeEffects().onError((_, _) {});
    if (_day.isReadyAt(_now()) && !_catalogDomain.homeFresh) {
      _catalogDomain.refreshHome().ignore();
    } else {
      unawaited(_prepareDay());
    }
    await effects;
  }

  void _selectCredentialAccountContext(
    String? accountId, {
    required bool resetCredentialState,
  }) {
    ref.read(_bangumiCredentialAccountContextProvider).selectAccount(accountId);
    ref.read(_tmdbCredentialAccountContextProvider).selectAccount(accountId);
    if (!resetCredentialState) return;
    ref.read(bangumiMetadataRepositoryProvider).resetAccessTokenState();
    ref.read(externalServiceRepositoryProvider).resetTmdbAccessTokenState();
  }

  List<AccountOwnedDownload> _readAccountOwnedDownloads() =>
      _downloadController?.ownedDownloads() ?? const [];

  void _publishAccountSession(LocalAccountSession session) {
    final current = _currentSnapshot;
    if (current == null) return;
    state = AsyncData(current.copyWith(accountSession: session));
  }

  void _publishAccountProfile(AccountProfileUpdate update) {
    final current = _currentSnapshot;
    if (current == null) return;
    state = AsyncData(
      current.copyWith(profile: update.profile, accountSession: update.session),
    );
  }

  void _publishSettingsSnapshot(SettingsSnapshot snapshot) {
    final current = _currentSnapshot;
    if (current == null) return;
    if (snapshot.showRestrictedContent != current.showRestrictedContent) {
      _applyContentVisibility(current, snapshot.showRestrictedContent);
      return;
    }
    // Publish the new playback inventory together with the settings.
    // The page can rebuild before an asynchronous storage write settles.
    if (!identical(current.services, snapshot.services)) {
      if (SettingsController.playbackBackendSignature(current.services) !=
          SettingsController.playbackBackendSignature(snapshot.services)) {
        _sourceController?.retireBootstrap();
      }
      _playbackDiscoveryController?.applyServices(
        snapshot.services,
        contextVersion: accountContextVersion,
      );
    }
    final recommendationModeChanged =
        current.homePreferences.personalizedRecommendations !=
        snapshot.homePreferences.personalizedRecommendations;
    state = AsyncData(
      current.copyWith(
        settings: snapshot.playback,
        homePreferences: snapshot.homePreferences,
        appearance: snapshot.appearance,
        danmaku: snapshot.danmaku,
        misc: snapshot.misc,
        services: snapshot.services,
      ),
    );
    if (recommendationModeChanged) {
      _replaceDay();
    }
  }

  void _applyContentVisibility(AnimeState current, bool enabled) {
    final catalog = _catalogDomain.setShowRestrictedContent(enabled);
    _openingDay = null;
    _pendingHomeRefresh = null;
    _refreshShelves.clear();
    _day = RecommendationDailyRotationState.initial(_now());
    _lastCatalogFeed = catalog.homeFeed;
    final library = _libraryDomain.snapshot.visibleTo(canAccessSubject);
    playbackDiscovery.resetVisibility(library.history);
    state = AsyncData(
      current.copyWith(
        showRestrictedContent: enabled,
        contentRevision: _catalogDomain.visibility.revision,
        homeFeed: catalog.homeFeed,
        animeHomeUnavailable: _catalogDomain.animeHomeUnavailable,
        recommendationEpoch: current.recommendationEpoch + 1,
        selectedSubjects: catalog.selectedSubjects,
        history: library.history,
        favorites: library.favorites,
        following: library.following,
        imageFavorites: library.imageFavorites,
        feedbacks: library.feedbacks,
        offlineTasks: _downloadDomain.snapshot.visibleTasks(canAccessSubject),
      ),
    );
    if (!enabled) _downloadDomain.pauseRestrictedDownloads().ignore();
    _prepareDay().ignore();
  }

  SyncLocalSnapshot _readSyncLocalSnapshot() => SyncLocalSnapshot(
    favorites: _libraryDomain.snapshot.favorites,
    following: _libraryDomain.snapshot.following,
    history: _libraryDomain.snapshot.history,
    appearance: _settingsDomain.snapshot.appearance,
    playback: _settingsDomain.snapshot.playback,
  );

  Future<void> _applyCloudSyncRecord(CloudSyncRecord record) async {
    switch (record.type) {
      case CloudSyncRecordType.favorite ||
          CloudSyncRecordType.following ||
          CloudSyncRecordType.history ||
          CloudSyncRecordType.playbackPosition:
        await _libraryDomain.applyRemoteRecord(record);
      case CloudSyncRecordType.appearanceSettings:
        await _settingsDomain.applyRemoteAppearance(
          record.appearanceSettingsOver(_settingsDomain.snapshot.appearance),
        );
      case CloudSyncRecordType.playbackSettings:
        await _savePlayback(
          record.playbackSettingsOver(_settingsDomain.snapshot.playback),
          remote: true,
        );
    }
  }

  void _publishSyncStatus(SyncStatus status) {
    final current = _currentSnapshot;
    if (current == null) return;
    state = AsyncData(current.copyWith(syncStatus: status));
  }

  void _publishSourceSnapshot(SourceSnapshot snapshot) {
    final current = _currentSnapshot;
    if (current == null) return;
    _playbackDiscoveryController?.applyRuleState(
      snapshot.rulePlugins,
      contextVersion: accountContextVersion,
    );
    state = AsyncData(
      current.copyWith(
        rulePlugins: snapshot.rulePlugins,
        sourceCatalog: snapshot.sourceCatalog,
      ),
    );
  }

  void _publishDownloadSnapshot(DownloadSnapshot snapshot) {
    final current = _currentSnapshot;
    if (current == null) return;
    state = AsyncData(
      current.copyWith(offlineTasks: snapshot.visibleTasks(canAccessSubject)),
    );
  }

  void _publishLibrarySnapshot(LibrarySnapshot source) {
    final current = _currentSnapshot;
    if (current == null) return;
    final snapshot = source.visibleTo(canAccessSubject);
    final historyChanged = !identical(current.history, snapshot.history);
    if (historyChanged) {
      _playbackDiscoveryController?.updateHistory(
        snapshot.history,
        contextVersion: accountContextVersion,
      );
    }
    state = AsyncData(
      current.copyWith(
        favorites: snapshot.favorites,
        history: snapshot.history,
        following: snapshot.following,
        imageFavorites: snapshot.imageFavorites,
        feedbacks: snapshot.feedbacks,
      ),
    );
    if (historyChanged ||
        !identical(current.following, snapshot.following) ||
        !identical(current.favorites, snapshot.favorites)) {
      _publishLibraryHome();
    }
  }

  void _publishCatalogSnapshot(CatalogSnapshot snapshot) {
    final current = _currentSnapshot;
    if (current == null) return;
    if (current.contentRevision != _catalogDomain.visibility.revision) {
      _applyContentVisibility(current, current.showRestrictedContent);
      return;
    }
    final changed = !identical(snapshot.homeFeed, _lastCatalogFeed);
    _lastCatalogFeed = snapshot.homeFeed;
    final reset =
        !_day.ready &&
        _catalogDomain.usingFallbackHome &&
        !identical(current.homeFeed, snapshot.homeFeed);
    state = AsyncData(
      current.copyWith(
        animeHomeUnavailable: _catalogDomain.animeHomeUnavailable,
        homeFeed: reset
            ? snapshot.homeFeed
            : changed &&
                  (_day.ready ||
                      _catalogDomain.hasChart(SubjectContentType.anime))
            ? snapshot.homeFeed.keepPicks(current.homeFeed)
            : null,
        recommendationEpoch: reset ? current.recommendationEpoch + 1 : null,
        selectedSubjects: snapshot.selectedSubjects,
      ),
    );
  }

  bool get _personalizedRecommendationsEnabled =>
      state.value?.homePreferences.personalizedRecommendations ??
      _settingsController
          ?.snapshot
          .homePreferences
          .personalizedRecommendations ??
      true;

  Future<void> _recordPlaybackRecommendation(
    RecommendationEventType type,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required int expectedContextVersion,
  }) async {
    if (!isAccountContextCurrent(expectedContextVersion) ||
        !_personalizedRecommendationsEnabled) {
      return;
    }
    final workKey = canonicalWorkKey(subject);
    final key = (episode.seasonNumber ?? 0) > 0
        ? episode.scopedKey(subjectKey: subject.identityKey)
        : episode.id.toString();
    await _recordRecommendationEvent(
      type,
      subject,
      id: 'recommendation:playback:${type.name}:$workKey:$key',
      sessionId: 'episode:${episode.id}',
      expectedContextVersion: expectedContextVersion,
    );
    if (!isAccountContextCurrent(expectedContextVersion)) return;
    _publishLibraryHome();
  }

  Future<void> _recordRecommendationEvent(
    RecommendationEventType type,
    AnimeSubject subject, {
    required int expectedContextVersion,
    String? id,
    String? sessionId,
  }) async {
    if (!isAccountContextCurrent(expectedContextVersion) ||
        !_personalizedRecommendationsEnabled) {
      return;
    }
    try {
      await _recommendationDomain.record(
        RecommendationEvent.forSubject(
          id: id,
          type: type,
          subject: subject,
          occurredAt: _now(),
          sessionId: sessionId,
        ),
        expectedContextVersion: expectedContextVersion,
      );
    } catch (_) {
      if (isAccountContextCurrent(expectedContextVersion) &&
          type == RecommendationEventType.notInterested) {
        rethrow;
      }
    }
  }

  String _scopeFor(HomePreferences preferences) =>
      '${_catalogDomain.recommendationScope}|${preferences.personalizedRecommendations}';

  /// Cold boot and foreground entry share one daily selection. Browsing and
  /// library changes never advance the day or the manual batch.
  Future<void> openRecommendations() async {
    final version = accountContextVersion;
    await _prepareDay();
    if (ref.mounted && isAccountContextCurrent(version)) {
      noteHomeDisplayed();
    }
  }

  // Account activation changes the live owner before the restored view
  // is published. Old UI callbacks cannot read or charge the next owner.
  bool get _currentCatalog =>
      _currentSnapshot != null &&
      _recommendationController?.isLoaded == true &&
      _recommendationDomain.contextVersion == accountContextVersion &&
      state.value!.accountSession.current?.id == _activeAccount?.id;

  void noteHomeDisplayed() => _notePage('home');

  Future<void> _prepareDay() {
    if (!_currentCatalog) return Future.value();
    final now = _now();
    if (_day.isReadyAt(now)) return Future.value();
    if (_activePlayers.containsValue(accountContextVersion)) {
      _pendingHomeRefresh ??= (version: accountContextVersion, charts: null);
      return Future.value();
    }
    if (_openingDay != null) return _openingDay!;
    final version = accountContextVersion;
    late final Future<void> task;
    task = _catalogDomain
        .recommendationSnapshot(recommendationPages(now), ensureHome: true)
        .then((snapshot) {
          if (ref.mounted &&
              identical(task, _openingDay) &&
              isAccountContextCurrent(version)) {
            if (_activePlayers.containsValue(version)) {
              _pendingHomeRefresh = (version: version, charts: snapshot);
            } else {
              _choose(snapshot);
            }
          }
        })
        .onError<AccountException>((_, _) {})
        .whenComplete(() {
          if (identical(_openingDay, task)) _openingDay = null;
        });
    return _openingDay = task;
  }

  void _replaceDay() {
    _day = RecommendationDailyRotationState.initial(_now());
    _refreshShelves.clear();
    // The in-flight charts are public. Select once using the latest preferences.
    if (_openingDay == null) _choose(_catalogDomain.snapshot);
    if (!_day.ready) _acceptDay(_day, impression: null, all: true);
  }

  RecommendationSnapshot _effectiveRecommendations(DateTime now) =>
      buildEffectiveRecommendationSnapshot(
        stored: _recommendationDomain.snapshot,
        librarySnapshot: _libraryDomain.snapshot.visibleTo(canAccessSubject),
        now: now,
      );

  void _choose(CatalogSnapshot catalog, {String? only}) {
    if (_catalogDomain.usingFallbackHome) return;
    final now = _now();
    if (!_day.isReadyAt(now)) only = null;
    final profile = _personalizedRecommendationsEnabled
        ? _effectiveRecommendations(now)
        : null;
    // A successful type may coexist with a failed one. Only genuine charts
    // qualify for a saved daily page, never the bundled example catalogue.
    final charts = {
      for (final e in catalog.homeCandidates.entries)
        if (_catalogDomain.hasChart(e.key)) e.key: e.value,
    };
    if (charts.isEmpty) return;
    final next = _day.select(
      catalog: catalog.copyWith(homeCandidates: charts),
      profile: profile,
      now: now,
      only: only,
    );
    _acceptDay(next, impression: only, all: only == null);
  }

  void _acceptDay(
    RecommendationDailyRotationState next, {
    required String? impression,
    bool all = false,
  }) {
    final current = _currentSnapshot;
    if (current == null) return;
    _day = next;
    final home = impression == 'home' || impression == null;
    if (home) {
      state = AsyncData(
        current.copyWith(
          homeFeed: next.ready
              ? next.pin(_catalogDomain.snapshot.homeFeed)
              : _catalogDomain.snapshot.homeFeed,
          recommendationEpoch: all ? current.recommendationEpoch + 1 : null,
        ),
      );
    }
    if (next.ready && !_catalogDomain.usingFallbackHome) {
      unawaited(
        _recommendationDomain
            .saveDailySelection(
              next.toJson(scope: _scopeFor(current.homePreferences)),
            )
            .onError((_, _) {}),
      );
      if (impression != null) _notePage(impression, manual: true);
    }
  }

  void _notePage(String name, {bool manual = false}) {
    if (!_currentCatalog ||
        !_personalizedRecommendationsEnabled ||
        _catalogDomain.usingFallbackHome) {
      return;
    }
    final now = _now();
    if (!_day.isReadyAt(now)) return;
    unawaited(
      _recommendationDomain
          .recordServed(
            _day.impressions(name, now),
            oncePerDay: !manual,
            expectedContextVersion: accountContextVersion,
          )
          .onError((_, _) => false),
    );
  }

  Future<List<AnimeSubject>> _catalogSubjects(
    SubjectContentType type, {
    required CatalogSortMode sort,
    required bool waitForRefresh,
  }) async {
    final version = accountContextVersion;
    if (!_currentCatalog) return const [];
    final recommended = sort == CatalogSortMode.recommended;
    if (recommended) {
      if (_openingDay != null ||
          _day.dayKey != recommendationLocalDayKey(_now())) {
        await _prepareDay();
      }
      if (!ref.mounted || !isAccountContextCurrent(version)) return const [];
      final pinned = _day.pages[type.name];
      if (!_refreshShelves.containsKey(type) &&
          pinned != null &&
          pinned.isNotEmpty) {
        _notePage(type.name);
        return pinned;
      }
    }
    final request = _refreshShelves[type];
    final rows = await _catalogDomain.candidatesForType(
      type,
      waitForRefresh: waitForRefresh,
    );
    if (!ref.mounted || !isAccountContextCurrent(version)) return const [];
    if (!recommended) {
      final sorted = deduplicateRecommendationCandidates(rows)
        ..sort(switch (sort) {
          CatalogSortMode.topRated => compareTopRatedCatalogCandidates,
          CatalogSortMode.latest => compareLatestCatalogCandidates,
          _ => comparePopularCatalogCandidates,
        });
      return sorted.map((item) => item.subject).toList(growable: false);
    }
    final current = identical(_refreshShelves[type], request);
    if (current) _refreshShelves.remove(type);
    if (!_day.ready || !_catalogDomain.hasChart(type)) {
      final pinned = _day.pages[type.name];
      if (pinned != null) return pinned;
      return rows.map((c) => c.subject).toList(growable: false);
    }
    if (current && rows.isNotEmpty) {
      final source = _catalogDomain.snapshot;
      _choose(
        source.copyWith(homeCandidates: {...source.homeCandidates, type: rows}),
        only: type.name,
      );
    }
    return _day.pages[type.name] ?? const [];
  }

  void _publishLibraryHome() {
    if (_activePlayers.containsValue(accountContextVersion)) {
      _pendingHomeRefresh ??= (version: accountContextVersion, charts: null);
      return;
    }
    _pendingHomeRefresh = null;
    final current = _currentSnapshot;
    if (current != null) {
      state = AsyncData(
        current.copyWith(
          homeFeed: _catalogDomain.snapshot.homeFeed.keepPicks(
            current.homeFeed,
          ),
        ),
      );
    }
  }

  Future<void> _handleExternalServicesChanged(
    ExternalServicesChange change,
  ) async {
    if (!change.metadataChanged && !change.playbackBackendChanged) return;
    _day = RecommendationDailyRotationState.initial(_now());
    _openingDay = null;
    _pendingHomeRefresh = null;
    _refreshShelves.clear();
    await _catalogDomain.applyServices(
      change.current,
      contextVersion: change.contextVersion,
    );
    if (ref.mounted && isAccountContextCurrent(change.contextVersion)) {
      await _prepareDay();
    }
  }

  Future<void> _quiesceDownloadsForAccountChange() async {
    await _settingsController?.settleWrites();
    _sourceController?.retireBootstrap();
    await _sourceController?.settleWrites();
    await _libraryController?.settleWrites();
    await _syncController?.settle();
    await _catalogController?.settleWrites();
    await _recommendationController?.settleWrites();
    await _playbackLineMemory.settleWrites();
    await _animeRoutes?.settleWrites();
    await _animeHistory?.settleWrites();
    await _downloadController?.quiesce();
  }
}

final class _HiveRecommendationEventStore implements RecommendationEventStore {
  const _HiveRecommendationEventStore(this._box);

  final Box<dynamic> _box;

  @override
  Object? read(String storageKey) => _box.get(storageKey);

  @override
  Future<void> write(String storageKey, Object value) =>
      _box.put(storageKey, value);

  @override
  Future<void> deleteAll(Iterable<String> storageKeys) =>
      _box.deleteAll(storageKeys);
}
