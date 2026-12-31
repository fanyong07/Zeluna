import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../catalog/catalog_detail.dart';
import '../catalog/catalog_query.dart';
import '../catalog/content_visibility.dart';
import '../core/network/connection_race.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/content_classification.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/recommendation_models.dart';
import 'playback_backend_endpoint.dart';
import 'bangumi_metadata_repository.dart';
import 'catalog_json.dart';
import 'chinese_text.dart';

class ZelunaBackendCatalogRepository {
  ZelunaBackendCatalogRepository({
    required String baseUrl,
    required http.Client client,
    NetworkServiceKind service = NetworkServiceKind.officialPlaybackBackend,
    bool allowInsecureSelfHosted = false,
    Duration? requestTimeout,
    Duration? detailTimeout,
  }) : _official = service == NetworkServiceKind.officialPlaybackBackend,
       _baseUri = PlaybackBackendEndpoint.normalizeBaseUrl(
         baseUrl,
         service: service,
         allowInsecureSelfHosted: allowInsecureSelfHosted,
       ),
       _client = client,
       requestTimeout = requestTimeout ?? const Duration(seconds: 8),
       // Episode resolution has a separate 20-second upstream budget.
       detailTimeout =
           detailTimeout ?? requestTimeout ?? const Duration(seconds: 22);

  final Uri? _baseUri;
  final bool _official;
  final http.Client _client;
  final Duration requestTimeout;
  final Duration detailTimeout;

  bool get isConfigured => _baseUri != null;

  Future<List<AnimeSubject>> search(
    String query, {
    SubjectContentType? scope,
  }) async {
    final value = query.trim();
    if (value.isEmpty) return const [];
    if (_baseUri == null) throw StateError('片库服务未连接');
    final response = await _get(
      _endpoint(
        const ['search'],
        query: {
          'query': value,
          // Provider buckets overlap UI categories. Legacy servers ignore
          // category, so also filter their mixed results after conversion.
          'content_type': switch (scope) {
            null => 'anime,tv,movie',
            SubjectContentType.anime => 'anime,tv',
            SubjectContentType.series => 'tv',
            SubjectContentType.movie => 'anime,movie',
          },
          if (scope != null) 'category': scope.apiName,
          'limit': '60',
        },
      ),
    );
    if (response == null) throw StateError('搜索服务暂不可用');
    final decoded = decodeCatalogJson(response);
    if (decoded is! List) {
      throw const FormatException('Invalid search response');
    }
    final items = decoded
        .whereType<Map>()
        .map(_CatalogDecoder(search: true).subject)
        .whereType<AnimeSubject>()
        .toList(growable: false);
    if (items.isEmpty &&
        decoded.any((row) => row is! Map || !_CatalogDecoder.excluded(row))) {
      throw const FormatException('Invalid search items');
    }
    return List.unmodifiable(
      scope == null
          ? items
          : items.where((item) => subjectMatchesContentType(item, scope)),
    );
  }

  Future<List<AnimeSubject>> home(SubjectContentType type) async {
    final candidates = await homeCandidates(type);
    return List<AnimeSubject>.unmodifiable(
      candidates.map((candidate) => candidate.subject),
    );
  }

  Future<List<CatalogCandidate>> homeCandidates(SubjectContentType type) async {
    if (_baseUri == null) return const [];
    final response = await _get(
      _endpoint(['home', type.apiName], query: const {'limit': '240'}),
    );
    return _candidates(response, type);
  }

  BangumiMetadataRepository _publicBangumiCatalog() {
    if (_baseUri == null) throw StateError('片库服务未连接');
    // Borrow the existing client and do not close it. No credential provider is
    // attached: only the calendar and public filter endpoints use this base.
    return BangumiMetadataRepository(
      client: _client,
      publicCatalogBaseUrl: _endpoint(const ['bangumi']).toString(),
    );
  }

  Future<AnimeDetailBundle> enrichAnimeDetail(AnimeDetailBundle base) =>
      _publicBangumiCatalog().enrichPublicDetail(base);

  Future<Map<int, List<AnimeSubject>>> weeklySchedule() =>
      _publicBangumiCatalog().weeklySchedule(strict: true);

