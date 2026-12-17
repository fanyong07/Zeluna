import 'dart:async';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../accounts/local_account_repository.dart';
import '../core/identity/stable_identity.dart';
import '../data/chinese_text.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/recommendation_models.dart';
import '../settings/settings_controller.dart';
import 'catalog_query.dart';
import 'subject_playability.dart';
export 'catalog_query.dart';

abstract interface class CatalogStorage {
  Object? get(String key);

  Future<void> put(String key, Object? value);

  Future<void> delete(String key);
}

final class HiveCatalogStorage implements CatalogStorage {
  const HiveCatalogStorage(this._box);

  final Box<dynamic> _box;

  @override
  Object? get(String key) => _box.get(key);

  @override
  Future<void> put(String key, Object? value) => _box.put(key, value);

  @override
  Future<void> delete(String key) => _box.delete(key);
}

typedef CatalogQueryLoader =
    Future<CatalogPageResult> Function(
      CatalogQuery query,
      ExternalServiceSettings services,
      String? cursor,
    );
typedef CatalogScheduleLoader = Future<Map<int, List<AnimeSubject>>> Function();

typedef CatalogSnapshotPublisher = void Function(CatalogSnapshot snapshot);
typedef CatalogSearchLoader =
    Future<List<AnimeSubject>> Function(
      String query,
      ExternalServiceSettings services,
    );
typedef CatalogHomeLoader =
    Future<List<AnimeSubject>> Function(
      SubjectContentType type,
      ExternalServiceSettings services,
    );
typedef CatalogCandidateLoader =
    Future<List<CatalogCandidate>> Function(
      SubjectContentType type,
      ExternalServiceSettings services,
    );
typedef CatalogDetailLoader =
    Future<AnimeDetailBundle> Function(
      AnimeSubject subject,
      ExternalServiceSettings services,
    );
typedef CatalogDetailEnricher =
    Future<AnimeDetailBundle> Function(
      AnimeDetailBundle bundle,
      ExternalServiceSettings services,
    );
typedef CatalogPlaybackPrefetcher =
    void Function(AnimeSubject subject, List<AnimeEpisode> episodes);

const _regionCatalogGenres = <String>{'美剧', '英剧', '日剧', '韩剧'};

bool isRegionCatalogGenre(String genre) => _regionCatalogGenres.contains(genre);

/// Region genres are provider-facing labels in the UI, while catalogue
/// providers commonly store the same fact in either region or language.
/// Query the broad page first so a missing provider-side region mapping cannot
/// turn a valid category into an empty page.
CatalogQuery catalogQueryForProvider(CatalogQuery query) {
  if (!_regionCatalogGenres.contains(query.genre)) return query;
  return CatalogQuery(
    contentType: query.contentType,
    sort: query.sort,
    language: query.language,
    year: query.year,
  );
}

/// Applies the original catalogue query after the provider page has arrived.
/// This keeps the category meaning stable across Bangumi, TMDB and fallback
/// data with different region representations.
bool catalogSubjectMatchesQuery(AnimeSubject subject, CatalogQuery query) {
  if (!subjectMatchesContentType(subject, query.contentType)) return false;
  if (!_regionCatalogGenres.contains(query.genre)) {
    // Genre, language, year and sort are applied by the provider for ordinary
    // catalogue pages. Keep this client-side boundary limited to the media
    // type so partial provider fixtures and paged responses remain visible.
    return true;
  }
  return query.matches(subject, matchGenre: false) &&
      _matchesRegionCatalogGenre(subject, query.genre);
}

/// A catalogue item with a stable provider identity can enter the playback
/// resolver through the backend or enabled rules. It is therefore eligible
/// for the catalogue's playback filter even when it has no direct media URL
/// on the metadata card. The actual route remains verified by the player.
bool hasCatalogPlaybackCandidate(AnimeSubject subject) {
  if (subject.id <= 0) return false;
  if (hasKnownDirectPlayback(subject)) return true;
  final source = subject.source.trim().toLowerCase();
  return source == 'bangumi' ||
      source.startsWith('bangumi:') ||
      source.startsWith('tmdb:');
}

bool _matchesRegionCatalogGenre(AnimeSubject subject, String genre) {
  final region = subject.region.trim().toLowerCase();
  final aliases = switch (genre) {
    '美剧' => const [
      'us',
      'usa',
      'united states',
      'united states of america',
      'america',
      '美国',
    ],
    '英剧' => const ['gb', 'gbr', 'uk', 'united kingdom', 'england', '英国'],
    '日剧' => const ['jp', 'jpn', 'japan', '日本'],
    '韩剧' => const [
      'kr',
      'kor',
      'korea',
      'south korea',
      'republic of korea',
      '韩国',
      '한국',
    ],
    _ => const <String>[],
  };
  if (aliases.any((alias) => _regionContainsAlias(region, alias))) {
    return true;
  }
  final language = switch (genre) {
    '美剧' || '英剧' => '英语',
    '日剧' => '日语',
    '韩剧' => '韩语',
    _ => '',
  };
  return language.isNotEmpty && matchesCatalogLanguage(subject, language);
}

bool _regionContainsAlias(String region, String alias) {
  if (region.isEmpty) return false;
  if (alias.length <= 3) {
    return region.split(RegExp(r'[-_/;,\s]+')).contains(alias);
  }
  return region == alias || region.contains(alias);
}

final class CatalogSnapshot {
  const CatalogSnapshot({
    required this.homeFeed,
    this.selectedSubjects = const {},
    this.homeCandidates = const {},
  });

  final AnimeHomeFeed homeFeed;
  final Map<int, AnimeDetailBundle> selectedSubjects;
  final Map<SubjectContentType, List<CatalogCandidate>> homeCandidates;

  CatalogSnapshot copyWith({
    AnimeHomeFeed? homeFeed,
    Map<int, AnimeDetailBundle>? selectedSubjects,
    Map<SubjectContentType, List<CatalogCandidate>>? homeCandidates,
  }) => CatalogSnapshot(
    homeFeed: homeFeed ?? this.homeFeed,
    selectedSubjects: selectedSubjects ?? this.selectedSubjects,
    homeCandidates: homeCandidates ?? this.homeCandidates,
  );
}

final class CatalogLoadResult {
  const CatalogLoadResult({required this.snapshot, required this.homeFresh});

  final CatalogSnapshot snapshot;
  final bool homeFresh;
}

/// Owns catalog search, home/detail state, metadata caches, enrichment
/// orchestration, and account/settings guards.
final class CatalogController {
  CatalogController({
    required CatalogStorage storage,
    required CatalogSnapshotPublisher publishSnapshot,
    required CatalogSearchLoader search,
    required CatalogHomeLoader loadHome,
    CatalogCandidateLoader? loadCandidates,
    CatalogQueryLoader? loadQuery,
    CatalogScheduleLoader? loadSchedule,
    required CatalogDetailLoader loadDetail,
    required CatalogDetailEnricher enrichDetail,
    required CatalogPlaybackPrefetcher prefetchPlayback,
    required List<AnimeSubject> fallbackSeries,
    required List<AnimeSubject> fallbackMovies,
    DateTime Function()? now,
  }) : _storage = storage,
       _publishSnapshot = publishSnapshot,
       _search = search,
       _loadHome = loadHome,
       _loadCandidates = loadCandidates,
       _loadQuery = loadQuery,
       _loadSchedule = loadSchedule,
       _loadDetail = loadDetail,
       _enrichDetail = enrichDetail,
       _prefetchPlayback = prefetchPlayback,
       _fallbackSeries = List.unmodifiable(fallbackSeries),
       _fallbackMovies = List.unmodifiable(fallbackMovies),
       _now = now ?? DateTime.now;

