import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../core/safety/content_safety.dart';
import '../domain/anime_models.dart';
import '../rules/rule_models.dart';
import 'external_source_adapters.dart' show SourceUriPolicy;

class MacCmsCategory {
  const MacCmsCategory({required this.id, required this.name});

  final String id;
  final String name;
}

class MacCmsEpisodeRoute {
  const MacCmsEpisodeRoute({
    required this.routeName,
    required this.title,
    required this.url,
  });

  final String routeName;
  final String title;
  final String url;

  bool get isDirectMedia {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') ||
        lower.contains('.mp4') ||
        lower.contains('.mkv') ||
        lower.contains('.flv');
  }
}

class MacCmsVodEpisode {
  const MacCmsVodEpisode({
    required this.number,
    required this.title,
    required this.routes,
  });

  final int number;
  final String title;
  final List<MacCmsEpisodeRoute> routes;
}

class MacCmsVodItem {
  const MacCmsVodItem({
    required this.ruleId,
    required this.sourceName,
    required this.apiUrl,
    required this.vodId,
    required this.title,
    required this.typeName,
    required this.isAdult,
    required this.episodes,
    this.coverUrl,
    this.remarks = '',
    this.year = '',
    this.area = '',
    this.blurb = '',
  });

  final String ruleId;
  final String sourceName;
  final String apiUrl;
  final String vodId;
  final String title;
  final String? coverUrl;
  final String typeName;
  final String remarks;
  final String year;
  final String area;
  final String blurb;
  final bool isAdult;
  final List<MacCmsVodEpisode> episodes;

  String get sourceMarker => MacCmsCatalogService.encodeSourceMarker(
    ruleId: ruleId,
    vodId: vodId,
    isAdult: isAdult,
  );

  int get subjectId =>
      stableInt63(stableSubjectKey(source: sourceMarker, identifier: vodId));

  AnimeSubject toSubject() {
    final cleanType = typeName.trim();
    final cleanSummary = blurb.trim().isNotEmpty
        ? blurb.trim()
        : '来自 $sourceName${cleanType.isNotEmpty ? ' · $cleanType' : ''}'
              '${remarks.trim().isNotEmpty ? '（${remarks.trim()}）' : ''}';
    final platform = isAdult ? '成人' : _platformLabelForMacCmsType(cleanType);
    return AnimeSubject(
      id: subjectId,
      title: title,
      originalTitle: title,
      summary: cleanSummary,
      coverUrl: coverUrl,
      bannerUrl: coverUrl,
      date: year.trim().isEmpty ? null : year.trim(),
      platform: platform,
      language: '中文',
      region: area.trim().isEmpty ? '未知' : area.trim(),
      status: remarks.trim().isEmpty ? '已收录' : remarks.trim(),
      categories: [if (cleanType.isNotEmpty) AnimeCategory(name: cleanType)],
      tags: [
        AnimeTag(name: sourceName),
        if (isAdult) const AnimeTag(name: '成人'),
      ],
      totalEpisodes: episodes.isEmpty ? 1 : episodes.length,
      source: sourceMarker,
    );
  }