  Future<CatalogPageResult> queryAnimeCatalog(
    CatalogQuery query, {
    String? cursor,
  }) => _publicBangumiCatalog().queryCatalog(query, cursor: cursor);

  // A background sample gets one anonymous request. It must not widen a
  // sparse page or retry through the user's direct metadata provider.
  Future<CatalogPageResult> queryRecommendationPage(
    CatalogQuery query, {
    String? cursor,
  }) => query.contentType == SubjectContentType.anime
      ? _publicBangumiCatalog().queryCatalog(
          query,
          cursor: cursor,
          sample: _sample,
        )
      : _discover(query, cursor, _sample);

  Future<http.Response> _sample(
    Uri uri, [
    Map<String, String> headers = const {},
    String? body,
  ]) {
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      body == null ? 'GET' : 'POST',
      uri,
      abortTrigger: abort.future,
    )..headers.addAll(headers);
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = body;
    }

    Future<http.Response> read() async {
      final response = await _client.send(request);
      if (response.statusCode == 200) return http.Response.fromStream(response);
      // Rejections are complete at the headers, including rate-limit advice.
      response.stream.listen(null).cancel().ignore();
      return http.Response('', response.statusCode, headers: response.headers);
    }

    const limit = Duration(seconds: 8);
    return read().timeout(
      requestTimeout < limit ? requestTimeout : limit,
      onTimeout: () {
        abort.complete();
        throw TimeoutException('Catalog sample timeout');
      },
    );
  }

  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) => _discover(query, cursor, (uri) => _get(uri, forwardStatus: true));

  Future<CatalogPageResult> _discover(
    CatalogQuery query,
    String? cursor,
    Future<http.Response?> Function(Uri) load,
  ) async {
    if (_baseUri == null) throw StateError('片库服务未连接');
    final type = query.contentType == SubjectContentType.movie ? 'movie' : 'tv';
    final uri = _endpoint(
      ['discover', type],
      query: {...query.parameters, 'page': cursor ?? '1'},
    );
    final response = await load(uri);
    if (response?.statusCode == 400 && query.genre != '全部') {
      throw UnsupportedCatalogFacets(genreRejected: true);
    }
    if (response == null || response.statusCode != 200) {
      throw StateError('片库查询暂不可用');
    }
    final json = decodeCatalogJson(response);
    if (json is! Map || json['subjects'] is! List) {
      throw const FormatException('Invalid catalogue page');
    }
    // Older servers can split film types locally, but their summary cards
    // don't carry the keyword index or trustworthy country/quarter evidence.
    if ((query.tags.isNotEmpty ||
            query.region != '全部' ||
            query.quarter != null) &&
        json['facet_version'] != 1) {
      throw UnsupportedCatalogFacets();
    }
    final subjects = (json['subjects'] as List)
        .whereType<Map>()
        .map(_CatalogDecoder().subject)
        .whereType<AnimeSubject>()
        .where(query.matchesType)
        .map(
          (subject) => query.tags.contains('情色')
              ? subject.copyWith(restrictedContent: true)
              : subject,
        )
        .toList(growable: false);
    return CatalogPageResult(
      subjects: subjects,
      nextCursor: json['next_cursor']?.toString(),
    );
  }

  Future<AnimeDetailBundle?> detail(
    AnimeSubject subject, {
    BangumiMetadataRepository? bangumi,
    ContentVisibility? visibility,
  }) async {
    final policy = visibility ?? ContentVisibility();
    if (!policy.allows(subject)) throw const RestrictedContentException();
    final stableId = stableSubjectId(subject);
    if (_baseUri == null || stableId == null) return null;
    final uri = _endpoint(['subject', stableId]);
    final useBackup =
        _official && bangumi != null && supportsBangumiChapters(subject);
    var pending = CatalogDetailPending(subject);
    try {
      if (!useBackup) {
        final response = await getPublicMetadata(_client, uri, detailTimeout);
        return _decodeDetail(subject, stableId, response, policy);
      }
      // Fast catalogue hits need only one request. On slow connections keep
      // the relay alive until a complete, same-subject backup has arrived.
      final budget = detailTimeout < const Duration(seconds: 5)
          ? detailTimeout
          : const Duration(seconds: 5);
      Future<ConnectionAttempt<AnimeDetailBundle>> start({
        bool direct = false,
      }) async {
        final abort = Completer<void>();
        Future<AnimeDetailBundle> read() async {
          if (direct) {
            final result = await bangumi.publicChapters(
              pending.subject,
              abortTrigger: abort.future,
            );
            if (result != null) return result;
          } else {
            final response = await getPublicMetadata(
              _client,
              uri,
              budget,
              abortTrigger: abort.future,
            );
            if (response.statusCode >= 400 && response.statusCode < 500) {
              return pending;
            }
            final result = _decodeDetail(subject, stableId, response, policy);
            if (result is CatalogDetailPending) {
              pending = result;
            } else if (result != null) {
              return result;
            }
          }
          throw http.ClientException('Incomplete public episode list');
        }

        return ConnectionAttempt(read(), abort.complete);
      }

      return await raceConnections<AnimeDetailBundle>(
        candidates: [start, () => start(direct: true)],
        stagger: const Duration(milliseconds: 850),
        timeout: budget,
        retryable: (error) =>
            error is! RestrictedContentException &&
            error is! CatalogDetailFormatException &&
            error is! NetworkSecurityException,
        close: (_) {},
      ).value;
    } on CatalogDetailFormatException {
      rethrow;
    } on http.ClientException {
      return useBackup ? pending : null;
    } on TimeoutException {
      return pending;
    } on FormatException {
      if (!useBackup) rethrow;
      return pending;
    }
  }

  AnimeDetailBundle? _decodeDetail(
    AnimeSubject subject,
    String stableId,
    http.Response response,
    ContentVisibility policy,
  ) {
    if (response.statusCode != 200) return CatalogDetailPending(subject);
    final Object? decoded;
    try {
      decoded = decodeCatalogJson(response);
    } on FormatException {
      throw const CatalogDetailFormatException();
    }
    if (decoded is! Map ||
        decoded['stable_id']?.toString().trim() != stableId) {
      throw const CatalogDetailFormatException();
    }
    final json = decoded.cast<Object?, Object?>();
    final owner = stableId.split(':').last;
    final rowOwner = stableId.startsWith('bangumi:')
        ? 'subject_id'
        : stableId.startsWith('tmdb:tv:')
        ? 'show_id'
        : null;
    bool mismatched(Object? value) =>
        value != null && value.toString().trim() != owner;
    if (mismatched(json['provider_id']) ||
        rowOwner != null && mismatched(json[rowOwner])) {
      throw const CatalogDetailFormatException();
    }
    if (_CatalogDecoder.excluded(json)) {
      throw const RestrictedContentException();
    }
    final rawEpisodes = json['episodes'];
    if (rawEpisodes != null && rawEpisodes is! List) {
      throw const CatalogDetailFormatException();
    }
    final hasEpisodeRows = rawEpisodes is List && rawEpisodes.isNotEmpty;
    final detailComplete = json['detail_complete'] == true;
    // A sparse same-ID Bangumi detail must not turn a theatrical release
    // back into a series merely because the decoder defaults to TV.
    final decodedSubject = _CatalogDecoder().subject(
      stableId.startsWith('bangumi:') && _nullIfBlank(json['platform']) == null
          ? {...json, 'platform': subject.platform}
          : json,
    );
    if (decodedSubject == null) {
      if (!policy.showRestricted && ContentClassification.metadata(json)) {
        throw const RestrictedContentException();
      }
      throw const CatalogDetailFormatException();
    }
    // Preserve content decisions even when a missing episode list would
    // normally trigger a backup request or an offline fallback.
    if (!policy.allows(decodedSubject)) {
      throw const RestrictedContentException();
    }
    final detailed = decodedSubject.copyWith(
      restrictedContent: subject.isRestricted,
      animation: mergedAnimation(decodedSubject, subject),
      summary:
          isMetadataPlaceholder(decodedSubject.summary) &&
              !isMetadataPlaceholder(subject.summary)
          ? subject.summary
          : null,
    );
    final episodes = <AnimeEpisode>[];
    final seenEpisodeKeys = <String>{};
    final isMovie = subjectContentTypeOf(detailed) == SubjectContentType.movie;
    final bangumiFilm = isMovie && detailed.source == 'bangumi';
    if (!isMovie && !hasEpisodeRows) {
      final total = detailed.totalEpisodes > 0
          ? detailed.totalEpisodes
          : subject.totalEpisodes;
      if (!detailComplete && total == 0 && rawEpisodes == null) return null;
      if (total > 0 || !detailComplete) {
        // The declared size of a split cour does not prove the source
        // starts at 1. Keep the public metadata and await explicit rows.
        return CatalogDetailPending(
          subject.copyWith(
            restrictedContent: detailed.isRestricted,
            animation: detailed.animation,
            totalEpisodes: total,
            summary: detailed.summary.trim().isEmpty ? null : detailed.summary,
            categories: detailed.categories.isEmpty
                ? null
                : detailed.categories,
            tags: detailed.tags.isEmpty ? null : detailed.tags,
            status: detailed.status.trim().isEmpty ? null : detailed.status,
          ),
        );
      }
    }
    if (rawEpisodes is List) {
      for (final raw in rawEpisodes) {
        if (raw is! Map) continue;
        final item = raw.cast<Object?, Object?>();
        // Bangumi episode IDs refer to specific slots. TMDB films, by
        // contrast, have one synthetic programme row in legacy responses.
        if (bangumiFilm && !_isFilmSlot(item)) continue;
        final number = isMovie ? 1 : _positiveInt(item['number']);
        if (number == null) continue;
        final seasonNumber = _positiveInt(item['season_number']);
        final seasonEpisodeNumber = _positiveInt(
          item['episode_number'] ?? item['season_episode_number'],
        );

        final effectiveSeasonNumber = isMovie ? null : seasonNumber;
        final effectiveSeasonEpisodeNumber = isMovie
            ? null
            : seasonEpisodeNumber;
        if (rowOwner != null && mismatched(item[rowOwner]) ||
            rowOwner == 'show_id' &&
                item['episode_number'] != null &&
                item['season_episode_number'] != null &&
                seasonEpisodeNumber !=
                    _positiveInt(item['season_episode_number'])) {
          throw const CatalogDetailFormatException();
        }
        final providerKey = item['source_episode_id'];
        if (providerKey is String &&
            !_belongsToTitle(
              providerKey.trim(),
              stableId,
              seasonNumber,
              seasonEpisodeNumber,
            )) {
          throw const CatalogDetailFormatException();
        }
        final sourceEpisodeId = _positiveInt(providerKey);
        final hasBangumiEpisodeId =
            detailed.source == 'bangumi' && sourceEpisodeId != null;
        final episodeKey = hasBangumiEpisodeId
            ? 'bangumi:${detailed.id}:episode:$sourceEpisodeId'
            : _stableEpisodeKey(
                detailed,
                number,
                seasonNumber: effectiveSeasonNumber,
                seasonEpisodeNumber: effectiveSeasonEpisodeNumber,
              );
        if (!seenEpisodeKeys.add(episodeKey)) continue;
        episodes.add(
          AnimeEpisode(
            id: hasBangumiEpisodeId ? sourceEpisodeId : stableInt63(episodeKey),
            subjectId: detailed.id,
            number: number,
            stableKey: episodeKey,
            seasonNumber: effectiveSeasonNumber,
            seasonEpisodeNumber: effectiveSeasonEpisodeNumber,
            title: item['title']?.toString() ?? '',
            airdate: _nullIfBlank(item['airdate']),
            duration: item['duration']?.toString() ?? '',
            description: item['summary']?.toString() ?? '',
          ),
        );
        if (isMovie && !bangumiFilm) break;
      }
    }
    if (hasEpisodeRows && episodes.isEmpty ||
        bangumiFilm && episodes.length > 1) {
      throw const CatalogDetailFormatException();
    }
    if (isMovie && episodes.isEmpty) {
      episodes.add(
        AnimeEpisode(
          id: _stableEpisodeId(detailed, 1),
          subjectId: detailed.id,
          number: 1,
          title: '',
          airdate: null,
          duration: '',
          description: '',
        ),
      );
    }
    final declaredTotal = detailed.totalEpisodes;
    final observedTotal = episodes.fold<int>(
      0,
      (largest, episode) => largest > episode.number ? largest : episode.number,
    );
    // A partial response often contains only the requested window, such as
    // episodes 39 and 40. Its largest observed number is not a total count.
    // Trust the provider's declared total for partial data and infer from the
    // rows only after the backend explicitly marks the detail complete.
    final splitPartTotal = _splitPartEpisodeTotal(
      detailed,
      episodes,
      declaredTotal: declaredTotal,
      detailComplete: detailComplete,
    );
    final totalEpisodes = isMovie
        ? 1
        : splitPartTotal ??
              (declaredTotal > 0
                  ? (detailComplete && observedTotal > declaredTotal
                        ? observedTotal
                        : declaredTotal)
                  : detailComplete
                  ? observedTotal
                  : 0);
    return AnimeDetailBundle(
      subject: detailed.copyWith(totalEpisodes: totalEpisodes),
      episodes: List.unmodifiable(
        // A complete fetch may still be missing the opening episodes.
        !isMovie && detailComplete && declaredTotal == episodes.length
            ? inferSeasonEpisodeNumbers(episodes)
            : episodes,
      ),
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  Future<http.Response?> _get(Uri uri, {bool forwardStatus = false}) async {
    try {
      final response = await getPublicMetadata(_client, uri, requestTimeout);
      return forwardStatus || response.statusCode == 200 ? response : null;
    } on TimeoutException {
      return null;
    } on http.ClientException {
      return null;
    } on FormatException {
      return null;
    }
  }

  List<CatalogCandidate> _candidates(
    http.Response? response,
    SubjectContentType type,
  ) {
    if (response == null) return const [];
    try {
      final decoded = decodeCatalogJson(response);
      if (decoded is! List) return const [];
      final decoder = _CatalogDecoder();
      final candidates = <CatalogCandidate>[];
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final json = raw.cast<Object?, Object?>();
        final subject = decoder.subject(json);
        if (subject == null || !subjectMatchesContentType(subject, type)) {
          continue;
        }
        candidates.add(
          CatalogCandidate(
            subject: subject,
            contentType: type,
            evidence: decoder.evidence(json['ranking']),
            externalIds: _externalIds(
              json['external_ids'] ?? json['externalIds'],
            ),
          ),
        );
      }
      return List<CatalogCandidate>.unmodifiable(candidates);
    } on FormatException {
      return const [];
    }
  }

  Uri _endpoint(List<String> segments, {Map<String, String>? query}) {
    final base = _baseUri!;
    return base.replace(
      pathSegments: [
        ...base.pathSegments.where((item) => item.isNotEmpty),
        'api',
        'v3',
        'catalog',
        ...segments,
      ],
      queryParameters: query,
    );
  }
}