  static const animeMetadataCacheKey = 'metadata.cache.anime';
  static const seriesMetadataCacheKey = 'metadata.cache.series';
  static const movieMetadataCacheKey = 'metadata.cache.movie';
  static const homeFeedCacheKey = 'metadata.cache.home';
  static const scheduleCacheKey = 'metadata.cache.schedule';

  /// Full episode/cast bundles are heavier than home cards. Keep only recent
  /// details for this account, rather than every title opened in the session.
  static const detailCacheLimit = 32;
  static const _homeFeedCacheVersion = 6;
  static const _homeFeedCacheTtl = Duration(hours: 6);
  static const _metadataCacheVersion = 14;
  static final _hashedWorkKey = RegExp(
    '^work:$stableIdentityVersion:[0-9a-f]{64}\$',
  );
  static const _metadataCacheLimit = 1200;
  static const _metadataCacheTtl = Duration(hours: 8);
  static const _sparseMetadataCacheTtl = Duration(minutes: 30);
  static const _scheduleCacheVersion = 1;
  static const _scheduleCacheTtl = Duration(hours: 1);

  final CatalogStorage _storage;
  final CatalogSnapshotPublisher _publishSnapshot;
  final CatalogSearchLoader _search;
  final CatalogHomeLoader _loadHome;
  final CatalogCandidateLoader? _loadCandidates;
  final CatalogQueryLoader? _loadQuery;
  final CatalogScheduleLoader? _loadSchedule;
  final CatalogDetailLoader _loadDetail;
  final CatalogDetailEnricher _enrichDetail;
  final CatalogPlaybackPrefetcher _prefetchPlayback;
  final List<AnimeSubject> _fallbackSeries;
  final List<AnimeSubject> _fallbackMovies;
  final DateTime Function() _now;

  late CatalogSnapshot _snapshot;
  ExternalServiceSettings _services = const ExternalServiceSettings();
  String? _accountId;
  var _contextVersion = 0;
  var _scopeEpoch = 0;
  var _homeRefreshVersion = 0;
  var _loaded = false;
  var _disposed = false;
  var _homeFresh = false;
  final _metadataRefreshes = <String, Future<List<CatalogCandidate>>>{};
  final _latestMetadataRefreshes = <String, Future<List<CatalogCandidate>>>{};
  final _detailLoads = <int, Future<AnimeDetailBundle>>{};
  final _scheduleLoads = <String, Future<Map<int, List<AnimeSubject>>>>{};
  // Insertion order is least-to-most recently accessed. Tokens also revoke an
  // evicted load's optional enrichment, even if a reload reuses its base object.
  final _detailRecency = <int, Object>{};
  var _detailGeneration = 0;
  Future<void> _writeQueue = Future<void>.value();

  CatalogSnapshot get snapshot => _snapshot;
  bool get homeFresh => _homeFresh;
  String? get accountId => _accountId;
  int get contextVersion => _contextVersion;

  Future<CatalogLoadResult> loadForAccount({
    required String? accountId,
    required int contextVersion,
    required ExternalServiceSettings services,
    required AnimeHomeFeed fallbackHomeFeed,
  }) async {
    _ensureNotDisposed();
    final scope = _CatalogScope(
      accountId: accountId,
      contextVersion: contextVersion,
      epoch: ++_scopeEpoch,
    );
    _accountId = accountId;
    _contextVersion = contextVersion;
    _services = services;
    _loaded = false;
    _homeRefreshVersion++;
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    _scheduleLoads.clear();
    _metadataRefreshes.clear();
    _latestMetadataRefreshes.clear();
    await _writeQueue;
    _ensureConfigured(scope);
    final cached = _readHomeFeedCache(_servicesSignature(services));
    final cachedCandidates = <SubjectContentType, List<CatalogCandidate>>{
      for (final type in SubjectContentType.values)
        type: _readSubjectCache(
          _metadataCacheKey(type),
          _metadataSignature(_metadataKind(type)),
        ).candidates,
    };
    final fallbackCandidates = _fallbackCandidatesFromFeed(
      cached.feed ?? fallbackHomeFeed,
    );
    _snapshot = _freeze(
      CatalogSnapshot(
        homeFeed: cached.feed ?? fallbackHomeFeed,
        selectedSubjects: const {},
        homeCandidates: {
          for (final type in SubjectContentType.values)
            type: _uniqueCandidates(
              (cachedCandidates[type] ?? const <CatalogCandidate>[])
                      .where(
                        (candidate) =>
                            candidate.contentType == type &&
                            subjectMatchesContentType(candidate.subject, type),
                      )
                      .isNotEmpty
                  ? (cachedCandidates[type] ?? const <CatalogCandidate>[])
                        .where(
                          (candidate) =>
                              candidate.contentType == type &&
                              subjectMatchesContentType(
                                candidate.subject,
                                type,
                              ),
                        )
                  : fallbackCandidates[type] ?? const <CatalogCandidate>[],
            ),
        },
      ),
    );
    _homeFresh = cached.fresh;
    _loaded = true;
    return CatalogLoadResult(snapshot: _snapshot, homeFresh: _homeFresh);
  }

  Future<List<AnimeSubject>> search(String keyword) async {
    final scope = _scope();
    final query = keyword.trim();
    if (query.isEmpty) return const [];
    final result = await _search(query, _services).onError((_, _) => const []);
    _ensureScope(scope);
    return result;
  }

  Future<List<AnimeSubject>> _allCatalogSubjects() async {
    final groups = await Future.wait<List<AnimeSubject>>([
      discoverSubjects(waitForRefresh: true),
      seriesSubjects(waitForRefresh: true),
      movieSubjects(waitForRefresh: true),
    ]);
    return _uniqueSubjects([
      for (final group in groups) ...group,
      ..._homeSubjects,
    ]);
  }

  Future<List<AnimeSubject>> categorySubjects(String name) async {
    final target = name.trim();
    if (target.isEmpty) return const [];
    final subjects = await _allCatalogSubjects();
    return subjects
        .where(
          (item) => item.categories.any((value) => value.name.trim() == target),
        )
        .toList(growable: false);
  }

  Future<List<AnimeSubject>> tagSubjects(String name) async {
    final target = name.trim();
    if (target.isEmpty) return const [];
    final subjects = await _allCatalogSubjects();
    return subjects
        .where((item) => _effectiveSubjectTags(item).contains(target))
        .toList(growable: false);
  }

  List<CatalogCandidate> cachedCandidates(SubjectContentType type) =>
      _snapshot.homeCandidates[type] ?? const <CatalogCandidate>[];

  Future<List<CatalogCandidate>> candidatesForType(
    SubjectContentType type, {
    bool waitForRefresh = false,
  }) async {
    final fallback = switch (type) {
      SubjectContentType.anime =>
        _homeSubjects
            .where((subject) => subjectMatchesContentType(subject, type))
            .toList(growable: false),
      SubjectContentType.series => _fallbackSeries,
      SubjectContentType.movie => _fallbackMovies,
    };
    if (type != SubjectContentType.anime && !_services.mediaMetadataEnabled) {
      return _uniqueCandidates([
        ...cachedCandidates(type).where(
          (candidate) =>
              candidate.contentType == type &&
              subjectMatchesContentType(candidate.subject, type),
        ),
        ..._subjectsOfType(fallback, type).map(
          (subject) => CatalogCandidate(subject: subject, contentType: type),
        ),
      ]);
    }
    return _metadataCandidates(
      key: _metadataCacheKey(type),
      signature: _metadataSignature(_metadataKind(type)),
      contentType: type,
      fallback: fallback,
      waitForRefresh: waitForRefresh,
    );
  }