  AnimeDetailBundle toDetailBundle() {
    final subject = toSubject();
    final mappedEpisodes = episodes.isEmpty
        ? [
            AnimeEpisode(
              id: stableInt63(
                stableEpisodeKey(
                  subjectKey: subject.identityKey,
                  normalizedNumber: 1,
                ),
              ),
              subjectId: subject.id,
              number: 1,
              title: remarks.trim().isEmpty ? '正片' : remarks.trim(),
              airdate: subject.date,
              duration: '',
              description: '',
              thumbnailUrl: coverUrl,
            ),
          ]
        : [
            for (final ep in episodes)
              AnimeEpisode(
                id: stableInt63(
                  stableEpisodeKey(
                    subjectKey: subject.identityKey,
                    normalizedNumber: ep.number,
                  ),
                ),
                subjectId: subject.id,
                number: ep.number,
                title: ep.title,
                airdate: subject.date,
                duration: '',
                description: '',
                thumbnailUrl: coverUrl,
              ),
          ];
    return AnimeDetailBundle(
      subject: subject.copyWith(totalEpisodes: mappedEpisodes.length),
      episodes: List<AnimeEpisode>.unmodifiable(mappedEpisodes),
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  List<PlaybackLine> playbackLinesFor(AnimeEpisode episode) {
    if (episodes.isEmpty) return const [];
    final matched =
        episodes.where((ep) => ep.number == episode.number).firstOrNull ??
        (episode.number >= 1 && episode.number <= episodes.length
            ? episodes[episode.number - 1]
            : episodes.first);
    final lines = <PlaybackLine>[];
    for (var i = 0; i < matched.routes.length; i++) {
      final route = matched.routes[i];
      final lower = route.url.toLowerCase();
      final format = lower.contains('.m3u8')
          ? 'HLS'
          : lower.contains('.mp4')
          ? 'MP4'
          : 'auto';
      lines.add(
        PlaybackLine(
          id: 'maccms:${stableDigest('$sourceMarker|${episode.id}|$i|${route.url}')}',
          episodeId: episode.id,
          providerId: ruleId,
          providerName: sourceName,
          sourceName: sourceName,
          title: route.routeName.isEmpty
              ? route.title
              : '${route.title} · ${route.routeName}',
          quality: format == 'HLS' ? '直链' : '在线',
          format: format,
          url: route.url,
          headers: {'Referer': apiUrl},
          adaptive: format == 'HLS',
          publicHttpOnly: true,
          clientVerified: route.isDirectMedia,
          available: true,
          message: '来自 $sourceName 采集直链',
        ),
      );
    }
    return List<PlaybackLine>.unmodifiable(lines);
  }
}

class MacCmsBrowsePageResult {
  const MacCmsBrowsePageResult({
    this.items = const [],
    this.categories = const [],
    this.page = 1,
    this.pageCount = 1,
    this.total = 0,
  });

  final List<MacCmsVodItem> items;
  final List<MacCmsCategory> categories;
  final int page;
  final int pageCount;
  final int total;

  bool get hasMore => page < pageCount;
}

class MacCmsCatalogService {
  MacCmsCatalogService({
    http.Client? client,
    this.requestTimeout = const Duration(seconds: 7),
    this.searchBudget = const Duration(seconds: 9),
    this.uriPolicy = const SourceUriPolicy(),
  }) : _client =
           client ??
           createUntrustedSourceHttpClient(
             maxResponseBytes: 3 * 1024 * 1024,
             timeout: requestTimeout,
           ),
       _ownsClient = client == null;

  static const _maxCachedItems = 512;
  static const _categoryCacheTtl = Duration(minutes: 15);

  final http.Client _client;
  final bool _ownsClient;
  final Duration requestTimeout;
  final Duration searchBudget;
  final SourceUriPolicy uriPolicy;

  final LinkedHashMap<String, MacCmsVodItem> _itemCache = LinkedHashMap();
  final Map<String, ({DateTime fetchedAt, List<MacCmsCategory> categories})>
  _categoryCache = {};

  static bool isMacCmsSubject(AnimeSubject subject) =>
      subject.source.trim().toLowerCase().startsWith('maccms:');

  static bool isAdultMacCmsSubject(AnimeSubject subject) =>
      subject.source.trim().toLowerCase().startsWith('maccms:adult:');

  static String encodeSourceMarker({
    required String ruleId,
    required String vodId,
    required bool isAdult,
  }) =>
      'maccms:${isAdult ? 'adult' : 'vod'}:${Uri.encodeComponent(ruleId)}:${Uri.encodeComponent(vodId)}';

  static ({bool isAdult, String ruleId, String vodId})? decodeSourceMarker(
    String sourceMarker,
  ) {
    final parts = sourceMarker.trim().split(':');
    if (parts.length != 4 || parts[0].toLowerCase() != 'maccms') return null;
    final kind = parts[1].toLowerCase();
    if (kind != 'vod' && kind != 'adult') return null;
    final ruleId = Uri.decodeComponent(parts[2]).trim();
    final vodId = Uri.decodeComponent(parts[3]).trim();
    if (ruleId.isEmpty || vodId.isEmpty) return null;
    return (isAdult: kind == 'adult', ruleId: ruleId, vodId: vodId);
  }

  static List<RulePlugin> macCmsRulesFrom(
    Iterable<RulePlugin> rules, {
    required bool safeMode,
    bool adultOnly = false,
  }) {
    final list = <RulePlugin>[];
    for (final rule in rules) {
      if (rule.engine.toLowerCase() != 'tvbox-json-api') continue;
      if (!rule.searchable || !rule.canResolveNatively) continue;
      final isAdult = ContentSafety.isAdultRule(rule);
      if (safeMode && isAdult) continue;
      if (adultOnly) {
        final hasHentai = rule.rawConfig['hasHentaiCategory'] == true;
        if (!isAdult && !hasHentai) continue;
      }
      list.add(rule);
    }
    list.sort((a, b) {
      final p = a.priority.compareTo(b.priority);
      if (p != 0) return p;
      return a.name.compareTo(b.name);
    });
    return List<RulePlugin>.unmodifiable(list);
  }

  Future<List<MacCmsVodItem>> search({
    required Iterable<RulePlugin> rules,
    required String keyword,
    required bool safeMode,
    bool adultOnly = false,
    int maxRules = 10,
    int limit = 48,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) return const [];
    if (safeMode && adultOnly) return const [];

    final candidates = macCmsRulesFrom(
      rules,
      safeMode: safeMode,
      adultOnly: adultOnly,
    ).take(maxRules).toList(growable: false);
    if (candidates.isEmpty) return const [];

    final results = <MacCmsVodItem>[];
    final seen = <String>{};
    const concurrency = 5;
    final stopwatch = Stopwatch()..start();

    for (var start = 0; start < candidates.length; start += concurrency) {
      if (stopwatch.elapsed >= searchBudget || results.length >= limit) break;
      final remaining = searchBudget - stopwatch.elapsed;
      final batch = candidates.skip(start).take(concurrency);
      final batches = await Future.wait(
        batch.map(
          (rule) =>
              _searchSingleRule(
                rule,
                query: query,
                safeMode: safeMode,
                adultOnly: adultOnly,
              ).timeout(
                remaining < requestTimeout ? remaining : requestTimeout,
                onTimeout: () => const <MacCmsVodItem>[],
              ),
        ),
      );
      for (final group in batches) {
        for (final item in group) {
          final dedupeKey =
              '${item.isAdult ? 'a' : 'v'}|${item.title.toLowerCase().trim()}|${item.ruleId}|${item.vodId}';
          if (seen.add(dedupeKey)) {
            _rememberItem(item);
            results.add(item);
            if (results.length >= limit) break;
          }
        }
        if (results.length >= limit) break;
      }
    }
    return List<MacCmsVodItem>.unmodifiable(results);
  }

  Future<List<MacCmsCategory>> fetchCategories(
    RulePlugin rule, {
    required bool safeMode,
  }) async {
    if (safeMode && ContentSafety.isAdultRule(rule)) return const [];
    final cacheKey = '${rule.id}|${rule.baseUrl}';
    final cached = _categoryCache[cacheKey];
    List<MacCmsCategory> rawCategories;
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) <= _categoryCacheTtl) {
      rawCategories = cached.categories;
    } else {
      final endpoint = _validatedEndpoint(rule.baseUrl);
      if (endpoint == null) return const [];
      final decoded = await _fetchJson(
        _withParams(endpoint, const {'ac': 'list', 'pg': '1'}),
        rule: rule,
      );
      rawCategories = _parseCategories(decoded);
      _categoryCache[cacheKey] = (
        fetchedAt: DateTime.now(),
        categories: rawCategories,
      );
    }
    if (!safeMode) return rawCategories;
    return rawCategories
        .where((cat) => !ContentSafety.isAdultCategoryLabel(cat.name))
        .toList(growable: false);
  }