// Keep shared text and ranking conversions within this one decoded response.
// A title or alias rejected for one subject can still be a valid tag elsewhere.
class _CatalogDecoder {
  _CatalogDecoder({this.search = false});

  final bool search;
  final _tagKeys = <String, String?>{};
  final _rankingTimes = <Object?, DateTime?>{};

  // Preserve the provider's existing exclusions even with local opt-in.
  static bool excluded(Map<Object?, Object?> json) =>
      json['adult'] == true || json['nsfw'] == true;

  AnimeSubject? subject(Map<Object?, Object?> json) {
    if (excluded(json)) return null;
    final identity = _parseStableId(json['stable_id']?.toString().trim() ?? '');
    final title = json['title']?.toString().trim() ?? '';
    if (identity == null || title.isEmpty) return null;
    final originalTitle = json['original_title']?.toString() ?? '';
    final language = json['language']?.toString() ?? '';
    final region = json['region']?.toString() ?? '';
    final aliases = json['aliases'];
    final titles = <String>{
      title.toLowerCase(),
      originalTitle.trim().toLowerCase(),
      if (aliases is List)
        for (final a in aliases) a.toString().trim().toLowerCase(),
    };

    Map<String, String> labels(Object? values) {
      final unique = <String, String>{};
      if (values is List) {
        for (final raw in values) {
          final name = raw is Map ? raw['name'] : raw;
          final text = name?.toString().trim() ?? '';
          if (text.isEmpty || text.length > 24) continue;
          final key = _tagKeys.putIfAbsent(text, () => _catalogTagKey(text));
          if (key != null && !titles.contains(key)) unique[key] ??= text;
        }
      }
      return unique;
    }

    final type = _int(json['bangumi_type']);
    final ids = json['genre_ids'];
    final rawGenres = json['genres'];
    final animated =
        ids is List && ids.any((id) => id == 16 || id == '16') ||
        rawGenres is List &&
            rawGenres.whereType<Map>().any((g) => _int(g['id']) == 16);
    // Decide from the catalogue before removing duplicate display labels.
    // A genre may be identical to the work title or contradicted by a tag.
    final animation = identity.$1 == 'bangumi' && type > 0
        ? type == 2
        : animated
        ? true
        : (rawGenres is List ? animationLabelEvidence(rawGenres) : null) ??
              (ids is List && ids.isNotEmpty
                  ? false
                  : isAnimeReleaseFormat(json['platform'])
                  ? true
                  : null);
    final genres = labels(rawGenres);
    if (animated) genres.putIfAbsent('动画', () => '动画');
    final main = genres.values.where(_coreCategoryGenres.contains).toList();
    final categories = main.isEmpty ? genres.values.take(4) : main;
    final tags = labels(json['tags']);
    for (final entry in genres.entries) {
      tags[entry.key] ??= entry.value;
    }
    final derived = _derivedRegionalTag(identity.$1, region, language);
    if (derived != null && !titles.contains(derived)) tags[derived] ??= derived;
    return AnimeSubject(
      id: identity.$2,
      restrictedContent: ContentClassification.metadata(json),
      title: title,
      originalTitle: originalTitle,
      animation: animation,
      searchAliases: search && aliases is List
          ? List.unmodifiable(aliases.whereType<String>())
          : const [],
      summary: json['summary']?.toString() ?? '',
      coverUrl: _nullIfBlank(json['cover_url']),
      bannerUrl: _nullIfBlank(json['banner_url']),
      date: _nullIfBlank(json['date']),
      platform: identity.$1 == 'bangumi'
          ? _nullIfBlank(json['platform']) ?? 'TV'
          : identity.$1.startsWith('tmdb:movie:')
          ? '电影'
          : 'TV',
      language: language,
      region: region,
      status: json['status']?.toString() ?? '',
      categories: [for (final name in categories) AnimeCategory(name: name)],
      tags: [for (final name in tags.values) AnimeTag(name: name)],
      totalEpisodes: _int(json['total_episodes']),
      ratingScore: finiteCatalogScore(json['rating']),
      ratingTotal: _intOrNull(json['rating_count']),
      source: identity.$1,
    );
  }