  Future<List<AnimeSubject>> discoverSubjects({bool waitForRefresh = false}) =>
      candidatesForType(
        SubjectContentType.anime,
        waitForRefresh: waitForRefresh,
      ).then(_candidateSubjects);

  Future<List<AnimeSubject>> seriesSubjects({bool waitForRefresh = false}) =>
      candidatesForType(
        SubjectContentType.series,
        waitForRefresh: waitForRefresh,
      ).then(_candidateSubjects);

  Future<List<AnimeSubject>> movieSubjects({bool waitForRefresh = false}) =>
      candidatesForType(
        SubjectContentType.movie,
        waitForRefresh: waitForRefresh,
      ).then(_candidateSubjects);

  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) async {
    final scope = _scope();
    final loader = _loadQuery;
    if (loader == null) throw StateError('片库查询暂不可用');
    final page = await loader(
      catalogQueryForProvider(query),
      _services,
      cursor,
    );
    _ensureScope(scope);
    return CatalogPageResult(
      subjects: page.subjects
          .where((subject) => catalogSubjectMatchesQuery(subject, query))
          .toList(growable: false),
      nextCursor: page.nextCursor,
    );
  }

  // The existing AnimeController facade forwards a zero-argument loader.
  // Scope the bypass to this call, never to a global "next request".
  static final _refreshScheduleKey = Object();
  static Future<Map<int, List<AnimeSubject>>> refreshWeeklySchedule(
    CatalogScheduleLoader load,
  ) => runZoned(load, zoneValues: {_refreshScheduleKey: true});

  Future<Map<int, List<AnimeSubject>>> weeklySchedule() {
    final scope = _scope();
    final signature = _servicesSignature(_services);
    final weekKey = _scheduleWeekKey(_now());
    final operationKey = '${scope.epoch}|$weekKey|$signature';
    final existing = _scheduleLoads[operationKey];
    if (existing != null) return existing;
    if (Zone.current[_refreshScheduleKey] != true) {
      final cached = _readScheduleCache(signature, weekKey);
      if (cached != null) return Future.value(cached);
    }

    late final Future<Map<int, List<AnimeSubject>>> task;
    void checkCurrent() {
      _ensureScope(scope);
      if (!identical(_scheduleLoads[operationKey], task) ||
          weekKey != _scheduleWeekKey(_now())) {
        throw StateError('时间表已变化，请刷新');
      }
    }

    Future<Map<int, List<AnimeSubject>>> fetch() async {
      final raw =
          await _loadSchedule?.call() ?? const <int, List<AnimeSubject>>{};
      checkCurrent();
      final schedule = _normalizeSchedule(raw);
      if (schedule.isNotEmpty) {
        try {
          await _enqueueWrite(
            scope,
            scheduleCacheKey,
            _scheduleCachePayload(
              signature: signature,
              weekKey: weekKey,
              fetchedAt: _now().toUtc().toIso8601String(),
              schedule: schedule,
            ),
          );
        } catch (_) {
          // A storage failure must not hide a successful calendar response.
        }
        checkCurrent();
      }
      return schedule;
    }

    task = fetch().whenComplete(() {
      if (identical(_scheduleLoads[operationKey], task)) {
        _scheduleLoads.remove(operationKey);
      }
    });
    return _scheduleLoads[operationKey] = task;
  }

  Future<AnimeDetailBundle> detail(AnimeSubject subject) {
    final scope = _scope();
    final cacheKey = Object.hash(subject.source, subject.platform, subject.id);
    final cached = _snapshot.selectedSubjects[cacheKey];
    if (cached != null) {
      final token = _detailRecency.remove(cacheKey) ?? Object();
      _detailRecency[cacheKey] = token;
      // Recency is internal bookkeeping, not a new UI snapshot.
      return Future.value(cached);
    }
    return _detailLoads.putIfAbsent(cacheKey, () {
      final services = _services;
      final generation = _detailGeneration;
      return _loadDetail(subject, services)
          .then((base) {
            _ensureScope(scope);
            if (generation != _detailGeneration) {
              throw const AccountException('目录设置已更新，请重新打开详情');
            }
            final token = Object();
            _detailRecency.remove(cacheKey);
            _detailRecency[cacheKey] = token;
            final details = {..._snapshot.selectedSubjects, cacheKey: base};
            while (_detailRecency.length > detailCacheLimit) {
              final oldest = _detailRecency.keys.first;
              _detailRecency.remove(oldest);
              details.remove(oldest);
            }
            _publish(scope, _snapshot.copyWith(selectedSubjects: details));
            _prefetchPlayback(base.subject, base.episodes);
            // Optional cast/staff metadata must not hold up the poster or episodes.
            unawaited(
              _enrichDetail(base, services)
                  .then((enriched) {
                    if (!_isCurrent(scope) ||
                        generation != _detailGeneration ||
                        !identical(_detailRecency[cacheKey], token) ||
                        !identical(
                          _snapshot.selectedSubjects[cacheKey],
                          base,
                        ) ||
                        identical(enriched, base)) {
                      return;
                    }
                    _publish(
                      scope,
                      _snapshot.copyWith(
                        selectedSubjects: {
                          ..._snapshot.selectedSubjects,
                          cacheKey: enriched,
                        },
                      ),
                    );
                  })
                  .onError((_, _) {}),
            );
            return base;
          })
          .whenComplete(() {
            if (_isCurrent(scope) && generation == _detailGeneration) {
              _detailLoads.remove(cacheKey);
            }
          });
    });
  }

  Future<void> refreshHome() async {
    final scope = _scope();
    final refreshVersion = ++_homeRefreshVersion;
    final groups = await Future.wait([
      for (final type in SubjectContentType.values)
        _loadCandidateGroup(
          type,
          _services,
        ).onError((_, _) => const <CatalogCandidate>[]),
    ]);
    if (!_isCurrent(scope) || refreshVersion != _homeRefreshVersion) return;
    final candidates = <SubjectContentType, List<CatalogCandidate>>{
      for (var index = 0; index < SubjectContentType.values.length; index++)
        SubjectContentType.values[index]: _uniqueCandidates([
          ...groups[index],
          if (groups[index].isEmpty)
            ..._snapshot.homeCandidates[SubjectContentType.values[index]] ??
                const <CatalogCandidate>[],
        ]),
    };
    if (candidates.values.every((items) => items.isEmpty)) return;
    final feed = _buildHomeFeed(candidates, fallback: _snapshot.homeFeed);
    final fetchedAt = _now().toUtc().toIso8601String();
    final writes = <Future<void>>[
      _enqueueWrite(scope, _homeFeedStorageKey, {
        'version': _homeFeedCacheVersion,
        'signature': _servicesSignature(_services),
        'fetchedAt': fetchedAt,
        'feed': feed.toJson(),
      }),
    ];
    for (var index = 0; index < SubjectContentType.values.length; index++) {
      if (groups[index].isEmpty) continue;
      final type = SubjectContentType.values[index];
      writes.add(
        _enqueueWrite(
          scope,
          _metadataCacheKey(type),
          _candidateCachePayload(
            signature: _metadataSignature(_metadataKind(type)),
            fetchedAt: fetchedAt,
            candidates: candidates[type] ?? const <CatalogCandidate>[],
            refreshCount: groups[index].length,
          ),
        ),
      );
    }
    await Future.wait(writes);
    if (!_isCurrent(scope) || refreshVersion != _homeRefreshVersion) return;
    _homeFresh = true;
    _publish(
      scope,
      _snapshot.copyWith(homeFeed: feed, homeCandidates: candidates),
    );
  }

  Future<void> applyServices(
    ExternalServiceSettings services, {
    required int contextVersion,
  }) async {
    final scope = _scope();
    if (scope.contextVersion != contextVersion) return;
    final changed =
        _servicesSignature(_services) != _servicesSignature(services);
    _services = services;
    if (!changed) return;
    _homeRefreshVersion++;
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    _scheduleLoads.clear();
    _metadataRefreshes.clear();
    _latestMetadataRefreshes.clear();
    _publish(scope, _snapshot.copyWith(selectedSubjects: const {}));
    await _writeQueue;
    _ensureScope(scope);
    await Future.wait([
      _deleteHomeFeedCaches(),
      _storage.delete(animeMetadataCacheKey),
      _storage.delete(seriesMetadataCacheKey),
      _storage.delete(movieMetadataCacheKey),
    ]);
    _ensureScope(scope);
    unawaited(refreshHome().onError((_, _) {}));
  }

  void clearDetailCache() {
    final scope = _scope();
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    if (_snapshot.selectedSubjects.isEmpty) return;
    _publish(scope, _snapshot.copyWith(selectedSubjects: const {}));
  }

  Future<void> invalidateTmdbCredential() async {
    final scope = _scope();
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    _homeRefreshVersion++;
    _latestMetadataRefreshes.remove(seriesMetadataCacheKey);
    _latestMetadataRefreshes.remove(movieMetadataCacheKey);
    _publish(scope, _snapshot.copyWith(selectedSubjects: const {}));
    await _writeQueue;
    _ensureScope(scope);
    await Future.wait([
      _deleteHomeFeedCaches(),
      _storage.delete(seriesMetadataCacheKey),
      _storage.delete(movieMetadataCacheKey),
    ]);
    _ensureScope(scope);
    if (_services.mediaMetadataEnabled) {
      unawaited(refreshHome().onError((_, _) {}));
    }
  }

  Future<void> invalidateMetadataCache(String kind) {
    final key = switch (kind) {
      'series' => seriesMetadataCacheKey,
      'movie' => movieMetadataCacheKey,
      _ => animeMetadataCacheKey,
    };
    return _storage.delete(key);
  }

  Future<void> settleWrites() => _writeQueue;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _loaded = false;
    _scopeEpoch++;
    _homeRefreshVersion++;
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    _metadataRefreshes.clear();
    _latestMetadataRefreshes.clear();
    _scheduleLoads.clear();
  }

  Future<List<CatalogCandidate>> _metadataCandidates({
    required String key,
    required String signature,
    required SubjectContentType contentType,
    required List<AnimeSubject> fallback,
    required bool waitForRefresh,
  }) async {
    final scope = _scope();
    final cached = _readSubjectCache(key, signature);
    final storedCandidates = cached.candidates
        .where(
          (item) =>
              item.contentType == contentType &&
              subjectMatchesContentType(item.subject, contentType),
        )
        .toList(growable: false);
    final liveCandidates = cachedCandidates(contentType)
        .where(
          (item) =>
              item.contentType == contentType &&
              subjectMatchesContentType(item.subject, contentType),
        )
        .toList(growable: false);
    final fallbackCandidates = _subjectsOfType(
      fallback,
      contentType,
    ).map((subject) => CatalogCandidate(subject: subject));
    final initial = _uniqueCandidates(
      storedCandidates.isNotEmpty
          ? storedCandidates
          : liveCandidates.isNotEmpty
          ? liveCandidates
          : fallbackCandidates,
    );
    if (cached.fresh) return initial;
    final refresh = _refreshSubjectCache(
      scope,
      key,
      signature,
      contentType,
    ).onError((_, _) => const <CatalogCandidate>[]);
    if (!waitForRefresh) {
      unawaited(refresh);
      return initial;
    }
    final refreshed = (await refresh)
        .where(
          (item) =>
              item.contentType == contentType &&
              subjectMatchesContentType(item.subject, contentType),
        )
        .toList(growable: false);
    _ensureScope(scope);
    return refreshed.isEmpty ? initial : refreshed;
  }

  Future<List<CatalogCandidate>> _refreshSubjectCache(
    _CatalogScope scope,
    String key,
    String signature,
    SubjectContentType type,
  ) {
    final services = _services;
    final operationKey = '$key\u0000$signature';
    final active = _metadataRefreshes[operationKey];
    if (active != null && identical(_latestMetadataRefreshes[key], active)) {
      return active;
    }
    late final Future<List<CatalogCandidate>> task;
    task = () async {
      final refreshed = _uniqueCandidates(
        await _loadCandidateGroup(type, services),
      );
      if (refreshed.isEmpty || !_isCurrent(scope)) {
        return const <CatalogCandidate>[];
      }
      final candidates = refreshed;
      if (!identical(_latestMetadataRefreshes[key], task)) {
        return const <CatalogCandidate>[];
      }
      await _enqueueWrite(
        scope,
        key,
        _candidateCachePayload(
          signature: signature,
          fetchedAt: _now().toUtc().toIso8601String(),
          candidates: candidates,
          refreshCount: refreshed.length,
        ),
      );
      if (_isCurrent(scope) && identical(_latestMetadataRefreshes[key], task)) {
        _publish(
          scope,
          _snapshot.copyWith(
            homeCandidates: {..._snapshot.homeCandidates, type: candidates},
          ),
        );
      }
      return _isCurrent(scope) && identical(_latestMetadataRefreshes[key], task)
          ? candidates
          : const <CatalogCandidate>[];
    }();
    _metadataRefreshes[operationKey] = task;
    _latestMetadataRefreshes[key] = task;
    return task.whenComplete(() {
      if (identical(_metadataRefreshes[operationKey], task)) {
        _metadataRefreshes.remove(operationKey);
      }
      if (identical(_latestMetadataRefreshes[key], task)) {
        _latestMetadataRefreshes.remove(key);
      }
    });
  }

  _HomeFeedCacheSnapshot _readHomeFeedCache(String signature) {
    final value = _storage.get(_homeFeedStorageKey);
    if (value is! Map ||
        value['version'] != _homeFeedCacheVersion ||
        value['signature']?.toString() != signature ||
        value['feed'] is! Map) {
      return const _HomeFeedCacheSnapshot();
    }
    try {
      final feed = AnimeHomeFeed.fromJson(
        (value['feed'] as Map).cast<String, dynamic>(),
      );
      final fetchedAt = DateTime.tryParse(value['fetchedAt']?.toString() ?? '');
      final age = fetchedAt == null
          ? null
          : _now().toUtc().difference(fetchedAt.toUtc());
      return _HomeFeedCacheSnapshot(
        feed: feed,
        fresh: age != null && !age.isNegative && age <= _homeFeedCacheTtl,
      );
    } catch (_) {
      return const _HomeFeedCacheSnapshot();
    }
  }

  Map<int, List<AnimeSubject>>? _readScheduleCache(
    String signature,
    String weekKey,
  ) {
    final Object? value;
    try {
      value = _storage.get(scheduleCacheKey);
    } catch (_) {
      return null;
    }
    if (value is! Map ||
        value['version'] != _scheduleCacheVersion ||
        value['signature']?.toString() != signature ||
        value['weekKey']?.toString() != weekKey ||
        value['days'] is! Map) {
      return null;
    }
    final fetchedAt = DateTime.tryParse(value['fetchedAt']?.toString() ?? '');
    if (fetchedAt == null) return null;
    final age = _now().difference(fetchedAt);
    if (age.isNegative || age >= _scheduleCacheTtl) return null;

    final schedule = <int, List<AnimeSubject>>{};
    final days = value['days'] as Map;
    for (final entry in days.entries) {
      final day = int.tryParse(entry.key.toString());
      final rawItems = entry.value;
      if (day == null || day < 0 || day > 6 || rawItems is! List) continue;
      final subjects = <AnimeSubject>[];
      for (final raw in rawItems) {
        if (raw is! Map) continue;
        try {
          final subject = AnimeSubject.fromJson(raw.cast<String, dynamic>());
          subjects.add(subject);
        } catch (_) {
          // Preserve the rest of a valid calendar when one row is malformed.
        }
      }
      schedule[day] = subjects;
    }
    final result = _normalizeSchedule(schedule);
    return result.isEmpty ? null : result;
  }

  Map<String, Object?> _scheduleCachePayload({
    required String signature,
    required String weekKey,
    required String fetchedAt,
    required Map<int, List<AnimeSubject>> schedule,
  }) => {
    'version': _scheduleCacheVersion,
    'signature': signature,
    'weekKey': weekKey,
    'fetchedAt': fetchedAt,
    'days': {
      for (final entry in schedule.entries)
        entry.key.toString(): entry.value
            .map((subject) => subject.toJson())
            .toList(growable: false),
    },
  };

  Map<int, List<AnimeSubject>> _normalizeSchedule(
    Map<int, List<AnimeSubject>> schedule,
  ) {
    final normalized = <int, List<AnimeSubject>>{};
    for (final entry in schedule.entries) {
      if (entry.key < 0 || entry.key > 6) continue;
      final subjects = _uniqueSubjects(
        entry.value.where((item) => item.id > 0),
      );
      if (subjects.isNotEmpty) normalized[entry.key] = subjects;
    }
    return _freezeSchedule(normalized);
  }

  Map<int, List<AnimeSubject>> _freezeSchedule(
    Map<int, List<AnimeSubject>> schedule,
  ) => Map.unmodifiable({
    for (final entry in schedule.entries)
      entry.key: List<AnimeSubject>.unmodifiable(entry.value),
  });

  String _scheduleWeekKey(DateTime value) {
    final day = DateTime.utc(
      value.year,
      value.month,
      value.day - value.weekday % 7,
    );
    final month = day.month.toString().padLeft(2, '0');
    final date = day.day.toString().padLeft(2, '0');
    return '${day.year}-$month-$date';
  }

  _SubjectCacheSnapshot _readSubjectCache(String key, String signature) {
    final value = _storage.get(key);
    if (value is! Map || value['subjects'] is! List) {
      return const _SubjectCacheSnapshot();
    }
    final candidates = <CatalogCandidate>[];
    final rankings = value['rankings'] is List
        ? value['rankings'] as List
        : const <Object?>[];
    final rows = value['subjects'] as List;
    for (var index = 0; index < rows.length; index++) {
      final raw = rows[index];
      if (raw is! Map) continue;
      try {
        final subject = AnimeSubject.fromJson(raw.cast<String, dynamic>());
        if (subject.title.trim().isEmpty) continue;
        final rawRanking = index < rankings.length ? rankings[index] : null;
        final workKey = rawRanking is Map ? rawRanking['workKey'] : null;
        candidates.add(
          CatalogCandidate(
            subject: subject,
            workKey: workKey is String && _hashedWorkKey.hasMatch(workKey)
                ? workKey
                : null,
            evidence: rawRanking is Map
                ? CatalogRankingEvidence.fromJson(
                    rawRanking.cast<String, dynamic>(),
                  )
                : const CatalogRankingEvidence(),
          ),
        );
      } catch (_) {
        // Preserve malformed cache data; skip only the unreadable row.
      }
    }
    final fetchedAt = DateTime.tryParse(value['fetchedAt']?.toString() ?? '');
    final refreshCount = (value['refreshCount'] as num?)?.toInt() ?? 0;
    final ttl = _isSparseMetadataResult(key, refreshCount)
        ? _sparseMetadataCacheTtl
        : _metadataCacheTtl;
    final age = fetchedAt == null ? null : _now().difference(fetchedAt);
    return _SubjectCacheSnapshot(
      candidates: candidates,
      fresh:
          value['version'] == _metadataCacheVersion &&
          value['signature']?.toString() == signature &&
          age != null &&
          !age.isNegative &&
          age <= ttl,
    );
  }

  bool _isSparseMetadataResult(String key, int count) {
    final expected = switch (key) {
      animeMetadataCacheKey => 120,
      seriesMetadataCacheKey => 120,
      movieMetadataCacheKey => 120,
      _ => 1,
    };
    return count < expected;
  }

  List<AnimeSubject> _subjectsOfType(
    Iterable<AnimeSubject> subjects,
    SubjectContentType type,
  ) => _uniqueSubjects(
    subjects.where((subject) => subjectMatchesContentType(subject, type)),
  );

  List<AnimeSubject> _candidateSubjects(
    Iterable<CatalogCandidate> candidates,
  ) => _uniqueSubjects(candidates.map((item) => item.subject));

  Future<List<CatalogCandidate>> _loadCandidateGroup(
    SubjectContentType type,
    ExternalServiceSettings services,
  ) async {
    final loader = _loadCandidates;
    if (loader != null) {
      return (await loader(type, services))
          .where((item) => subjectMatchesContentType(item.subject, type))
          .toList(growable: false);
    }
    return (await _loadHome(type, services))
        .map((subject) => CatalogCandidate(subject: subject, contentType: type))
        .toList(growable: false);
  }

  List<CatalogCandidate> _uniqueCandidates(
    Iterable<CatalogCandidate> candidates,
  ) {
    final byKey = <String, CatalogCandidate>{};
    for (final candidate in candidates) {
      if (candidate.subject.title.trim().isEmpty) continue;
      final current = byKey[candidate.workKey];
      byKey[candidate.workKey] = current == null
          ? candidate
          : current.merge(candidate);
    }
    return List<CatalogCandidate>.unmodifiable(byKey.values);
  }

  Map<String, Object?> _candidateCachePayload({
    required String signature,
    required String fetchedAt,
    required Iterable<CatalogCandidate> candidates,
    required int refreshCount,
  }) {
    final bounded = candidates
        .take(_metadataCacheLimit)
        .toList(growable: false);
    return <String, Object?>{
      'version': _metadataCacheVersion,
      'signature': signature,
      'fetchedAt': fetchedAt,
      'refreshCount': refreshCount,
      'subjects': bounded
          .map((item) => item.subject.toJson())
          .toList(growable: false),
      'rankings': bounded
          .map(
            (item) => {
              ...item.evidence.toJson(),
              // Persist the identity, never raw provider IDs or custom keys.
              if (_hashedWorkKey.hasMatch(item.workKey))
                'workKey': item.workKey,
            },
          )
          .toList(growable: false),
    };
  }

  Map<SubjectContentType, List<CatalogCandidate>> _fallbackCandidatesFromFeed(
    AnimeHomeFeed feed,
  ) {
    final all = <AnimeSubject>[
      feed.hero,
      ...feed.index,
      ...feed.recommended,
      ...feed.recent,
      ...feed.seriesHighlights,
      ...feed.movieHighlights,
    ];
    return <SubjectContentType, List<CatalogCandidate>>{
      for (final type in SubjectContentType.values)
        type: _uniqueCandidates(
          all
              .where((subject) => subjectMatchesContentType(subject, type))
              .map(
                (subject) =>
                    CatalogCandidate(subject: subject, contentType: type),
              ),
        ),
    };
  }

  AnimeHomeFeed _buildHomeFeed(
    Map<SubjectContentType, List<CatalogCandidate>> candidates, {
    required AnimeHomeFeed fallback,
  }) {
    final animeCandidates = candidates[SubjectContentType.anime] ?? const [];
    final seriesCandidates = candidates[SubjectContentType.series] ?? const [];
    final movieCandidates = candidates[SubjectContentType.movie] ?? const [];
    final anime = _candidateSubjects(animeCandidates);
    final series = _candidateSubjects(seriesCandidates);
    final movies = _candidateSubjects(movieCandidates);
    final rankedGroups = <List<CatalogCandidate>>[
      _sortBaseCandidates(animeCandidates),
      _sortBaseCandidates(seriesCandidates),
      _sortBaseCandidates(movieCandidates),
    ];
    final recommended = _candidateSubjects(
      _roundRobinCandidates(rankedGroups, limit: 24),
    );
    final heroPool = _sortBaseCandidates([
      ...animeCandidates,
      ...seriesCandidates,
      ...movieCandidates,
    ]);
    final hero =
        heroPool
            .where((item) => (item.subject.bannerUrl ?? '').trim().isNotEmpty)
            .map((item) => item.subject)
            .firstOrNull ??
        recommended.firstOrNull ??
        anime.firstOrNull ??
        series.firstOrNull ??
        movies.firstOrNull ??
        fallback.hero;
    final recentCandidates = [...animeCandidates]
      ..sort(_compareRecentCandidates);
    final recent = _candidateSubjects(
      recentCandidates,
    ).take(24).toList(growable: false);
    final allRankedSubjects = _uniqueSubjects([
      ..._candidateSubjects(heroPool),
      ...anime,
      ...series,
      ...movies,
    ]);
    final categories = _aggregateCategories(allRankedSubjects);
    final tags = _aggregateTags(allRankedSubjects);
    return AnimeHomeFeed(
      hero: hero,
      recent: recent.isEmpty ? fallback.recent : recent,
      recommended: recommended.isEmpty ? fallback.recommended : recommended,
      index: anime.isEmpty ? fallback.index : anime,
      categories: categories.isEmpty ? fallback.categories : categories,
      tags: tags.isEmpty ? fallback.tags : tags,
      seriesHighlights: series.isEmpty ? fallback.seriesHighlights : series,
      movieHighlights: movies.isEmpty ? fallback.movieHighlights : movies,
    );
  }

  List<AnimeCategory> _aggregateCategories(List<AnimeSubject> subjects) {
    final counts = <String, int>{};
    final covers = <String, List<String>>{};
    for (final subject in subjects) {
      final cover = _subjectCoverUrl(subject);
      final seenForSubject = <String>{};
      for (final category in subject.categories) {
        final name = category.name.trim();
        if (name.isEmpty ||
            _isInternalTagLabel(name) ||
            !seenForSubject.add(name)) {
          continue;
        }
        counts[name] = (counts[name] ?? 0) + 1;
        final existingImage = (category.imageUrl ?? '').trim();
        final candidateCover = existingImage.isNotEmpty ? existingImage : cover;
        if (candidateCover != null) {
          covers.putIfAbsent(name, () => <String>[]).add(candidateCover);
        }
      }
    }
    if (counts.isEmpty) return const [];
    final multiEntries = counts.entries
        .where((entry) => entry.value >= 2)
        .toList(growable: false);
    final entries =
        (multiEntries.length >= 6 ? multiEntries : counts.entries.toList())
          ..sort((a, b) {
            final byCount = b.value.compareTo(a.value);
            return byCount != 0 ? byCount : a.key.compareTo(b.key);
          });
    final usedCovers = <String>{};
    return [
      for (final entry in entries.take(36))
        AnimeCategory(
          name: entry.key,
          count: entry.value,
          imageUrl: _pickDistinctCover(covers[entry.key], usedCovers),
        ),
    ];
  }

  List<AnimeTag> _aggregateTags(List<AnimeSubject> subjects) {
    final counts = <String, int>{};
    final covers = <String, List<String>>{};
    for (final subject in subjects) {
      final cover = _subjectCoverUrl(subject);
      final explicitCoverByTag = <String, String>{
        for (final tag in subject.tags)
          if (tag.name.trim().isNotEmpty &&
              (tag.imageUrl ?? '').trim().isNotEmpty)
            tag.name.trim(): tag.imageUrl!.trim(),
      };
      for (final name in _effectiveSubjectTags(subject)) {
        if (name.isEmpty || _isInternalTagLabel(name)) continue;
        counts[name] = (counts[name] ?? 0) + 1;
        final candidateCover = explicitCoverByTag[name] ?? cover;
        if (candidateCover != null) {
          covers.putIfAbsent(name, () => <String>[]).add(candidateCover);
        }
      }
    }
    if (counts.isEmpty) return const [];
    final multiEntries = counts.entries
        .where((entry) => entry.value >= 2)
        .toList(growable: false);
    final entries =
        (multiEntries.length >= 12 ? multiEntries : counts.entries.toList())
          ..sort((a, b) {
            final byCount = b.value.compareTo(a.value);
            return byCount != 0 ? byCount : a.key.compareTo(b.key);
          });
    final usedCovers = <String>{};
    return [
      for (final entry in entries.take(60))
        AnimeTag(
          name: entry.key,
          count: entry.value,
          imageUrl: _pickDistinctCover(covers[entry.key], usedCovers),
        ),
    ];
  }

  Set<String> _effectiveSubjectTags(AnimeSubject subject) {
    final result = <String>{};
    for (final tag in subject.tags) {
      final name = tag.name.trim();
      if (name.isNotEmpty && !_isInternalTagLabel(name)) {
        result.add(name);
      }
    }
    // Include subject categories as discoverable tags as well so legacy cached
    // or TMDB-backed subjects always populate a rich, clickable tag cloud.
    for (final category in subject.categories) {
      final name = category.name.trim();
      if (name.isNotEmpty && !_isInternalTagLabel(name)) {
        result.add(name);
      }
    }
    return result;
  }

  String? _subjectCoverUrl(AnimeSubject subject) {
    final banner = subject.bannerUrl?.trim() ?? '';
    if (banner.isNotEmpty) return banner;
    final cover = subject.coverUrl?.trim() ?? '';
    return cover.isEmpty ? null : cover;
  }

  String? _pickDistinctCover(List<String>? candidates, Set<String> usedCovers) {
    if (candidates == null || candidates.isEmpty) return null;
    for (final url in candidates) {
      if (usedCovers.add(url)) return url;
    }
    return candidates.first;
  }

  static const _internalTagNames = <String>{
    'bangumi',
    'anilist',
    'jikan',
    'kitsu',
    'cinemeta',
    'tvmaze',
    'wikidata',
    'wikimedia',
    'tmdb',
    'imdb',
    'peertube',
    'archive',
    'myanimelist',
  };

  bool _isInternalTagLabel(String value) =>
      _internalTagNames.contains(value.trim().toLowerCase());

  List<CatalogCandidate> _sortBaseCandidates(
    Iterable<CatalogCandidate> values,
  ) => values.toList(growable: false)
    ..sort((first, second) {
      final byScore = _baseCandidateScore(
        second,
      ).compareTo(_baseCandidateScore(first));
      return byScore != 0 ? byScore : first.workKey.compareTo(second.workKey);
    });

  List<CatalogCandidate> _roundRobinCandidates(
    List<List<CatalogCandidate>> groups, {
    required int limit,
  }) {
    final result = <CatalogCandidate>[];
    final seen = <String>{};
    for (var index = 0; result.length < limit; index++) {
      var added = false;
      for (final group in groups) {
        if (index >= group.length) continue;
        final candidate = group[index];
        if (seen.add(candidate.workKey)) result.add(candidate);
        added = true;
        if (result.length == limit) break;
      }
      if (!added) break;
    }
    return result;
  }

  int _compareRecentCandidates(
    CatalogCandidate first,
    CatalogCandidate second,
  ) {
    final firstRank = _freshListRank(first.evidence);
    final secondRank = _freshListRank(second.evidence);
    if (firstRank != secondRank) return firstRank.compareTo(secondRank);
    final firstDate = DateTime.tryParse(first.subject.date ?? '');
    final secondDate = DateTime.tryParse(second.subject.date ?? '');
    if (firstDate != null || secondDate != null) {
      if (firstDate == null) return 1;
      if (secondDate == null) return -1;
      final byDate = secondDate.compareTo(firstDate);
      if (byDate != 0) return byDate;
    }
    return _baseCandidateScore(second).compareTo(_baseCandidateScore(first));
  }

  int _freshListRank(CatalogRankingEvidence evidence) {
    final ranks = evidence.lists
        .where((item) {
          final kind = item.kind.toLowerCase();
          return kind.contains('daily') ||
              kind.contains('calendar') ||
              kind.contains('airing') ||
              kind.contains('broadcast') ||
              kind.contains('on_the_air') ||
              kind.contains('now_playing');
        })
        .map((item) => item.rank)
        .where((rank) => rank > 0)
        .toList(growable: false);
    return ranks.isEmpty ? 1 << 30 : ranks.reduce((a, b) => a < b ? a : b);
  }

  double _baseCandidateScore(CatalogCandidate candidate) {
    final chart = candidate.evidence.chartScore;
    final rating = ((candidate.subject.ratingScore ?? 0) / 10).clamp(0.0, 1.0);
    final votes = candidate.subject.ratingTotal ?? 0;
    final voteConfidence = votes <= 0 ? 0.0 : votes / (votes + 500);
    return chart > 0
        ? chart
        : (rating * 0.85 + voteConfidence * 0.15).clamp(0.0, 1.0);
  }

  String get _homeFeedStorageKey {
    final account = _accountId?.trim() ?? '';
    return account.isEmpty
        ? homeFeedCacheKey
        : 'account.$account.$homeFeedCacheKey';
  }

  Future<void> _deleteHomeFeedCaches() async {
    final keys = <String>{homeFeedCacheKey, _homeFeedStorageKey};
    await Future.wait(keys.map(_storage.delete));
  }

  String _metadataCacheKey(SubjectContentType type) => switch (type) {
    SubjectContentType.anime => animeMetadataCacheKey,
    SubjectContentType.series => seriesMetadataCacheKey,
    SubjectContentType.movie => movieMetadataCacheKey,
  };

  String _metadataKind(SubjectContentType type) => switch (type) {
    SubjectContentType.anime => 'anime',
    SubjectContentType.series => 'series',
    SubjectContentType.movie => 'movie',
  };

  List<AnimeSubject> get _homeSubjects => _uniqueSubjects([
    _snapshot.homeFeed.hero,
    ..._snapshot.homeFeed.index,
    ..._snapshot.homeFeed.recommended,
    ..._snapshot.homeFeed.recent,
  ]);

  String _metadataSignature(String kind) =>
      '$kind:${_servicesSignature(_services)}';

  String _servicesSignature(ExternalServiceSettings services) =>
      '${SettingsController.servicesSignature(services)}|'
      '${SettingsController.playbackBackendSignature(services)}';

  Future<void> _enqueueWrite(_CatalogScope scope, String key, Object value) {
    final operation = _writeQueue.then((_) async {
      if (!_isCurrent(scope)) return;
      await _storage.put(key, value);
    });
    _writeQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  void _publish(_CatalogScope scope, CatalogSnapshot snapshot) {
    _ensureScope(scope);
    _snapshot = _freeze(snapshot);
    _publishSnapshot(_snapshot);
  }

  CatalogSnapshot _freeze(CatalogSnapshot snapshot) => CatalogSnapshot(
    homeFeed: snapshot.homeFeed,
    selectedSubjects: Map<int, AnimeDetailBundle>.unmodifiable(
      snapshot.selectedSubjects,
    ),
    homeCandidates:
        _loaded && identical(snapshot.homeCandidates, _snapshot.homeCandidates)
        ? _snapshot.homeCandidates
        : Map<SubjectContentType, List<CatalogCandidate>>.unmodifiable({
            for (final entry in snapshot.homeCandidates.entries)
              entry.key: List<CatalogCandidate>.unmodifiable(entry.value),
          }),
  );

  _CatalogScope _scope() {
    _ensureNotDisposed();
    if (!_loaded) throw StateError('CatalogController has not been loaded');
    return _CatalogScope(
      accountId: _accountId,
      contextVersion: _contextVersion,
      epoch: _scopeEpoch,
    );
  }

  bool _isConfigured(_CatalogScope scope) =>
      !_disposed &&
      scope.accountId == _accountId &&
      scope.contextVersion == _contextVersion &&
      scope.epoch == _scopeEpoch;

  bool _isCurrent(_CatalogScope scope) => _loaded && _isConfigured(scope);

  void _ensureConfigured(_CatalogScope scope) {
    if (!_isConfigured(scope)) {
      throw const AccountException('账号已切换，请重新打开内容目录');
    }
  }

  void _ensureScope(_CatalogScope scope) {
    if (!_isCurrent(scope)) {
      throw const AccountException('账号已切换，请在当前账号下重新操作');
    }
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('CatalogController has been disposed');
  }

  List<AnimeSubject> _uniqueSubjects(Iterable<AnimeSubject> subjects) =>
      uniqueCatalogSubjects(
        subjects,
        preferChinese: _services.preferBangumiChinese,
      );
}

