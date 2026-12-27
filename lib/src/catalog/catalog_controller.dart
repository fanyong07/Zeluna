import 'dart:async';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../accounts/local_account_repository.dart';
import '../core/identity/account_scope.dart';
import '../core/identity/stable_identity.dart';
import '../data/chinese_text.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/recommendation_models.dart';
import '../settings/settings_controller.dart';
import 'catalog_detail.dart';
import 'catalog_query.dart';
import 'subject_playability.dart';
export 'catalog_detail.dart';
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
      SubjectContentType? scope,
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

/// Region genres are provider-facing labels in the UI and are understood by
/// the catalogue endpoint. Keep the original query intact so the server can
/// apply its complete region-aware index before any local fallback filtering.
CatalogQuery catalogQueryForProvider(CatalogQuery query) {
  return query;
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
  // A populated region is authoritative. Falling back to language here would
  // make US and GB English-language titles match both regional categories.
  if (region.isNotEmpty) return false;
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

/// Keep equality structural. Hash codes collide and numeric provider IDs can
/// be temporary until a detail endpoint supplies the canonical identity.
typedef CatalogDetailKey = (String, String, int, String, Object?);

CatalogDetailKey catalogDetailKey(AnimeSubject subject) => (
  subject.source,
  subject.platform,
  subject.id,
  subject.identityKey,
  subject.id == 0 && (subject.stableKey?.trim().isEmpty ?? true)
      ? subject
      : null,
);

typedef _SearchKey = (String, SubjectContentType?);

final class CatalogSnapshot {
  const CatalogSnapshot({
    required this.homeFeed,
    this.selectedSubjects = const {},
    this.homeCandidates = const {},
  });

  final AnimeHomeFeed homeFeed;
  final Map<CatalogDetailKey, AnimeDetailBundle> selectedSubjects;
  final Map<SubjectContentType, List<CatalogCandidate>> homeCandidates;

  CatalogSnapshot copyWith({
    AnimeHomeFeed? homeFeed,
    Map<CatalogDetailKey, AnimeDetailBundle>? selectedSubjects,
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
  final _scope = AccountScopeGate<CatalogController>(
    notLoaded: 'CatalogController has not been loaded',
    closed: 'CatalogController has been disposed',
    interrupted: () => const AccountException('账号已切换，请重新打开内容目录'),
    stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
  );
  Future<void>? _homeRefresh;
  DateTime? _homeFetchedAt;
  late AnimeHomeFeed _fallbackHome;
  // Bounded by the three content types. Snapshots are immutable, and the
  // timestamp is checked on each visit, including after device clock changes.
  final _metadata = <SubjectContentType, _SubjectCacheSnapshot>{};
  final _metadataRefreshes =
      <SubjectContentType, Future<List<CatalogCandidate>>>{};
  final _detailLoads = <CatalogDetailKey, Future<AnimeDetailBundle>>{};
  final _searchLoads = <_SearchKey, Future<List<AnimeSubject>>>{};
  _SearchKey? _latestSearch;
  (_SearchKey, DateTime, List<AnimeSubject>)? _recentSearch;
  final _scheduleLoads = <String, Future<Map<int, List<AnimeSubject>>>>{};
  // Insertion order is least-to-most recently accessed. Tokens also revoke an
  // evicted load's optional enrichment, even if a reload reuses its base object.
  final _detailRecency = <CatalogDetailKey, Object>{};
  var _detailGeneration = 0;
  Future<void> _writeQueue = Future<void>.value();

  CatalogSnapshot get snapshot => _snapshot;
  bool get homeFresh {
    final fetchedAt = _homeFetchedAt;
    if (fetchedAt == null) return false;
    final age = _now().difference(fetchedAt);
    return !age.isNegative && age <= _homeFeedCacheTtl;
  }

  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;

  Future<CatalogLoadResult> loadForAccount({
    required String? accountId,
    required int contextVersion,
    required ExternalServiceSettings services,
    required AnimeHomeFeed fallbackHomeFeed,
  }) async {
    final scope = _scope.begin(accountId, contextVersion);
    _services = services;
    _clearRequests();
    await _writeQueue;
    _scope.ensureConfigured(scope);
    final cached = _readHomeFeedCache(_servicesSignature(services));
    final feed = cached.feed ?? fallbackHomeFeed;
    for (final type in SubjectContentType.values) {
      _metadata[type] = _readSubjectCache(type);
    }
    _snapshot = _freeze(
      CatalogSnapshot(homeFeed: feed, homeCandidates: _candidatesForFeed(feed)),
    );
    _homeFetchedAt = cached.fetchedAt;
    _fallbackHome = fallbackHomeFeed;
    _scope.ready(scope);
    return CatalogLoadResult(snapshot: _snapshot, homeFresh: homeFresh);
  }

  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) {
    final context = _scope.capture();
    final query = keyword.trim();
    if (query.isEmpty) return Future.value(const []);
    final key = (query, scope);
    _latestSearch = key;
    // A just-completed suggestion is also the submitted query. Keep at most
    // one positive result in memory; failures and empty results are retryable.
    final recent = _recentSearch;
    if (recent != null && recent.$1 == key) {
      final age = _now().difference(recent.$2);
      if (!age.isNegative && age < const Duration(seconds: 3)) {
        return Future.value(recent.$3);
      }
    }
    return _searchLoads.putIfAbsent(key, () async {
      try {
        final result = await Future<List<AnimeSubject>>.sync(
          () => _search(query, _services, scope),
        );
        _scope.ensureCurrent(context);
        final subjects = List<AnimeSubject>.unmodifiable(result);
        if (subjects.isNotEmpty && _latestSearch == key) {
          _recentSearch = (key, _now(), subjects);
        }
        return subjects;
      } finally {
        if (_scope.isCurrent(context)) _searchLoads.remove(key);
      }
    });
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
    final scope = _scope.capture();
    final live = cachedCandidates(type);
    if (type != SubjectContentType.anime && !_services.mediaMetadataEnabled) {
      final fallback = type == SubjectContentType.series
          ? _fallbackSeries
          : _fallbackMovies;
      return _uniqueCandidates([
        ...live.where(
          (candidate) =>
              candidate.contentType == type &&
              subjectMatchesContentType(candidate.subject, type),
        ),
        ..._subjectsOfType(fallback, type).map(
          (subject) => CatalogCandidate(subject: subject, contentType: type),
        ),
      ]);
    }
    final cached = _metadata[type];
    if (cached != null && cached.freshAt(_now())) return cached.candidates;
    final stored = cached?.candidates;
    final initial = stored != null && stored.isNotEmpty
        ? stored
        : live.isNotEmpty
        ? live
        : _uniqueCandidates(
            _subjectsOfType(switch (type) {
              SubjectContentType.anime => _homeSubjects,
              SubjectContentType.series => _fallbackSeries,
              SubjectContentType.movie => _fallbackMovies,
            }, type).map((item) => CatalogCandidate(subject: item)),
          );
    final refresh = _refreshSubjectCache(scope, type);
    if (!waitForRefresh) {
      unawaited(refresh);
      return initial;
    }
    final result = await refresh;
    _scope.ensureCurrent(scope);
    return result.isEmpty ? initial : result;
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
    final scope = _scope.capture();
    final loader = _loadQuery;
    if (loader == null) throw StateError('片库查询暂不可用');
    final page = await loader(
      catalogQueryForProvider(query),
      _services,
      cursor,
    );
    _scope.ensureCurrent(scope);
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
    final scope = _scope.capture();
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
      if (!identical(_scheduleLoads[operationKey], task) ||
          weekKey != _scheduleWeekKey(_now())) {
        throw StateError('时间表已变化，请刷新');
      }
      _scope.ensureCurrent(scope);
    }

    Future<Map<int, List<AnimeSubject>>> fetch() async {
      final raw =
          await _loadSchedule?.call() ?? const <int, List<AnimeSubject>>{};
      checkCurrent();
      final schedule = _normalizeSchedule(raw);
      if (schedule.isNotEmpty) {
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
    final scope = _scope.capture();
    final cacheKey = catalogDetailKey(subject);
    final cached = _snapshot.selectedSubjects[cacheKey];
    if (cached != null && cached is! ProvisionalCatalogDetail) {
      final token = _detailRecency.remove(cacheKey) ?? Object();
      _detailRecency[cacheKey] = token;
      // Recency is internal bookkeeping, not a new UI snapshot.
      return Future.value(cached);
    }
    return _detailLoads.putIfAbsent(cacheKey, () {
      final services = _services;
      final generation = _detailGeneration;
      final requestSubject = cached is CatalogDetailPending
          ? cached.subject
          : subject;
      return _loadDetail(requestSubject, services)
          .then((base) {
            _scope.ensureCurrent(scope);
            if (generation != _detailGeneration) {
              throw const AccountException('目录设置已更新，请重新打开详情');
            }
            // An interrupted retry must not re-enable guessed episode
            // numbers after the server explicitly reported an unfilled list.
            if (cached is CatalogDetailPending &&
                base is CatalogOfflineDetail) {
              return cached;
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
            if (base is CatalogDetailPending) return base;
            _prefetchPlayback(base.subject, base.episodes);
            // Optional cast/staff metadata must not hold up the poster or episodes.
            unawaited(
              _enrichDetail(base, services)
                  .then((enriched) {
                    if (!_scope.isCurrent(scope) ||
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
            if (_scope.isCurrent(scope) && generation == _detailGeneration) {
              _detailLoads.remove(cacheKey);
            }
          });
    });
  }

  Future<void> refreshHome() {
    final scope = _scope.capture();
    return _homeRefresh ??= _refreshHome(scope).whenComplete(() {
      if (_scope.isCurrent(scope)) _homeRefresh = null;
    });
  }

  Future<void> _refreshHome(_CatalogScope scope) async {
    final previous = {..._metadata};
    await Future.wait([
      for (final type in SubjectContentType.values)
        _refreshSubjectCache(scope, type),
    ]);
    if (!_scope.isCurrent(scope)) return;
    // Assemble from the current revisions. A category may have been
    // invalidated and replaced while a different provider was still pending.
    final changed = {
      for (final entry in _metadata.entries)
        if (!identical(previous[entry.key], entry.value))
          entry.key: entry.value.candidates,
    };
    if (changed.isEmpty) return;
    final candidates = {
      for (final type in SubjectContentType.values)
        type: changed[type] ?? cachedCandidates(type),
    };
    final feed = _buildHomeFeed(candidates, fallback: _snapshot.homeFeed);
    // A usable partial page can be persisted, but cannot extend the lifetime
    // of stale fallback rows. A complete outage leaves the prior feed intact.
    _homeFetchedAt = changed.length == SubjectContentType.values.length
        ? _now().toUtc()
        : null;
    _publish(
      scope,
      _snapshot.copyWith(homeFeed: feed, homeCandidates: candidates),
    );
    await _enqueueWrite(scope, _homeFeedStorageKey, {
      'version': _homeFeedCacheVersion,
      'signature': _servicesSignature(_services),
      if (_homeFetchedAt != null)
        'fetchedAt': _homeFetchedAt!.toIso8601String(),
      'feed': feed.toJson(),
    });
  }

  void _clearRequests() {
    _homeRefresh = null;
    _homeFetchedAt = null;
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    _scheduleLoads.clear();
    _searchLoads.clear();
    _latestSearch = null;
    _recentSearch = null;
    _metadata.clear();
    _metadataRefreshes.clear();
  }

  void _changeCatalog({bool resetFeed = false}) {
    _scope.invalidate();
    _clearRequests();
    _publish(
      _scope.capture(),
      resetFeed
          ? CatalogSnapshot(
              homeFeed: _fallbackHome,
              homeCandidates: _candidatesForFeed(_fallbackHome),
            )
          : _snapshot.copyWith(selectedSubjects: const {}),
    );
  }

  Future<void> applyServices(
    ExternalServiceSettings services, {
    required int contextVersion,
  }) async {
    if (_scope.capture().contextVersion != contextVersion) return;
    final changed =
        _servicesSignature(_services) != _servicesSignature(services);
    final resetFeed =
        SettingsController.playbackBackendSignature(_services) !=
        SettingsController.playbackBackendSignature(services);
    _services = services;
    if (!changed) return;
    _changeCatalog(resetFeed: resetFeed);
    final scope = _scope.capture();
    await _writeQueue;
    _scope.ensureCurrent(scope);
    await Future.wait([
      _deleteHomeFeedCaches(),
      _storage.delete(animeMetadataCacheKey),
      _storage.delete(seriesMetadataCacheKey),
      _storage.delete(movieMetadataCacheKey),
    ]);
    _scope.ensureCurrent(scope);
    unawaited(refreshHome().onError((_, _) {}));
  }

  void clearDetailCache() {
    final scope = _scope.capture();
    _detailGeneration++;
    _detailLoads.clear();
    _detailRecency.clear();
    if (_snapshot.selectedSubjects.isEmpty) return;
    _publish(scope, _snapshot.copyWith(selectedSubjects: const {}));
  }

  Future<void> invalidateTmdbCredential() async {
    _changeCatalog();
    final scope = _scope.capture();
    await _writeQueue;
    _scope.ensureCurrent(scope);
    await Future.wait([
      _deleteHomeFeedCaches(),
      _storage.delete(seriesMetadataCacheKey),
      _storage.delete(movieMetadataCacheKey),
    ]);
    _scope.ensureCurrent(scope);
    if (_services.mediaMetadataEnabled) {
      unawaited(refreshHome().onError((_, _) {}));
    }
  }

  Future<void> invalidateMetadataCache(String kind) {
    final type =
        SubjectContentType.values.where((t) => t.name == kind).firstOrNull ??
        SubjectContentType.anime;
    _metadata.remove(type);
    _metadataRefreshes.remove(type);
    return _queueStorage(
      _scope.capture(),
      () => _storage.delete(_metadataCacheKey(type)),
    );
  }

  Future<void> settleWrites() => _writeQueue;

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _clearRequests();
  }

  Future<List<CatalogCandidate>> _refreshSubjectCache(
    _CatalogScope scope,
    SubjectContentType type,
  ) {
    final pending = _metadataRefreshes[type];
    if (pending != null) return pending;
    late final Future<List<CatalogCandidate>> task;
    bool current() =>
        _scope.isCurrent(scope) && identical(_metadataRefreshes[type], task);

    Future<List<CatalogCandidate>> fetch() async {
      final List<CatalogCandidate> candidates;
      try {
        candidates = _uniqueCandidates(
          await _loadCandidateGroup(type, _services),
        );
      } catch (_) {
        return const [];
      }
      if (candidates.isEmpty || !current()) return const [];
      final fetchedAt = _now().toUtc();
      await _enqueueWrite(
        scope,
        _metadataCacheKey(type),
        _candidateCachePayload(
          signature: _metadataSignature(type.name),
          fetchedAt: fetchedAt.toIso8601String(),
          candidates: candidates,
          refreshCount: candidates.length,
        ),
      );
      if (!current()) return const [];
      _metadata[type] = _SubjectCacheSnapshot(
        candidates: candidates,
        fetchedAt: fetchedAt,
      );
      // Home owns a single composed publication when both views are active.
      if (_homeRefresh == null) {
        _publish(
          scope,
          _snapshot.copyWith(
            homeCandidates: {..._snapshot.homeCandidates, type: candidates},
          ),
        );
      }
      return candidates;
    }

    task = fetch().whenComplete(() {
      if (current()) _metadataRefreshes.remove(type);
    });
    return _metadataRefreshes[type] = task;
  }

  ({AnimeHomeFeed? feed, DateTime? fetchedAt}) _readHomeFeedCache(
    String signature,
  ) {
    const missing = (feed: null, fetchedAt: null);
    final value = _storage.get(_homeFeedStorageKey);
    if (value is! Map ||
        value['version'] != _homeFeedCacheVersion ||
        value['signature']?.toString() != signature ||
        value['feed'] is! Map) {
      return missing;
    }
    try {
      final feed = AnimeHomeFeed.fromJson(
        (value['feed'] as Map).cast<String, dynamic>(),
      );
      final fetchedAt = DateTime.tryParse(value['fetchedAt']?.toString() ?? '');
      return (feed: feed, fetchedAt: fetchedAt);
    } catch (_) {
      return missing;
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

  _SubjectCacheSnapshot _readSubjectCache(SubjectContentType type) {
    final value = _storage.get(_metadataCacheKey(type));
    if (value is! Map ||
        value['subjects'] is! List ||
        value['signature'] != _metadataSignature(type.name)) {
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
            evidence:
                rawRanking is Map &&
                    rawRanking.length >
                        (rawRanking.containsKey('workKey') ? 1 : 0)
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
    return _SubjectCacheSnapshot(
      candidates: _uniqueCandidates(
        candidates.where((c) => c.contentType == type),
      ),
      fetchedAt: value['version'] == _metadataCacheVersion ? fetchedAt : null,
    );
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
        .where((subject) => subjectMatchesContentType(subject, type))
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

  Map<SubjectContentType, List<CatalogCandidate>> _candidatesForFeed(
    AnimeHomeFeed feed,
  ) {
    final result = <SubjectContentType, List<CatalogCandidate>>{};
    final missing = <SubjectContentType, List<CatalogCandidate>>{};
    for (final type in SubjectContentType.values) {
      final rows = _metadata[type]?.candidates;
      if (rows != null && rows.isNotEmpty) {
        result[type] = rows;
      } else {
        missing[type] = [];
      }
    }
    if (missing.isEmpty) return result;
    // Derive work IDs and recommendation features only for missing sections.
    for (final subject in [
      feed.hero,
      ...feed.index,
      ...feed.recommended,
      ...feed.recent,
      ...feed.seriesHighlights,
      ...feed.movieHighlights,
    ]) {
      final type = subjectContentTypeOf(subject);
      missing[type]?.add(CatalogCandidate(subject: subject, contentType: type));
    }
    for (final entry in missing.entries) {
      result[entry.key] = _uniqueCandidates(entry.value);
    }
    return result;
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
    // One global ordering also gives the exact relative order within each
    // content group. Compute each evidence score once before sorting.
    final groups = [animeCandidates, seriesCandidates, movieCandidates];
    final ordered =
        [
          for (final (index, group) in groups.indexed)
            for (final item in group) (index, item, _baseCandidateScore(item)),
        ]..sort((a, b) {
          final byScore = b.$3.compareTo(a.$3);
          return byScore != 0 ? byScore : a.$2.workKey.compareTo(b.$2.workKey);
        });
    final rankedGroups = [for (final _ in groups) <CatalogCandidate>[]];
    for (final (index, item, _) in ordered) {
      rankedGroups[index].add(item);
    }
    final recommended = _candidateSubjects(
      _roundRobinCandidates(rankedGroups, limit: 24),
    );
    final heroPool = ordered.map((row) => row.$2);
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
    final recentCandidates =
        [
          for (final item in animeCandidates)
            (
              item,
              _freshListRank(item.evidence),
              DateTime.tryParse(item.subject.date ?? ''),
              _baseCandidateScore(item),
            ),
        ]..sort((a, b) {
          final rank = a.$2.compareTo(b.$2);
          if (rank != 0) return rank;
          final left = a.$3;
          final right = b.$3;
          if (left != null && right != null) {
            final date = right.compareTo(left);
            if (date != 0) return date;
          } else if (left != right) {
            return left == null ? 1 : -1;
          }
          return b.$4.compareTo(a.$4);
        });
    final recent = _candidateSubjects(
      recentCandidates.map((row) => row.$1),
    ).take(24).toList(growable: false);
    final ranked = _candidateSubjects(heroPool);
    // A second pass changes the aggregate only when identities were merged
    // or duplicate/capped labels require the legacy conflict resolution.
    final allRankedSubjects =
        ranked.length == ordered.length &&
            (!_services.preferBangumiChinese || ranked.every(_simpleLabels))
        ? ranked
        : _uniqueSubjects([...ranked, ...anime, ...series, ...movies]);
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

  bool _simpleLabels(AnimeSubject s) =>
      s.categories.length <= 8 &&
      s.tags.length <= 20 &&
      {for (final item in s.categories) item.name}.length ==
          s.categories.length &&
      {for (final item in s.tags) item.name}.length == s.tags.length;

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

  int _freshListRank(CatalogRankingEvidence evidence) {
    int? rank;
    for (final item in evidence.lists) {
      if (item.rank <= 0 || (rank != null && item.rank >= rank)) continue;
      final kind = item.kind.toLowerCase();
      if (kind.contains('daily') ||
          kind.contains('calendar') ||
          kind.contains('airing') ||
          kind.contains('broadcast') ||
          kind.contains('on_the_air') ||
          kind.contains('now_playing')) {
        rank = item.rank;
      }
    }
    return rank ?? 1 << 30;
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
    final account = _scope.accountId?.trim() ?? '';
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

  Future<void> _queueStorage(
    _CatalogScope scope,
    Future<void> Function() write,
  ) {
    final operation = _writeQueue.then((_) async {
      if (_scope.isCurrent(scope)) await write();
    });
    _writeQueue = operation.onError((_, _) {});
    return operation;
  }

  Future<void> _enqueueWrite(_CatalogScope scope, String key, Object value) {
    // Cached data is disposable. A full disk cannot hide a valid response.
    unawaited(_queueStorage(scope, () => _storage.put(key, value)));
    return _writeQueue;
  }

  void _publish(_CatalogScope scope, CatalogSnapshot snapshot) {
    _scope.ensureCurrent(scope);
    _snapshot = _freeze(snapshot);
    _publishSnapshot(_snapshot);
  }

  CatalogSnapshot _freeze(CatalogSnapshot snapshot) => CatalogSnapshot(
    homeFeed: snapshot.homeFeed,
    selectedSubjects: Map<CatalogDetailKey, AnimeDetailBundle>.unmodifiable(
      snapshot.selectedSubjects,
    ),
    homeCandidates:
        _scope.loaded &&
            identical(snapshot.homeCandidates, _snapshot.homeCandidates)
        ? _snapshot.homeCandidates
        : Map<SubjectContentType, List<CatalogCandidate>>.unmodifiable({
            for (final entry in snapshot.homeCandidates.entries)
              entry.key: List<CatalogCandidate>.unmodifiable(entry.value),
          }),
  );

  List<AnimeSubject> _uniqueSubjects(Iterable<AnimeSubject> subjects) =>
      uniqueCatalogSubjects(
        subjects,
        preferChinese: _services.preferBangumiChinese,
      );
}

typedef _CatalogScope = AccountScope<CatalogController>;

final class _SubjectCacheSnapshot {
  const _SubjectCacheSnapshot({this.candidates = const [], this.fetchedAt});

  final List<CatalogCandidate> candidates;
  final DateTime? fetchedAt;

  bool freshAt(DateTime now) {
    final fetched = fetchedAt;
    if (candidates.isEmpty || fetched == null) return false;
    final ttl = candidates.length < 120
        ? CatalogController._sparseMetadataCacheTtl
        : CatalogController._metadataCacheTtl;
    final age = now.difference(fetched);
    return !age.isNegative && age <= ttl;
  }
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
  final rows = subjects is List<AnimeSubject>
      ? subjects
      : subjects.toList(growable: false);
  final byId = <String, int>{};
  final unique = <AnimeSubject>[];
  // Cross-provider title matching applies only to a direct source paired
  // with metadata. Pure metadata pages never need to normalise a title.
  final mixed = rows.any(_isDirectPlayable) && !rows.every(_isDirectPlayable);
  final aliases = <(bool, SubjectContentType, String), Set<int>>{};
  for (final subject in rows) {
    if (subject.title.trim().isEmpty) continue;
    final id = subject.identityKey;
    var index = byId[id];
    var keys = mixed ? _aliasKeys(subject) : null;
    if (index == null && keys != null) {
      final year = subject.year;
      for (final (direct, type, title) in keys) {
        final matches = aliases[(!direct, type, title)];
        if (matches == null) continue;
        for (final i in matches) {
          // Retain provider order even when the original title matches an
          // earlier candidate than the translated title.
          if (index != null && i >= index) continue;
          final otherYear = unique[i].year;
          if (year == '未知' || otherYear == '未知' || year == otherYear) index = i;
        }
      }
    }
    if (index == null) {
      index = unique.length;
      byId[id] = index;
      unique.add(subject);
    } else {
      final previous = unique[index];
      if (mixed) {
        for (final key in _aliasKeys(previous)) {
          aliases[key]?.remove(index);
        }
      }
      final merged = _mergeSubjects(
        previous,
        subject,
        preferChinese: preferChinese,
      );
      unique[index] = merged;
      byId[merged.identityKey] = index;
      if (mixed) keys = _aliasKeys(merged);
    }
    if (keys != null) {
      for (final key in keys) {
        (aliases[key] ??= <int>{}).add(index);
      }
    }
  }
  return unique;
}

// A Unicode property scan is expensive for every translated and original
// title. ASCII and basic Han cover most entries. Everything else retains
// Unicode letter/number matching, including supplementary-plane characters.
final _otherAlphabet = RegExp(r'[^\x00-\x7F\u4E00-\u9FFF]');
final _simpleSeparators = RegExp(r'[^a-z0-9\u4E00-\u9FFF]');
final _unicodeSeparators = RegExp(r'[^\p{L}\p{N}]', unicode: true);

String _aliasTitle(String raw) {
  final text = raw.toLowerCase();
  final separators = _otherAlphabet.hasMatch(text)
      ? _unicodeSeparators
      : _simpleSeparators;
  return text.replaceAll(separators, '');
}

Set<(bool, SubjectContentType, String)> _aliasKeys(AnimeSubject subject) {
  final direct = _isDirectPlayable(subject);
  final type = subjectContentTypeOf(subject);
  return {
    for (final raw in [subject.title, subject.originalTitle])
      if (_aliasTitle(raw) case final title when title.isNotEmpty)
        (direct, type, title),
  };
}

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
    animation: mergedAnimation(primary, secondary),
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
