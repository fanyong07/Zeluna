import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/catalog_controller.dart';
import '../core/safety/content_safety.dart';
import '../data/anime_controller.dart';
import '../data/bangumi_metadata_repository.dart';
import '../data/zeluna_backend_catalog_repository.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../playback/playback_discovery_controller.dart';
import '../recommendations/recommendation_models.dart';
import '../rules/rule_models.dart';
import 'maccms_catalog_service.dart';

final macCmsCatalogServiceProvider = Provider<MacCmsCatalogService>((ref) {
  final service = MacCmsCatalogService();
  ref.onDispose(service.close);
  return service;
});

/// Safe Mode and MacCMS catalog/detail bridge helpers kept outside
/// [AnimeController] so the root controller remains a thin coordinator.
abstract final class SafeCatalogBridge {
  static Future<List<AnimeSubject>> search(
    String query,
    ZelunaBackendCatalogRepository? repository,
    BangumiMetadataRepository bangumiRepository,
    bool safeMode,
  ) async {
    final backendFuture = repository == null
        ? Future.value(const <AnimeSubject>[])
        : repository.search(query);
    final nsfwBangumiFuture = safeMode
        ? Future.value(const <AnimeSubject>[])
        : bangumiRepository
              .searchSubjects(
                keyword: query,
                filters: const {
                  'type': [2],
                  'nsfw': true,
                },
                limit: 20,
              )
              .onError((_, _) => const <AnimeSubject>[]);
    final results = await Future.wait([backendFuture, nsfwBangumiFuture]);
    final merged = <AnimeSubject>[...results[0]];
    final existingKeys = {for (final item in merged) item.identityKey};
    for (final item in results[1]) {
      if (existingKeys.add(item.identityKey)) {
        merged.add(item);
      }
    }
    return ContentSafety.filterSubjects(merged, safeMode: safeMode);
  }

  static Future<List<AnimeSubject>> home(
    SubjectContentType type,
    ZelunaBackendCatalogRepository? repository,
    bool safeMode,
  ) async {
    final items = repository == null
        ? const <AnimeSubject>[]
        : await repository.home(type);
    return ContentSafety.filterSubjects(items, safeMode: safeMode);
  }

  static Future<List<CatalogCandidate>> candidates(
    SubjectContentType type,
    ZelunaBackendCatalogRepository? repository,
    bool safeMode,
  ) async {
    final items = repository == null
        ? const <CatalogCandidate>[]
        : await repository.homeCandidates(type);
    if (!safeMode) return items;
    return items
        .where((item) => !ContentSafety.isAdultSubject(item.subject))
        .toList(growable: false);
  }

  static Future<CatalogPageResult> queryCatalog(
    CatalogQuery query,
    ZelunaBackendCatalogRepository? backend,
    BangumiMetadataRepository bangumiRepository,
    String? cursor,
    bool safeMode,
  ) async {
    if (safeMode && query.genre == '里番') {
      return const CatalogPageResult(subjects: []);
    }
    if (query.contentType == SubjectContentType.anime) {
      final page = await bangumiRepository.withPublicCatalogFallback(
        () => bangumiRepository.queryCatalog(
          query,
          cursor: cursor,
          includeNsfw: !safeMode,
        ),
        backend == null
            ? null
            : () => backend.queryAnimeCatalog(
                query,
                cursor: cursor,
                includeNsfw: !safeMode,
              ),
        preferRelay: safeMode,
      );
      return CatalogPageResult(
        subjects: ContentSafety.filterSubjects(
          page.subjects,
          safeMode: safeMode,
        ),
        nextCursor: page.nextCursor,
      );
    }
    if (backend == null) throw StateError('片库服务未连接');
    final page = await backend.queryCatalog(query, cursor: cursor);
    return CatalogPageResult(
      subjects: ContentSafety.filterSubjects(page.subjects, safeMode: safeMode),
      nextCursor: page.nextCursor,
    );
  }