final class _CatalogScope {
  const _CatalogScope({
    required this.accountId,
    required this.contextVersion,
    required this.epoch,
  });

  final String? accountId;
  final int contextVersion;
  final int epoch;
}

final class _HomeFeedCacheSnapshot {
  const _HomeFeedCacheSnapshot({this.feed, this.fresh = false});

  final AnimeHomeFeed? feed;
  final bool fresh;
}

final class _SubjectCacheSnapshot {
  const _SubjectCacheSnapshot({this.candidates = const [], this.fresh = false});

  final List<CatalogCandidate> candidates;
  final bool fresh;
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull {
    final iterator = this.iterator;
    return iterator.moveNext() ? iterator.current : null;
  }
}

List<AnimeSubject> uniqueCatalogSubjects(
  Iterable<AnimeSubject> subjects, {
  required bool preferChinese,
}) {
  final keyToIndex = <String, int>{};
  final unique = <AnimeSubject>[];
  for (final subject in subjects) {
    if (subject.title.trim().isEmpty) continue;
    final keys = _subjectIdentityKeys(subject);
    var existingIndex = keyToIndex[keys.first];
    if (existingIndex == null) {
      for (var index = 0; index < unique.length; index++) {
        if (_canMergeCrossSource(unique[index], subject)) {
          existingIndex = index;
          break;
        }
      }
    }
    if (existingIndex == null) {
      final index = unique.length;
      unique.add(subject);
      for (final key in keys) {
        keyToIndex[key] = index;
      }
      continue;
    }
    final merged = _mergeSubjects(
      unique[existingIndex],
      subject,
      preferChinese: preferChinese,
    );
    unique[existingIndex] = merged;
    for (final key in _subjectIdentityKeys(merged)) {
      keyToIndex[key] = existingIndex;
    }
  }
  return unique;
}