  CatalogRankingEvidence evidence(Object? value) {
    if (value is! Map) return const CatalogRankingEvidence();
    final json = value.cast<Object?, Object?>();
    final lists = <CatalogRankingListEntry>[];
    final rawLists = json['lists'];
    if (rawLists is List) {
      for (final raw in rawLists) {
        if (raw is! Map) continue;
        final item = raw.cast<Object?, Object?>();
        final entry = CatalogRankingListEntry(
          provider: item['provider']?.toString().trim() ?? '',
          kind: item['kind']?.toString().trim() ?? '',
          rank: _int(item['rank']),
        );
        if (entry.isValid) lists.add(entry);
      }
    }
    final timestamp = json['rankedAt'];
    return CatalogRankingEvidence(
      batchId: _nullIfBlank(json['batchId']),
      rankedAt: _rankingTimes.putIfAbsent(
        timestamp,
        () => _rankingDateTime(timestamp),
      ),
      globalScore: finiteCatalogScore(json['globalScore']),
      lists: List<CatalogRankingListEntry>.unmodifiable(lists),
    );
  }
}

Map<String, String> _externalIds(Object? value) {
  if (value is! Map) return const <String, String>{};
  final result = <String, String>{};
  for (final entry in value.entries) {
    final key = entry.key?.toString().trim() ?? '';
    final identifier = entry.value?.toString().trim() ?? '';
    if (key.isNotEmpty && identifier.isNotEmpty) result[key] = identifier;
  }
  return result;
}

