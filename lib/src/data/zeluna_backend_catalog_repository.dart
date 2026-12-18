import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../catalog/catalog_query.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/recommendation_models.dart';
import 'zeluna_backend_playback_repository.dart';
import 'bangumi_metadata_repository.dart';

class ZelunaBackendCatalogRepository {
  ZelunaBackendCatalogRepository({
    required String baseUrl,
    required http.Client client,
    NetworkServiceKind service = NetworkServiceKind.officialPlaybackBackend,
    bool allowInsecureSelfHosted = false,
    this.requestTimeout = const Duration(seconds: 8),
  }) : _baseUri = ZelunaBackendPlaybackRepository.normalizeBaseUrl(
         baseUrl,
         service: service,
         allowInsecureSelfHosted: allowInsecureSelfHosted,
       ),
       _client = client;

  final Uri? _baseUri;
  final http.Client _client;
  final Duration requestTimeout;

  bool get isConfigured => _baseUri != null;

  Future<List<AnimeSubject>> search(String query) async {
    final value = query.trim();
    if (_baseUri == null || value.isEmpty) return const [];
    final response = await _get(
      const ['api', 'v3', 'catalog', 'search'],
      query: {'query': value, 'content_type': 'anime,tv,movie', 'limit': '60'},
    );
    return _subjects(response);
  }

  Future<List<AnimeSubject>> home(SubjectContentType type) async {
    final candidates = await homeCandidates(type);
    return List<AnimeSubject>.unmodifiable(
      candidates.map((candidate) => candidate.subject),
    );
  }

  Future<List<CatalogCandidate>> homeCandidates(SubjectContentType type) async {
    if (_baseUri == null) return const [];
    final value = switch (type) {
      SubjectContentType.anime => 'anime',
      SubjectContentType.series => 'tv',
      SubjectContentType.movie => 'movie',
    };
    final response = await _get(
      ['api', 'v3', 'catalog', 'home', value],
      query: const {'limit': '240'},
    );
    return _candidates(response, type);
  }

  BangumiMetadataRepository _publicBangumiCatalog() {
    final base = _baseUri;
    if (base == null) throw StateError('片库服务未连接');
    // Borrow the existing client and do not close it. No credential provider is
    // attached: only the calendar and public filter endpoints use this base.
    return BangumiMetadataRepository(
      client: _client,
      publicCatalogBaseUrl: base
          .replace(
            pathSegments: [
              ...base.pathSegments.where((part) => part.isNotEmpty),
              'api',
              'v3',
              'catalog',
              'bangumi',
            ],
          )
          .toString(),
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

  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
  }) async {
    if (_baseUri == null) throw StateError('片库服务未连接');
    final type = query.contentType == SubjectContentType.movie ? 'movie' : 'tv';
    final response = await _get(
      ['api', 'v3', 'catalog', 'discover', type],
      query: {...query.parameters, 'page': cursor ?? '1'},
    );
    if (response == null) throw StateError('片库查询暂不可用');
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    if (json is! Map || json['subjects'] is! List) {
      throw const FormatException('Invalid catalogue page');
    }
    final subjects = (json['subjects'] as List)
        .whereType<Map>()
        .map((raw) => _subject(raw.cast<Object?, Object?>()))
        .whereType<AnimeSubject>()
        .where((item) => subjectMatchesContentType(item, query.contentType))
        .toList(growable: false);
    return CatalogPageResult(
      subjects: subjects,
      nextCursor: json['next_cursor']?.toString(),
    );
  }