Set<String> _subjectIdentityKeys(AnimeSubject subject) {
  final stable = subject.identityKey.trim();
  if (stable.isNotEmpty) return {'stable:$stable'};
  final kind = subjectContentTypeOf(subject).name;
  final year = subject.year == '未知' ? '' : subject.year;
  final titles = <String>{subject.title, subject.originalTitle}
      .map(
        (item) => item.toLowerCase().replaceAll(
          RegExp(r'[^\p{L}\p{N}]', unicode: true),
          '',
        ),
      )
      .where((item) => item.isNotEmpty);
  final keys = titles.map((title) => '$kind:$year:$title').toSet();
  if (keys.isEmpty) keys.add('$kind:$year:${subject.id}');
  return keys;
}

bool _canMergeCrossSource(AnimeSubject first, AnimeSubject second) {
  if (_isDirectPlayable(first) == _isDirectPlayable(second)) return false;
  if (subjectContentTypeOf(first) != subjectContentTypeOf(second)) return false;
  final firstYear = first.year;
  final secondYear = second.year;
  if (firstYear != '未知' && secondYear != '未知' && firstYear != secondYear) {
    return false;
  }
  final firstTitles = _normalizedSubjectTitles(first);
  final secondTitles = _normalizedSubjectTitles(second);
  return firstTitles.any(secondTitles.contains);
}