DateTime? _rankingDateTime(Object? value) {
  if (value == null) return null;
  final numeric = value is num ? value.toDouble() : double.tryParse('$value');
  if (numeric != null && numeric.isFinite) {
    final milliseconds = numeric.abs() >= 100000000000
        ? numeric.round()
        : (numeric * 1000).round();
    try {
      return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
    } on RangeError {
      return null;
    }
  }
  return DateTime.tryParse(value.toString())?.toUtc();
}

String? stableSubjectId(AnimeSubject subject) {
  final source = subject.source.trim().toLowerCase();
  if (source == 'bangumi') {
    return stableSubjectKey(source: source, identifier: subject.id);
  }
  final parts = source.split(':');
  if (parts.length == 3 && parts.first == 'tmdb') {
    final mediaType = parts[1] == 'series' ? 'tv' : parts[1];
    if ((mediaType == 'tv' || mediaType == 'movie') &&
        int.tryParse(parts[2]) != null) {
      return stableSubjectKey(
        source: source,
        identifier: subject.id,
        mediaType: mediaType,
      );
    }
  }
  return null;
}

(String, int)? _parseStableId(String value) {
  final parts = value.split(':');
  if (parts.length == 2 && parts.first == 'bangumi') {
    final id = int.tryParse(parts[1]);
    return id == null ? null : ('bangumi', id);
  }
  if (parts.length == 3 && parts.first == 'tmdb') {
    final id = int.tryParse(parts[2]);
    if (id == null || (parts[1] != 'tv' && parts[1] != 'movie')) return null;
    return ('tmdb:${parts[1] == 'tv' ? 'series' : 'movie'}:$id', id);
  }
  return null;
}