  Future<MacCmsBrowsePageResult> browse({
    required RulePlugin rule,
    String? typeId,
    int page = 1,
    String? keyword,
    required bool safeMode,
  }) async {
    if (safeMode && ContentSafety.isAdultRule(rule)) {
      return const MacCmsBrowsePageResult();
    }
    final endpoint = _validatedEndpoint(rule.baseUrl);
    if (endpoint == null) return const MacCmsBrowsePageResult();

    final categoriesFuture = fetchCategories(rule, safeMode: safeMode);
    final query = keyword?.trim() ?? '';
    final params = <String, String>{
      'ac': 'videolist',
      'pg': '${page.clamp(1, 500)}',
      if (typeId != null && typeId.trim().isNotEmpty && query.isEmpty)
        't': typeId.trim(),
      if (query.isNotEmpty) 'wd': query,
    };
    final decoded = await _fetchJson(_withParams(endpoint, params), rule: rule);
    final categories = await categoriesFuture;
    final items = _parseVodItems(
      decoded,
      rule: rule,
      safeMode: safeMode,
      adultOnly: false,
    );
    for (final item in items) {
      _rememberItem(item);
    }
    final pageNum = _intValue(decoded?['page'], fallback: page);
    final pageCount = _intValue(decoded?['pagecount'], fallback: 1);
    final total = _intValue(decoded?['total'], fallback: items.length);
    return MacCmsBrowsePageResult(
      items: List<MacCmsVodItem>.unmodifiable(items),
      categories: List<MacCmsCategory>.unmodifiable(categories),
      page: pageNum,
      pageCount: pageCount,
      total: total,
    );
  }