Set<String> _normalizedSubjectTitles(AnimeSubject subject) =>
    {subject.title, subject.originalTitle}
        .map(
          (item) => item.toLowerCase().replaceAll(
            RegExp(r'[^\p{L}\p{N}]', unicode: true),
            '',
          ),
        )
        .where((item) => item.isNotEmpty)
        .toSet();

AnimeSubject _mergeSubjects(
  AnimeSubject first,
  AnimeSubject second, {
  required bool preferChinese,
}) {
  final firstDirect = _isDirectPlayable(first);
  final secondDirect = _isDirectPlayable(second);
  final firstBangumi = _isBangumiSubject(first);
  final secondBangumi = _isBangumiSubject(second);
  final primary = firstDirect != secondDirect
      ? (firstDirect ? first : second)
      : _subjectQuality(second) > _subjectQuality(first)
      ? second
      : first;
  final secondary = identical(primary, first) ? second : first;
  final bangumiMetadata =
      preferChinese &&
          !firstDirect &&
          !secondDirect &&
          firstBangumi != secondBangumi &&
          subjectMatchesContentType(first, SubjectContentType.anime) &&
          subjectMatchesContentType(second, SubjectContentType.anime)
      ? (firstBangumi ? first : second)
      : null;
  final displayPrimary = bangumiMetadata ?? primary;
  final displaySecondary = identical(displayPrimary, first) ? second : first;
  final title = !preferChinese
      ? primary.title
      : isLikelyChineseTitle(displayPrimary.title)
      ? displayPrimary.title
      : isLikelyChineseTitle(displaySecondary.title)
      ? displaySecondary.title
      : displayPrimary.title;
  final keepBangumiLabels = bangumiMetadata != null;
  final categories = !preferChinese
      ? primary.categories
      : keepBangumiLabels
      ? displayPrimary.categories
      : <String, AnimeCategory>{
          for (final item in primary.categories) item.name: item,
          for (final item in secondary.categories) item.name: item,
        }.values.take(8).toList(growable: false);
  final tags = !preferChinese
      ? primary.tags
      : keepBangumiLabels
      ? displayPrimary.tags
      : <String, AnimeTag>{
          for (final item in primary.tags) item.name: item,
          for (final item in secondary.tags) item.name: item,
        }.values.take(20).toList(growable: false);
  return AnimeSubject(
    id: primary.id,
    title: title,
    originalTitle: primary.originalTitle.trim().isNotEmpty
        ? primary.originalTitle
        : secondary.originalTitle,
    summary: !preferChinese
        ? primary.summary
        : keepBangumiLabels
        ? _preferredBangumiSummary(
            displayPrimary.summary,
            displaySecondary.summary,
          )
        : _preferredLocalizedText(primary.summary, secondary.summary),
    coverUrl:
        _isDirectPlayable(primary) &&
            secondary.source.startsWith('cinemeta:') &&
            secondary.coverUrl != null
        ? secondary.coverUrl
        : primary.coverUrl ?? secondary.coverUrl,
    bannerUrl: primary.bannerUrl ?? secondary.bannerUrl,
    date: primary.date ?? secondary.date,
    platform: primary.platform,
    language: primary.language.trim().isNotEmpty
        ? primary.language
        : secondary.language,
    region: primary.region.trim().isNotEmpty
        ? primary.region
        : secondary.region,
    status: primary.status.trim().isNotEmpty
        ? primary.status
        : secondary.status,
    categories: categories,
    tags: tags,
    totalEpisodes: primary.totalEpisodes > secondary.totalEpisodes
        ? primary.totalEpisodes
        : secondary.totalEpisodes,
    ratingScore: primary.ratingScore ?? secondary.ratingScore,
    ratingRank: primary.ratingRank ?? secondary.ratingRank,
    ratingTotal: primary.ratingTotal ?? secondary.ratingTotal,
    source: primary.source,
    stableKey: primary.identityKey,
    legacyId: primary.legacyId,
    legacyIds: primary.legacyIds,
  );
}

