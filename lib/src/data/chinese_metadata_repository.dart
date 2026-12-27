import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import 'bangumi_metadata_repository.dart';
import 'catalog_json.dart';
import 'chinese_text.dart';

/// A verified Chinese title/summary returned by a public metadata provider.
class ChineseMetadata {
  const ChineseMetadata({this.title, this.summary, required this.provider});

  final String? title;
  final String? summary;
  final String provider;

  bool get isEmpty => title == null && summary == null;
}

/// Adds Chinese titles and summaries without translating or guessing content.
///
/// Movie and series metadata is resolved in batches through Wikidata by IMDb
/// ID. Anime metadata is matched against Bangumi by exact normalized title,
/// with bounded concurrency to avoid flooding its public API.
class ChineseMetadataRepository {
  ChineseMetadataRepository({
    http.Client? client,
    BangumiMetadataRepository? bangumiRepository,
    Duration cacheTtl = const Duration(days: 7),
    Duration missCacheTtl = const Duration(hours: 6),
    DateTime Function()? now,
  }) : _client =
           client ??
           createNetworkHttpClient(
             NetworkRequestPolicy.forService(NetworkServiceKind.metadataApi),
           ),
       _bangumiRepository = bangumiRepository ?? BangumiMetadataRepository(),
       _cacheTtl = cacheTtl,
       _missCacheTtl = missCacheTtl,
       _now = now ?? DateTime.now;

  static const _wikidataEndpoint = 'https://query.wikidata.org/sparql';
  static const _wikidataBatchSize = 40;
  static const _defaultAnimeLookupLimit = 36;
  static const _animeLookupConcurrency = 4;
  static final _imdbPattern = RegExp(r'\btt\d{5,12}\b', caseSensitive: false);
  static final _separatorPattern = RegExp(
    r'[^a-z0-9\u3040-\u30ff\u3400-\u9fff]+',
  );

  final http.Client _client;
  final BangumiMetadataRepository _bangumiRepository;
  final Duration _cacheTtl;
  final Duration _missCacheTtl;
  final DateTime Function() _now;
  final _cache = <String, _Lookup>{};

  /// Enriches subjects in their original order and leaves unmatched data
  /// untouched. Existing Chinese text always wins over fetched metadata.
  Future<List<AnimeSubject>> enrichSubjects(
    Iterable<AnimeSubject> subjects, {
    bool useBangumiForAnime = true,
    int animeLookupLimit = _defaultAnimeLookupLimit,
  }) async {
    final items = subjects.toList(growable: false);
    if (items.isEmpty) return const [];

    final metadata = <_Lookup?>[];
    final ids = <String>[];
    final anime = <String, AnimeSubject>{};
    final waits = <Future<void>>{};
    final fresh = <String, _Lookup>{};
    final now = _now();

    _Lookup? lookup(AnimeSubject subject) {
      if (!_needsChineseMetadata(subject)) return null;
      final id = _imdbIdFrom(subject);
      if (id == null && (!useBangumiForAnime || animeLookupLimit <= 0)) {
        return null;
      }
      final key = id ?? _animeCacheKey(subject);
      if (key.isEmpty) return null;

      final entry = _cache[key];
      if (entry != null) {
        if (entry.pending case final pending?) {
          waits.add(pending.future);
          return entry;
        }
        if (entry.expiresAt.isAfter(now)) return entry;
        _cache.remove(key);
      }
      if (id == null) {
        if (anime.length >= animeLookupLimit) return null;
        anime[key] = subject;
      }
      final value = fresh[key] = _cache[key] = _Lookup();
      if (id != null) ids.add(key);
      return value;
    }

    // Reserve all keys before scheduling any work, including batches that
    // have to wait for an available worker. Other calls can join by ID.
    for (final item in items) {
      metadata.add(lookup(item));
    }

    Future<void> fill(
      Iterable<String> keys,
      Future<Map<String, ChineseMetadata>> Function() request,
    ) async {
      Map<String, ChineseMetadata>? result;
      try {
        result = await request();
      } catch (_) {
        // Failures do not become negative cache entries.
      }
      for (final key in keys) {
        final slot = fresh[key]!;
        final value = result?[key];
        if (result == null && identical(_cache[key], slot)) _cache.remove(key);
        slot.complete(
          value,
          _now().add(value == null ? _missCacheTtl : _cacheTtl),
        );
      }
    }

    if (ids.isNotEmpty) {
      final batches = [
        for (var i = 0; i < ids.length; i += _wikidataBatchSize)
          ids.skip(i).take(_wikidataBatchSize).toList(growable: false),
      ];
      waits.add(
        _forEachConcurrent(
          batches,
          concurrency: 3,
          action: (batch) => fill(batch, () => _fetchWikidataBatch(batch)),
        ),
      );
    }
    if (anime.isNotEmpty) {
      waits.add(
        _forEachConcurrent(
          anime.entries.toList(growable: false),
          concurrency: _animeLookupConcurrency,
          action: (entry) => fill([
            entry.key,
          ], () async => {entry.key: ?await _fetchBangumiMatch(entry.value)}),
        ),
      );
    }
    if (waits.isNotEmpty) await Future.wait(waits);
    return [
      for (var i = 0; i < items.length; i++)
        _applyMetadata(items[i], metadata[i]?.metadata),
    ];
  }