  Future<AnimeDetailBundle?> detail(AnimeSubject subject) async {
    final stableId = stableSubjectId(subject);
    if (_baseUri == null || stableId == null) return null;
    final response = await _get(['api', 'v3', 'catalog', 'subject', stableId]);
    if (response == null || response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map) return null;
    final json = decoded.cast<Object?, Object?>();
    final rawEpisodes = json['episodes'];
    final hasEpisodeRows = rawEpisodes is List && rawEpisodes.isNotEmpty;
    final detailComplete = json['detail_complete'] == true;
    if (!detailComplete && !hasEpisodeRows) return null;
    final detailed = _subject(json);
    if (detailed == null) return null;
    final episodes = <AnimeEpisode>[];
    final seenEpisodeKeys = <String>{};
    final isMovie = subjectContentTypeOf(detailed) == SubjectContentType.movie;
    if (rawEpisodes is List) {
      for (var index = 0; index < rawEpisodes.length; index++) {
        final raw = rawEpisodes[index];
        if (raw is! Map) continue;
        final item = raw.cast<Object?, Object?>();
        final number = _int(item['number'], fallback: index + 1);
        if (number <= 0) continue;
        final seasonNumber = _positiveInt(item['season_number']);
        final seasonEpisodeNumber = _positiveInt(
          item['episode_number'] ?? item['season_episode_number'],
        );
        final effectiveNumber = isMovie ? 1 : number;
        final effectiveSeasonNumber = isMovie ? null : seasonNumber;
        final effectiveSeasonEpisodeNumber = isMovie
            ? null
            : seasonEpisodeNumber;
        final sourceEpisodeId = _positiveInt(item['source_episode_id']);
        final hasBangumiEpisodeId =
            detailed.source == 'bangumi' && sourceEpisodeId != null;
        final episodeKey = hasBangumiEpisodeId
            ? 'bangumi:${detailed.id}:episode:$sourceEpisodeId'
            : _stableEpisodeKey(
                detailed,
                effectiveNumber,
                seasonNumber: effectiveSeasonNumber,
                seasonEpisodeNumber: effectiveSeasonEpisodeNumber,
              );
        if (!seenEpisodeKeys.add(episodeKey)) continue;
        episodes.add(
          AnimeEpisode(
            id: hasBangumiEpisodeId ? sourceEpisodeId : stableInt63(episodeKey),
            subjectId: detailed.id,
            number: effectiveNumber,
            stableKey: episodeKey,
            seasonNumber: effectiveSeasonNumber,
            seasonEpisodeNumber: effectiveSeasonEpisodeNumber,
            title: item['title']?.toString() ?? '',
            airdate: _nullIfBlank(item['airdate']),
            duration: item['duration']?.toString() ?? '',
            description: item['summary']?.toString() ?? '',
          ),
        );
        if (isMovie) break;
      }
    }
    final hasRealEpisodes = episodes.isNotEmpty;
    if (!hasRealEpisodes && (isMovie || detailed.totalEpisodes > 0)) {
      final placeholderCount = isMovie ? 1 : detailed.totalEpisodes;
      for (var number = 1; number <= placeholderCount; number++) {
        episodes.add(
          AnimeEpisode(
            id: _stableEpisodeId(detailed, number),
            subjectId: detailed.id,
            number: number,
            title: '',
            airdate: null,
            duration: '',
            description: '',
          ),
        );
      }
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
        isMovie || !detailComplete
            ? episodes
            : inferSeasonEpisodeNumbers(episodes),
      ),
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  Future<http.Response?> _get(
    List<String> segments, {
    Map<String, String>? query,
  }) async {
    try {
      final response = await _client
          .get(_endpoint(segments, query: query))
          .timeout(requestTimeout);
      return response.statusCode == 200 ? response : null;
    } on TimeoutException {
      return null;
    } on http.ClientException {
      return null;
    } on FormatException {
      return null;
    }
  }

  List<AnimeSubject> _subjects(http.Response? response) {
    if (response == null) return const [];
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! List) return const [];
      final subjects = <AnimeSubject>[];
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final subject = _subject(raw.cast<Object?, Object?>());
        if (subject != null) subjects.add(subject);
      }
      return List.unmodifiable(subjects);
    } on FormatException {
      return const [];
    }
  }

  List<CatalogCandidate> _candidates(
    http.Response? response,
    SubjectContentType type,
  ) {
    if (response == null) return const [];
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! List) return const [];
      final candidates = <CatalogCandidate>[];
      for (final raw in decoded) {
        if (raw is! Map) continue;
        final json = raw.cast<Object?, Object?>();
        final subject = _subject(json);
        if (subject == null || !subjectMatchesContentType(subject, type)) {
          continue;
        }
        candidates.add(
          CatalogCandidate(
            subject: subject,
            contentType: type,
            evidence: _rankingEvidence(json['ranking']),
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

  AnimeSubject? _subject(Map<Object?, Object?> json) {
    final stableId = json['stable_id']?.toString().trim() ?? '';
    final identity = _parseStableId(stableId);
    final title = json['title']?.toString().trim() ?? '';
    if (identity == null || title.isEmpty) return null;
    final originalTitle = json['original_title']?.toString() ?? '';
    final aliases = json['aliases'] is List
        ? (json['aliases'] as List)
              .map((item) => item.toString().trim())
              .where((item) => item.isNotEmpty)
              .toList(growable: false)
        : const <String>[];
    final language = json['language']?.toString() ?? '';
    final region = json['region']?.toString() ?? '';
    final rawGenres = <String>[
      if (json['genres'] is List)
        for (final item in json['genres'] as List)
          if (item.toString().trim().isNotEmpty) item.toString().trim(),
    ];
    final rawTags = <String>[
      if (json['tags'] is List)
        for (final item in json['tags'] as List)
          if (item.toString().trim().isNotEmpty) item.toString().trim(),
    ];
    final split = _splitGenresAndTags(
      rawGenres: rawGenres,
      rawTags: rawTags,
      title: title,
      originalTitle: originalTitle,
      aliases: aliases,
      source: identity.$1,
      region: region,
      language: language,
    );
    return AnimeSubject(
      id: identity.$2,
      title: title,
      originalTitle: originalTitle,
      summary: json['summary']?.toString() ?? '',
      coverUrl: _nullIfBlank(json['cover_url']),
      bannerUrl: _nullIfBlank(json['banner_url']),
      date: _nullIfBlank(json['date']),
      platform: identity.$1 == 'tmdb:movie' ? '电影' : 'TV',
      language: language,
      region: region,
      status: json['status']?.toString() ?? '',
      categories: split.categories,
      tags: split.tags,
      totalEpisodes: _int(json['total_episodes']),
      ratingScore: _doubleOrNull(json['rating']),
      ratingTotal: _intOrNull(json['rating_count']),
      source: identity.$1,
    );
  }

  Uri _endpoint(List<String> segments, {Map<String, String>? query}) {
    final base = _baseUri!;
    return base.replace(
      pathSegments: [
        ...base.pathSegments.where((item) => item.isNotEmpty),
        ...segments,
      ],
      queryParameters: query,
    );
  }
}

CatalogRankingEvidence _rankingEvidence(Object? value) {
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
  return CatalogRankingEvidence(
    batchId: _nullIfBlank(json['batchId']),
    rankedAt: _rankingDateTime(json['rankedAt']),
    globalScore: _finiteDoubleOrNull(json['globalScore']),
    lists: List<CatalogRankingListEntry>.unmodifiable(lists),
  );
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
  if (detailComplete || subject.source != 'bangumi' || declaredTotal <= 0) {
    return null;
  }
  final localNumbers = episodes
      .map((episode) => episode.seasonEpisodeNumber)
      .whereType<int>()
      .where((number) => number > 0)
      .toSet();
  if (localNumbers.isEmpty || localNumbers.length != episodes.length) {
    return null;
  }
  final sourceNumbers = episodes.map((episode) => episode.number).toList();
  final minSourceNumber = sourceNumbers.reduce((a, b) => a < b ? a : b);
  final maxLocal = localNumbers.reduce((a, b) => a > b ? a : b);
  if (maxLocal <= 0 ||
      localNumbers.length != maxLocal ||
      !localNumbers.contains(1) ||
      declaredTotal <= maxLocal ||
      minSourceNumber <= maxLocal) {
    return null;
  }
  for (var number = 1; number <= maxLocal; number++) {
    if (!localNumbers.contains(number)) return null;
  }
  return maxLocal;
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

int? _positiveInt(Object? value) {
  final parsed = _int(value);
  return parsed > 0 ? parsed : null;
}

int _int(Object? value, {int fallback = 0}) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? fallback;

int? _intOrNull(Object? value) {
  if (value == null) return null;
  return _int(value);
}

double? _doubleOrNull(Object? value) {
  if (value == null) return null;
  return value is num ? value.toDouble() : double.tryParse('$value');
}

double? _finiteDoubleOrNull(Object? value) {
  final parsed = _doubleOrNull(value);
  return parsed?.isFinite == true ? parsed : null;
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

bool _isNoisyCatalogTag(String token, {required Set<String> normalizedTitles}) {
  final trimmed = token.trim();
  if (trimmed.isEmpty || trimmed.length > 24) return true;
  if (_pureYearOrDateTagPattern.hasMatch(trimmed)) return true;
  if (RegExp(r'^[~～\-_.!！?？/\\]+').hasMatch(trimmed)) return true;
  final lower = trimmed.toLowerCase();
  if (normalizedTitles.contains(lower)) return true;
  if (RegExp(r'^[a-z0-9]+$').hasMatch(lower) &&
      trimmed.length <= 2 &&
      !_allowedShortAsciiTags.contains(trimmed.toUpperCase())) {
    return true;
  }
  return false;
}

List<String> _derivedRegionalTags({
  required String source,
  required String region,
  required String language,
}) {
  final normalizedRegion = region.trim().toUpperCase();
  final normalizedLang = language.trim().toLowerCase();
  final derived = <String>[];
  if (source == 'bangumi') {
    if (normalizedRegion == '日本' ||
        normalizedRegion == 'JP' ||
        normalizedLang == 'ja') {
      derived.add('日漫');
    } else if (normalizedRegion.contains('中国') ||
        normalizedRegion == 'CN' ||
        normalizedLang.startsWith('zh')) {
      derived.add('国漫');
    }
  } else if (source.startsWith('tmdb:series')) {
    if (normalizedRegion == 'US') {
      derived.add('美剧');
    } else if (normalizedRegion == 'KR' || normalizedLang == 'ko') {
      derived.add('韩剧');
    } else if (normalizedRegion == 'JP' || normalizedLang == 'ja') {
      derived.add('日剧');
    } else if (normalizedRegion == 'GB' || normalizedRegion == 'UK') {
      derived.add('英剧');
    } else if (normalizedRegion == 'CN' ||
        normalizedRegion == 'TW' ||
        normalizedRegion == 'HK' ||
        normalizedLang.startsWith('zh')) {
      derived.add('华语剧');
    }
  } else if (source.startsWith('tmdb:movie')) {
    if (normalizedRegion == 'JP' || normalizedLang == 'ja') {
      derived.add('日本电影');
    } else if (normalizedRegion == 'KR' || normalizedLang == 'ko') {
      derived.add('韩国电影');
    } else if (normalizedRegion == 'CN' ||
        normalizedRegion == 'TW' ||
        normalizedRegion == 'HK' ||
        normalizedLang.startsWith('zh')) {
      derived.add('华语电影');
    } else if (normalizedRegion == 'US' ||
        normalizedRegion == 'GB' ||
        normalizedLang == 'en') {
      derived.add('欧美电影');
    }
  }
  return derived;
}

({List<AnimeCategory> categories, List<AnimeTag> tags}) _splitGenresAndTags({
  required List<String> rawGenres,
  required List<String> rawTags,
  required String title,
  required String originalTitle,
  required List<String> aliases,
  required String source,
  required String region,
  required String language,
}) {
  final normalizedTitles = <String>{
    title.trim().toLowerCase(),
    originalTitle.trim().toLowerCase(),
    for (final alias in aliases) alias.trim().toLowerCase(),
  }..remove('');

  final cleanGenres = <String>[];
  final seenGenres = <String>{};
  for (final token in rawGenres) {
    final trimmed = token.trim();
    if (_isNoisyCatalogTag(trimmed, normalizedTitles: normalizedTitles)) {
      continue;
    }
    if (seenGenres.add(trimmed.toLowerCase())) {
      cleanGenres.add(trimmed);
    }
  }

  final coreCategories = cleanGenres
      .where(_coreCategoryGenres.contains)
      .toList(growable: false);
  final selectedCategoryNames = coreCategories.isNotEmpty
      ? coreCategories
      : cleanGenres.take(4).toList(growable: false);

  final seenTags = <String>{};
  final tagNames = <String>[];
  void addTag(String token) {
    final trimmed = token.trim();
    if (_isNoisyCatalogTag(trimmed, normalizedTitles: normalizedTitles)) return;
    if (seenTags.add(trimmed.toLowerCase())) {
      tagNames.add(trimmed);
    }
  }

  for (final token in rawTags) {
    addTag(token);
  }
  for (final token in cleanGenres) {
    addTag(token);
  }
  for (final derived in _derivedRegionalTags(
    source: source,
    region: region,
    language: language,
  )) {
    addTag(derived);
  }

  return (
    categories: [
      for (final name in selectedCategoryNames) AnimeCategory(name: name),
    ],
    tags: [for (final name in tagNames) AnimeTag(name: name)],
  );
}