int _subjectQuality(AnimeSubject subject) {
  var score = 0;
  if ((subject.bannerUrl ?? '').isNotEmpty) score += 16;
  if ((subject.coverUrl ?? '').isNotEmpty) score += 8;
  if (isLikelyChineseTitle(subject.title)) score += 4;
  if (!isMetadataPlaceholder(subject.summary) && subject.summary.length >= 80) {
    score += 3;
  }
  if (subject.ratingScore != null) score += 3;
  if (subject.totalEpisodes > 0) score += 2;
  return score;
}

bool _isDirectPlayable(AnimeSubject subject) =>
    subject.source.startsWith('archive:') ||
    subject.source.startsWith('peertube:') ||
    subject.source.startsWith('commons:');

bool _isBangumiSubject(AnimeSubject subject) {
  final source = subject.source.trim().toLowerCase();
  return source == 'bangumi' || source.startsWith('bangumi:');
}

String _preferredLocalizedText(String first, String second) {
  final firstPlaceholder = isMetadataPlaceholder(first);
  final secondPlaceholder = isMetadataPlaceholder(second);
  if (firstPlaceholder != secondPlaceholder) {
    return firstPlaceholder ? second : first;
  }
  final firstChinese = isLikelyChineseText(first);
  final secondChinese = isLikelyChineseText(second);
  if (firstChinese != secondChinese) return firstChinese ? first : second;
  return first.length >= second.length ? first : second;
}

String _preferredBangumiSummary(String bangumi, String fallback) {
  if (isLikelyChineseText(bangumi)) return bangumi;
  if (isLikelyChineseText(fallback)) return fallback;
  return isMetadataPlaceholder(bangumi) ? bangumi : '暂无中文简介。';
}