  Future<AnimeSubject> enrichSubject(
    AnimeSubject subject, {
    bool useBangumiForAnime = true,
  }) async {
    final results = await enrichSubjects(
      [subject],
      useBangumiForAnime: useBangumiForAnime,
      animeLookupLimit: 1,
    );
    return results.single;
  }

  void clearMemoryCache() => _cache.clear();

  Future<Map<String, ChineseMetadata>> _fetchWikidataBatch(
    List<String> imdbIds,
  ) async {
    final values = imdbIds.map((id) => '"$id"').join(' ');
    final query =
        '''
SELECT ?imdb
  (SAMPLE(?zhCnLabelValue) AS ?zhCnLabel)
  (SAMPLE(?zhHansLabelValue) AS ?zhHansLabel)
  (SAMPLE(?zhLabelValue) AS ?zhLabel)
  (SAMPLE(?zhCnDescriptionValue) AS ?zhCnDescription)
  (SAMPLE(?zhHansDescriptionValue) AS ?zhHansDescription)
  (SAMPLE(?zhDescriptionValue) AS ?zhDescription)
WHERE {
  VALUES ?imdb { $values }
  ?item wdt:P345 ?imdb.
  OPTIONAL {
    ?item rdfs:label ?zhCnLabelValue.
    FILTER(LANG(?zhCnLabelValue) = "zh-cn")
  }
  OPTIONAL {
    ?item rdfs:label ?zhHansLabelValue.
    FILTER(LANG(?zhHansLabelValue) = "zh-hans")
  }
  OPTIONAL {
    ?item rdfs:label ?zhLabelValue.
    FILTER(LANG(?zhLabelValue) = "zh")
  }
  OPTIONAL {
    ?item schema:description ?zhCnDescriptionValue.
    FILTER(LANG(?zhCnDescriptionValue) = "zh-cn")
  }
  OPTIONAL {
    ?item schema:description ?zhHansDescriptionValue.
    FILTER(LANG(?zhHansDescriptionValue) = "zh-hans")
  }
  OPTIONAL {
    ?item schema:description ?zhDescriptionValue.
    FILTER(LANG(?zhDescriptionValue) = "zh")
  }
}
GROUP BY ?imdb
''';
    final response = await _client
        .get(
          Uri.parse(
            _wikidataEndpoint,
          ).replace(queryParameters: {'format': 'json', 'query': query}),
          headers: const {
            'Accept': 'application/sparql-results+json',
            'User-Agent': 'anime-app/1.0 (Chinese metadata client)',
          },
        )
        .timeout(const Duration(seconds: 16));
    if (response.statusCode != 200) {
      throw const FormatException('Wikidata unavailable');
    }
    final document = decodeCatalogObject(response);
    final bindings = catalogObject(document['results'])['bindings'];
    if (bindings is! List) throw const FormatException('Missing bindings');
    final matches = <String, ChineseMetadata>{};
    for (final row in catalogRows(bindings)) {
      final imdbId = _bindingValue(row['imdb']).toLowerCase();
      if (!imdbIds.contains(imdbId)) continue;
      final title = _firstChineseBinding(row, const [
        'zhCnLabel',
        'zhHansLabel',
        'zhLabel',
      ]);
      final summary = _firstChineseBinding(row, const [
        'zhCnDescription',
        'zhHansDescription',
        'zhDescription',
      ]);
      final metadata = ChineseMetadata(
        title: title,
        summary: summary,
        provider: 'Wikidata',
      );
      if (!metadata.isEmpty) matches[imdbId] = metadata;
    }
    return matches;
  }