int? _splitPartEpisodeTotal(
  AnimeSubject subject,
  List<AnimeEpisode> episodes, {
  required int declaredTotal,
  required bool detailComplete,
}) {
  if (subject.source != 'bangumi' || declaredTotal <= 0 || episodes.isEmpty) {
    return null;
  }
  // A declared global total ending at our last episode (old endpoint) or
  // a complete local count (new endpoint) proves the window covers the part.
  final count = episodes.length;
  final offset =
      episodes.first.number - (episodes.first.seasonEpisodeNumber ?? 0);
  if (offset <= 0 ||
      (declaredTotal != offset + count &&
          !(detailComplete && declaredTotal == count))) {
    return null;
  }
  final seen = <int>{};
  for (final episode in episodes) {
    final local = episode.seasonEpisodeNumber;
    if (local == null ||
        local < 1 ||
        local > count ||
        episode.number != offset + local ||
        !seen.add(local)) {
      return null;
    }
  }
  return count;
}

int _stableEpisodeId(AnimeSubject subject, int number) {
  return stableInt63(_stableEpisodeKey(subject, number));
}

String _stableEpisodeKey(
  AnimeSubject subject,
  int number, {
  int? seasonNumber,
  int? seasonEpisodeNumber,
}) {
  final subjectKey =
      stableSubjectId(subject) ??
      stableSubjectKey(source: subject.source, identifier: subject.id);
  final normalizedNumber = seasonNumber != null
      ? seasonEpisodeNumber != null
            ? 'season:$seasonNumber:episode:$seasonEpisodeNumber'
            : 'season:$seasonNumber:number:$number'
      : number;
  return stableEpisodeKey(
    subjectKey: subjectKey,
    normalizedNumber: normalizedNumber,
  );
}