  static CatalogController createCatalogController({
    required AnimeController controller,
    required CatalogStorage storage,
    required CatalogSnapshotPublisher publishSnapshot,
    required ZelunaBackendCatalogRepository? Function(ExternalServiceSettings)
    backendFor,
    required BangumiMetadataRepository bangumiRepository,
    required ExternalServiceSettings Function() currentServices,
    required AnimeDetailBundle Function(AnimeSubject subject) fallbackDetail,
    required CatalogDetailEnricher enrichDetail,
    required CatalogPlaybackPrefetcher prefetchPlayback,
    required List<AnimeSubject> fallbackSeries,
    required List<AnimeSubject> fallbackMovies,
  }) => CatalogController(
    storage: storage,
    publishSnapshot: publishSnapshot,
    search: (q, s) =>
        search(q, backendFor(s), bangumiRepository, controller.isSafeMode),
    loadHome: (t, s) => home(t, backendFor(s), controller.isSafeMode),
    loadCandidates: (t, s) =>
        candidates(t, backendFor(s), controller.isSafeMode),
    loadSchedule: () => bangumiRepository.withPublicCatalogFallback(
      () => bangumiRepository.weeklySchedule(strict: true),
      backendFor(currentServices())?.weeklySchedule,
      preferRelay: true,
    ),
    loadQuery: (q, s, c) => queryCatalog(
      q,
      backendFor(s),
      bangumiRepository,
      c,
      controller.isSafeMode,
    ),
    loadDetail: (subject, s) => detail(
      subject,
      backendFor(s),
      controller.macCmsCatalogService,
      controller.currentRuleRepository().allRules,
      controller.isSafeMode,
      fallbackDetail,
    ),
    enrichDetail: enrichDetail,
    prefetchPlayback: prefetchPlayback,
    fallbackSeries: fallbackSeries,
    fallbackMovies: fallbackMovies,
  );

  static void onSafeModeChanged(
    bool safeMode,
    int contextVersion,
    PlaybackDiscoveryController? playbackDiscovery,
    MacCmsCatalogService macCmsService,
    CatalogController? catalogController,
  ) {
    playbackDiscovery?.applySafeMode(safeMode, contextVersion: contextVersion);
    if (safeMode) macCmsService.clearAdultCache();
    catalogController?.clearDetailCache();
  }

  static Future<AnimeDetailBundle> detail(
    AnimeSubject subject,
    ZelunaBackendCatalogRepository? repository,
    MacCmsCatalogService macCmsService,
    List<RulePlugin> allRules,
    bool safeMode,
    AnimeDetailBundle Function(AnimeSubject subject) fallbackDetail,
  ) async {
    if (MacCmsCatalogService.isMacCmsSubject(subject)) {
      final item = await macCmsService.loadItemForSubject(
        subject,
        rules: allRules,
        safeMode: safeMode,
      );
      if (item != null) return item.toDetailBundle();
      if (safeMode && ContentSafety.isAdultSubject(subject)) {
        return AnimeDetailBundle(
          subject: subject.copyWith(summary: '安全模式下已隐藏成人向内容。'),
          episodes: const [],
          characters: const [],
          staff: const [],
          recommendations: const [],
        );
      }
      return fallbackDetail(subject);
    }
    return await repository?.detail(subject) ?? fallbackDetail(subject);
  }
}

extension AnimeControllerSafeModeAndMacCms on AnimeController {
  List<RulePlugin> enabledMacCmsRules({bool adultOnly = false}) {
    final ruleState = currentRulePlugins;
    final repo = currentRuleRepository();
    final enabled = repo
        .installedRules(ruleState)
        .where(
          (rule) =>
              ruleState.isEnabled(rule.id) &&
              repo.canEnableRule(rule, ruleState),
        );
    return MacCmsCatalogService.macCmsRulesFrom(
      enabled,
      safeMode: isSafeMode,
      adultOnly: adultOnly,
    );
  }

  Future<List<MacCmsVodItem>> searchMacCmsSources(
    String keyword, {
    bool adultOnly = false,
    int maxRules = 10,
    int limit = 40,
  }) {
    final safeMode = isSafeMode;
    if (safeMode && adultOnly) {
      return Future.value(const <MacCmsVodItem>[]);
    }
    return macCmsCatalogService.search(
      rules: enabledMacCmsRules(adultOnly: adultOnly),
      keyword: keyword,
      safeMode: safeMode,
      adultOnly: adultOnly,
      maxRules: maxRules,
      limit: limit,
    );
  }

  Future<List<PlaybackLine>> directMacCmsPlaybackLines(
    AnimeSubject subject,
    AnimeEpisode episode,
  ) => macCmsCatalogService.playbackLinesForSubject(
    subject,
    episode,
    rules: currentRuleRepository().allRules,
    safeMode: isSafeMode,
  );

  Future<MacCmsBrowsePageResult> browseMacCmsSource({
    required RulePlugin rule,
    String? typeId,
    int page = 1,
    String? keyword,
  }) {
    return macCmsCatalogService.browse(
      rule: rule,
      typeId: typeId,
      page: page,
      keyword: keyword,
      safeMode: isSafeMode,
    );
  }
}