  Future<MacCmsVodItem?> loadItemForSubject(
    AnimeSubject subject, {
    required Iterable<RulePlugin> rules,
    required bool safeMode,
  }) async {
    final marker = subject.source.trim();
    if (!isMacCmsSubject(subject)) return null;
    if (safeMode && isAdultMacCmsSubject(subject)) return null;

    final cached = _itemCache[marker];
    if (cached != null) {
      if (safeMode && cached.isAdult) return null;
      return cached;
    }

    final parsed = decodeSourceMarker(marker);
    if (parsed == null) return null;
    if (safeMode && parsed.isAdult) return null;

    final rule = rules
        .where((candidate) => candidate.id == parsed.ruleId)
        .firstOrNull;
    if (rule == null) return null;
    if (safeMode && ContentSafety.isAdultRule(rule)) return null;

    final endpoint = _validatedEndpoint(rule.baseUrl);
    if (endpoint == null) return null;
    try {
      final decoded = await _fetchJson(
        _withParams(endpoint, {'ac': 'detail', 'ids': parsed.vodId}),
        rule: rule,
      );
      final items = _parseVodItems(
        decoded,
        rule: rule,
        safeMode: safeMode,
        adultOnly: false,
      );
      final hit =
          items.where((item) => item.vodId == parsed.vodId).firstOrNull ??
          items.firstOrNull;
      if (hit != null) _rememberItem(hit);
      return hit;
    } catch (_) {
      return null;
    }
  }