bool _isFilmSlot(Map<Object?, Object?> row) => const [
  'number',
  'source_number',
  'sort',
  'ep',
  'episode_number',
  'season_episode_number',
].every((key) => row[key] == null || _positiveInt(row[key]) == 1);

final _seriesId = RegExp(r'^(tmdb:tv:\d+):s(\d+)e(\d+)$');

bool _belongsToTitle(String sourceId, String title, int? season, int? episode) {
  // Legacy rows can contain a plain episode ID, just the parent key, or
  // an opaque episode reference within the same show.
  if (sourceId == title) return true;
  if (!sourceId.startsWith('tmdb:')) {
    return !sourceId.startsWith('bangumi:') ||
        title.startsWith('bangumi:') && sourceId.startsWith('$title:');
  }
  if (!title.startsWith('tmdb:tv:') || !sourceId.startsWith('$title:')) {
    return false;
  }
  final key = _seriesId.firstMatch(sourceId);
  return key == null ||
      ((season == null || key[2] == '$season') &&
          (episode == null || key[3] == '$episode'));
}

int? _positiveInt(Object? value) {
  if (value is num && (!value.isFinite || value != value.toInt())) return null;
  final parsed = _int(value);
  return parsed > 0 ? parsed : null;
}

int _int(Object? value) => value is num && value.isFinite
    ? value.toInt()
    : int.tryParse('$value') ?? 0;