  Future<ChineseMetadata?> _fetchBangumiMatch(AnimeSubject subject) async {
    final query = _bangumiLookupTerm(subject);
    if (query.isEmpty) return null;
    final candidates = await _bangumiRepository
        .searchSubjects(keyword: query, limit: 8)
        .timeout(const Duration(seconds: 14));
    if (candidates is UnavailableBangumiSearch) {
      throw const FormatException('Bangumi unavailable');
    }
    final aliases = {
      _normalizeTitle(subject.title),
      _normalizeTitle(subject.originalTitle),
    }..remove('');
    final exactMatches = candidates
        .where((candidate) {
          final candidateAliases = {
            _normalizeTitle(candidate.title),
            _normalizeTitle(candidate.originalTitle),
          }..remove('');
          return candidateAliases.any(aliases.contains);
        })
        .toList(growable: false);
    if (exactMatches.isEmpty) return null;
    final subjectYear = _year(subject.date);
    final candidate = exactMatches.firstWhere(
      (item) => subjectYear != null && _year(item.date) == subjectYear,
      orElse: () => exactMatches.first,
    );
    final hasDistinctLocalizedTitle =
        candidate.title.trim() != candidate.originalTitle.trim() ||
        // Unknown origin is not evidence that a Han-only original is Chinese.
        const {
          '国语',
          '中文',
          'zh',
          'zh-CN',
          'cn',
        }.contains(candidate.language.trim());
    final title = hasDistinctLocalizedTitle
        ? verifiedChineseText(candidate.title, title: true)
        : null;
    final summary = verifiedChineseText(candidate.summary);
    final metadata = ChineseMetadata(
      title: title,
      summary: summary,
      provider: 'Bangumi',
    );
    return metadata.isEmpty ? null : metadata;
  }

  AnimeSubject _applyMetadata(AnimeSubject subject, ChineseMetadata? metadata) {
    if (metadata == null || metadata.isEmpty) return subject;
    final fetchedTitle = metadata.title?.trim();
    final fetchedSummary = metadata.summary?.trim();
    final title = !isLikelyChineseTitle(subject.title) && fetchedTitle != null
        ? fetchedTitle
        : subject.title;
    final summary =
        !isLikelyChineseText(subject.summary) && fetchedSummary != null
        ? fetchedSummary
        : subject.summary;
    if (title == subject.title && summary == subject.summary) return subject;
    return subject.copyWith(
      title: title,
      originalTitle: subject.originalTitle.trim().isEmpty
          ? subject.title
          : subject.originalTitle,
      summary: summary,
    );
  }

  static String? _imdbIdFrom(AnimeSubject subject) {
    final match = _imdbPattern.firstMatch(subject.source);
    return match?.group(0)?.toLowerCase();
  }

  static bool _isExternalAnime(AnimeSubject subject) {
    final source = subject.source.toLowerCase();
    return source == 'anilist' || source == 'jikan' || source == 'kitsu';
  }

  static bool _needsChineseMetadata(AnimeSubject subject) {
    return !isLikelyChineseTitle(subject.title) ||
        !isLikelyChineseText(subject.summary);
  }

  static String _animeCacheKey(AnimeSubject subject) {
    if (!_isExternalAnime(subject)) return '';
    final title = _normalizeTitle(_bangumiLookupTerm(subject));
    if (title.isEmpty) return '';
    return 'anime:$title:${_year(subject.date) ?? 0}';
  }

  static String _bangumiLookupTerm(AnimeSubject subject) {
    final originalTitle = subject.originalTitle.trim();
    if (originalTitle.isNotEmpty) return originalTitle;
    return subject.title.trim();
  }

  static String _normalizeTitle(String value) {
    return value.toLowerCase().replaceAll(_separatorPattern, '');
  }

  static int? _year(String? date) {
    if (date == null) return null;
    final match = RegExp(r'(19|20)\d{2}').firstMatch(date);
    return int.tryParse(match?.group(0) ?? '');
  }

  static String _bindingValue(Object? value) {
    if (value is Map) return value['value']?.toString().trim() ?? '';
    return '';
  }

  static String? _firstChineseBinding(
    Map<String, dynamic> row,
    List<String> keys,
  ) {
    for (final key in keys) {
      final value = verifiedChineseText(_bindingValue(row[key]));
      if (value != null) return value;
    }
    return null;
  }

  static Future<void> _forEachConcurrent<T>(
    List<T> items, {
    required int concurrency,
    required Future<void> Function(T item) action,
  }) async {
    var nextIndex = 0;
    Future<void> worker() async {
      while (nextIndex < items.length) {
        final index = nextIndex++;
        await action(items[index]);
      }
    }

    final workerCount = items.length < concurrency ? items.length : concurrency;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
  }
}

// Completion writes into the original reservation. Clearing the cache
// detaches old work without keeping a second per-key generation map.
final class _Lookup {
  Completer<void>? pending = Completer<void>();
  late DateTime expiresAt;
  late ChineseMetadata? metadata;

  void complete(ChineseMetadata? value, DateTime expiry) {
    metadata = value;
    expiresAt = expiry;
    pending!.complete();
    pending = null;
  }
}