  Future<List<PlaybackLine>> playbackLinesForSubject(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Iterable<RulePlugin> rules,
    required bool safeMode,
  }) async {
    final item = await loadItemForSubject(
      subject,
      rules: rules,
      safeMode: safeMode,
    );
    if (item == null) return const [];
    return item.playbackLinesFor(episode);
  }

  void clearAdultCache() {
    _itemCache.removeWhere((_, item) => item.isAdult);
  }

  void clearCache() {
    _itemCache.clear();
    _categoryCache.clear();
  }

  void close() {
    clearCache();
    if (_ownsClient) _client.close();
  }

  Future<List<MacCmsVodItem>> _searchSingleRule(
    RulePlugin rule, {
    required String query,
    required bool safeMode,
    required bool adultOnly,
  }) async {
    final endpoint = _validatedEndpoint(rule.baseUrl);
    if (endpoint == null) return const [];
    try {
      final decoded = await _fetchJson(
        _withParams(endpoint, {'ac': 'videolist', 'wd': query}),
        rule: rule,
      );
      return _parseVodItems(
        decoded,
        rule: rule,
        safeMode: safeMode,
        adultOnly: adultOnly,
      );
    } catch (_) {
      return const [];
    }
  }

  Uri? _validatedEndpoint(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !uriPolicy.isAllowed(uri)) return null;
    return uri;
  }

  Uri _withParams(Uri endpoint, Map<String, String> params) {
    final merged = <String, String>{...endpoint.queryParameters}
      ..remove('ac')
      ..remove('wd')
      ..remove('ids')
      ..remove('pg')
      ..remove('t')
      ..addAll(params);
    return endpoint.replace(queryParameters: merged);
  }

  Future<Map<String, dynamic>?> _fetchJson(
    Uri uri, {
    required RulePlugin rule,
  }) async {
    final response = await _client
        .get(
          uri,
          headers: {
            'Accept': 'application/json, text/plain;q=0.9',
            ...rule.requestHeaders,
          },
        )
        .timeout(requestTimeout);
    if (response.statusCode != 200) return null;
    var text = utf8.decode(response.bodyBytes, allowMalformed: true).trim();
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    if (!text.startsWith('{')) return null;
    final decoded = jsonDecode(text);
    return decoded is Map ? decoded.cast<String, dynamic>() : null;
  }

  List<MacCmsCategory> _parseCategories(Map<String, dynamic>? decoded) {
    final raw = decoded?['class'];
    if (raw is! List) return const [];
    final categories = <MacCmsCategory>[];
    final seen = <String>{};
    for (final entry in raw.whereType<Map>()) {
      final id = entry['type_id']?.toString().trim() ?? '';
      final name = entry['type_name']?.toString().trim() ?? '';
      if (id.isEmpty || name.isEmpty) continue;
      if (seen.add(id)) {
        categories.add(MacCmsCategory(id: id, name: name));
      }
    }
    return List<MacCmsCategory>.unmodifiable(categories);
  }

  List<MacCmsVodItem> _parseVodItems(
    Map<String, dynamic>? decoded, {
    required RulePlugin rule,
    required bool safeMode,
    required bool adultOnly,
  }) {
    final rawList = decoded?['list'];
    if (rawList is! List) return const [];
    final ruleIsAdult = ContentSafety.isAdultRule(rule);
    final items = <MacCmsVodItem>[];
    for (final entry in rawList.whereType<Map>()) {
      final map = entry.cast<String, dynamic>();
      final vodId = map['vod_id']?.toString().trim() ?? '';
      final title = (map['vod_name'] ?? map['name'] ?? '').toString().trim();
      if (vodId.isEmpty || title.isEmpty) continue;
      final itemIsAdult = ruleIsAdult || ContentSafety.isAdultMacCmsItem(map);
      if (safeMode && itemIsAdult) continue;
      if (adultOnly && !itemIsAdult) continue;
      final episodes = _parseEpisodes(
        playFrom: map['vod_play_from']?.toString() ?? '',
        playUrl: map['vod_play_url']?.toString() ?? '',
        baseUrl: rule.baseUrl,
      );
      if (episodes.isEmpty) continue;
      final rawPic = (map['vod_pic'] ?? '').toString().trim();
      final coverUri = Uri.tryParse(rawPic);
      final coverUrl = coverUri != null && uriPolicy.isAllowed(coverUri)
          ? coverUri.toString()
          : null;
      items.add(
        MacCmsVodItem(
          ruleId: rule.id,
          sourceName: rule.name,
          apiUrl: rule.baseUrl,
          vodId: vodId,
          title: title,
          coverUrl: coverUrl,
          typeName: (map['type_name'] ?? '').toString().trim(),
          remarks: (map['vod_remarks'] ?? '').toString().trim(),
          year: (map['vod_year'] ?? '').toString().trim(),
          area: (map['vod_area'] ?? '').toString().trim(),
          blurb: _cleanBlurb(
            (map['vod_blurb'] ?? map['vod_content'] ?? '').toString(),
          ),
          isAdult: itemIsAdult,
          episodes: episodes,
        ),
      );
    }
    return items;
  }

  List<MacCmsVodEpisode> _parseEpisodes({
    required String playFrom,
    required String playUrl,
    required String baseUrl,
  }) {
    final trimmed = playUrl.trim();
    if (trimmed.isEmpty) return const [];
    final groupUrls = trimmed.split(r'$$$');
    final groupNames = playFrom.split(r'$$$');

    // Parse each route group into ordered (title, url) lists.
    final parsedGroups =
        <
          ({
            String name,
            List<({String title, String url})> eps,
            bool hasDirect,
          })
        >[];
    for (var g = 0; g < groupUrls.length && g < 32; g++) {
      final rawEps = groupUrls[g].split('#');
      final eps = <({String title, String url})>[];
      var hasDirect = false;
      for (final raw in rawEps.take(1000)) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        final sep = line.indexOf(r'$');
        final epTitle = sep < 0 ? '正片' : line.substring(0, sep).trim();
        final epUrl = sep < 0 ? line : line.substring(sep + 1).trim();
        final uri = Uri.tryParse(epUrl);
        if (uri == null || !uriPolicy.isAllowed(uri)) continue;
        final normalizedUrl = uri.toString();
        final lower = normalizedUrl.toLowerCase();
        if (lower.contains('.m3u8') || lower.contains('.mp4')) {
          hasDirect = true;
        }
        eps.add((
          title: epTitle.isEmpty ? '第${eps.length + 1}集' : epTitle,
          url: normalizedUrl,
        ));
      }
      if (eps.isEmpty) continue;
      final name = g < groupNames.length && groupNames[g].trim().isNotEmpty
          ? groupNames[g].trim()
          : '线路${g + 1}';
      parsedGroups.add((name: name, eps: eps, hasDirect: hasDirect));
    }
    if (parsedGroups.isEmpty) return const [];

    // Prefer direct `.m3u8`/`.mp4` route groups over HTML share pages.
    final directOnly = parsedGroups.where((g) => g.hasDirect).toList();
    final activeGroups = directOnly.isNotEmpty ? directOnly : parsedGroups;
    final primary = activeGroups.first;
    final episodes = <MacCmsVodEpisode>[];
    for (var i = 0; i < primary.eps.length; i++) {
      final routes = <MacCmsEpisodeRoute>[];
      for (final group in activeGroups) {
        if (i >= group.eps.length) continue;
        routes.add(
          MacCmsEpisodeRoute(
            routeName: group.name,
            title: group.eps[i].title,
            url: group.eps[i].url,
          ),
        );
      }
      if (routes.isEmpty) continue;
      episodes.add(
        MacCmsVodEpisode(
          number: i + 1,
          title: primary.eps[i].title,
          routes: List<MacCmsEpisodeRoute>.unmodifiable(routes),
        ),
      );
    }
    return List<MacCmsVodEpisode>.unmodifiable(episodes);
  }

  void _rememberItem(MacCmsVodItem item) {
    final key = item.sourceMarker;
    _itemCache.remove(key);
    _itemCache[key] = item;
    while (_itemCache.length > _maxCachedItems) {
      _itemCache.remove(_itemCache.keys.first);
    }
  }
}

String _platformLabelForMacCmsType(String typeName) {
  final lower = typeName.toLowerCase();
  if (lower.contains('电影') || lower.endsWith('片') || lower.contains('movie')) {
    return '电影';
  }
  if (lower.contains('动漫') || lower.contains('动画') || lower.contains('anime')) {
    return '番剧';
  }
  if (lower.contains('剧') || lower.contains('综艺')) {
    return '剧集';
  }
  return typeName.isEmpty ? '视频' : typeName;
}

String _cleanBlurb(String raw) {
  return raw
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

int _intValue(Object? value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}