int? _intOrNull(Object? value) {
  if (value == null) return null;
  return _int(value);
}

String? _nullIfBlank(Object? value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}

const _coreCategoryGenres = <String>{
  '动画',
  '剧情',
  '奇幻',
  '动作',
  '冒险',
  '喜剧',
  '科幻',
  '恋爱',
  '爱情',
  '日常',
  '校园',
  '治愈',
  '催泪',
  '热血',
  '战斗',
  '悬疑',
  '推理',
  '犯罪',
  '惊悚',
  '恐怖',
  '音乐',
  '运动',
  '历史',
  '战争',
  '家庭',
  '美食',
  '机战',
  '异世界',
  '后宫',
  '百合',
  '励志',
  '搞笑',
  '萌系',
  '魔法',
  '纪录片',
  '西部',
  '动作冒险',
  '科幻奇幻',
  '战争与政治',
  '武侠',
  '古装',
  '职场',
  '青春',
  '致郁',
  '智斗',
  '游戏',
  '偶像',
  '穿越',
  '纯爱',
  '群像',
  '神魔',
  '暗黑',
  '赛博朋克',
  '短片',
  '剧场版',
  '奇幻冒险',
};

const _allowedShortAsciiTags = <String>{'TV', 'OVA', 'ONA', 'Web', '3D', 'SF'};

final _pureYearOrDateTagPattern = RegExp(
  r'^(?:19|20)\d{2}(?:年(?:\d{1,2}月?)?)?$',
);

final _punctuationTag = RegExp(r'^[~～\-_.!！?？/\\]+');
final _asciiTag = RegExp(r'^[a-z0-9]+$');

String? _catalogTagKey(String text) {
  if (_pureYearOrDateTagPattern.hasMatch(text) ||
      _punctuationTag.hasMatch(text)) {
    return null;
  }
  final lower = text.toLowerCase();
  if (text.length <= 2 &&
      _asciiTag.hasMatch(lower) &&
      !_allowedShortAsciiTags.contains(text.toUpperCase())) {
    return null;
  }
  return lower;
}

String? _derivedRegionalTag(String source, String region, String language) {
  final country = region.trim().toUpperCase();
  final lang = language.trim().toLowerCase();
  final japanese = country == 'JP' || lang == 'ja';
  if (source == 'bangumi') {
    if (country == '日本' || japanese) return '日漫';
    return country.contains('中国') || country == 'CN' || lang.startsWith('zh')
        ? '国漫'
        : null;
  }
  final korean = country == 'KR' || lang == 'ko';
  final chinese =
      const {'CN', 'TW', 'HK'}.contains(country) || lang.startsWith('zh');
  if (source.startsWith('tmdb:series')) {
    if (country == 'US') return '美剧';
    if (korean) return '韩剧';
    if (japanese) return '日剧';
    if (country == 'GB' || country == 'UK') return '英剧';
    if (chinese) return '华语剧';
  } else if (source.startsWith('tmdb:movie')) {
    if (japanese) return '日本电影';
    if (korean) return '韩国电影';
    if (chinese) return '华语电影';
    if (country == 'US' || country == 'GB' || lang == 'en') return '欧美电影';
  }
  return null;
}
