import 'dart:async';

import '../catalog/catalog_query.dart';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../core/safety/content_safety.dart';
import '../domain/anime_models.dart';
import 'chinese_text.dart';

extension _DateSeed on DateTime {
  int get dayOfYear => difference(DateTime(year)).inDays + 1;
}

class _PagedResponse {
  const _PagedResponse.succeeded({
    required this.data,
    required this.total,
    required this.limit,
  }) : succeeded = true;

  const _PagedResponse.failed()
    : data = const [],
      total = 0,
      limit = 0,
      succeeded = false;

  final List<dynamic> data;
  final int total;
  final int limit;
  final bool succeeded;
}

class BangumiTokenValidation {
  const BangumiTokenValidation._({
    required this.isValid,
    required this.message,
    this.userId,
    this.username,
    this.displayName,
  });

  const BangumiTokenValidation.valid({
    required String message,
    String? userId,
    String? username,
    String? displayName,
  }) : this._(
         isValid: true,
         message: message,
         userId: userId,
         username: username,
         displayName: displayName,
       );

  const BangumiTokenValidation.invalid(String message)
    : this._(isValid: false, message: message);

  final bool isValid;
  final String message;
  final String? userId;
  final String? username;
  final String? displayName;
}

class BangumiRateLimitException extends http.ClientException {
  BangumiRateLimitException({required this.retryAt, required Uri uri})
    : super('Bangumi requests are cooling down until $retryAt', uri);

  final DateTime retryAt;
}

class BangumiAccessCredential {
  const BangumiAccessCredential({required this.token, this.accountId});

  final String token;
  final String? accountId;

  @override
  String toString() => 'BangumiAccessCredential(accountId: $accountId)';
}

class BangumiWatchingItem {
  const BangumiWatchingItem({
    required this.subject,
    required this.watchedEpisodes,
    this.updatedAt,
  });

  final AnimeSubject subject;
  final int watchedEpisodes;
  final DateTime? updatedAt;
}

class BangumiMetadataRepository {
  BangumiMetadataRepository({
    http.Client? client,
    String? publicMetadataToken,
    Future<BangumiAccessCredential?> Function()? accessCredentialProvider,
    Future<void> Function(BangumiAccessCredential credential)?
    onAccessTokenRejected,
    DateTime Function()? clock,
    String publicCatalogBaseUrl = _baseUrl,
  }) : _client =
           client ??
           createNetworkHttpClient(
             NetworkRequestPolicy.forService(NetworkServiceKind.metadataApi),
           ),
       _publicMetadataToken = publicMetadataToken,
       _accessCredentialProvider = accessCredentialProvider,
       _onAccessTokenRejected = onAccessTokenRejected,
       _clock = clock ?? DateTime.now,
       _publicCatalogBaseUrl = publicCatalogBaseUrl;

  final http.Client _client;
  final String? _publicMetadataToken;
  bool _publicTokenRejected = false;
  final Future<BangumiAccessCredential?> Function()? _accessCredentialProvider;
  final Future<void> Function(BangumiAccessCredential credential)?
  _onAccessTokenRejected;
  final DateTime Function() _clock;
  final String _publicCatalogBaseUrl;
  DateTime? _publicCatalogDirectRetryAt;
  bool _suppressAccessToken = false;
  int _credentialGeneration = 0;
  DateTime? _rateLimitedUntil;

  static const _baseUrl = 'https://api.bgm.tv';
  static const _recentWindow = Duration(days: 180);
  static const _distinctHomePrefix = 18;
  static const _subjectPageSize = 20;
  static const _episodePageSize = 100;
  static const _defaultRateLimitCooldown = Duration(seconds: 30);
  static const _maxRateLimitCooldown = Duration(minutes: 5);
  static const _headers = {
    'User-Agent':
        'fanyong/Zeluna/1.0 (Flutter; Android/Windows/Web) '
        '(https://github.com/fanyong07/anime)',
    'Accept': 'application/json',
  };

  void close() => _client.close();

  void resetAccessTokenState() {
    _credentialGeneration++;
    _suppressAccessToken = false;
    _publicTokenRejected = false;
  }

  Future<BangumiTokenValidation> validateAccessToken(String token) async {
    final normalized = token.trim();
    if (normalized.length < 16 ||
        normalized.length > 512 ||
        RegExp(r'\s').hasMatch(normalized)) {
      return const BangumiTokenValidation.invalid('令牌格式不正确');
    }
    try {
      final response = await _sendGet(
        Uri.parse('$_baseUrl/v0/me'),
        headers: {..._headers, 'Authorization': 'Bearer $normalized'},
      ).timeout(const Duration(seconds: 12));
      if (response.statusCode == 401) {
        return const BangumiTokenValidation.invalid('令牌无效或已过期');
      }
      if (response.statusCode == 403) {
        return const BangumiTokenValidation.invalid(
          'Bangumi 拒绝了本次验证，请稍后重试或检查令牌权限',
        );
      }
      if (response.statusCode == 429) {
        return const BangumiTokenValidation.invalid('请求过于频繁，请稍后再试');
      }
      if (response.statusCode != 200) {
        return BangumiTokenValidation.invalid(
          'Bangumi 暂时无法验证令牌（HTTP ${response.statusCode}）',
        );
      }
      final json = _decodeResponse(response);
      final userId = _blankToNull(json['id']?.toString());
      final username = _blankToNull(json['username']?.toString());
      final displayName =
          _blankToNull(json['nickname']?.toString()) ?? username;
      if (userId == null && username == null) {
        return const BangumiTokenValidation.invalid('Bangumi 返回了无法识别的账号信息');
      }
      final label = displayName ?? username ?? 'Bangumi 用户';
      return BangumiTokenValidation.valid(
        message: '验证成功：$label',
        userId: userId,
        username: username,
        displayName: displayName,
      );
    } on BangumiRateLimitException {
      return const BangumiTokenValidation.invalid('请求过于频繁，请稍后再试');
    } on TimeoutException {
      return const BangumiTokenValidation.invalid('连接 Bangumi 超时，请检查网络后重试');
    } catch (_) {
      return const BangumiTokenValidation.invalid('无法连接 Bangumi，请检查网络后重试');
    }
  }

  /// [limit] is the page size; a larger library is not silently truncated.
  Future<List<BangumiWatchingItem>> fetchWatchingCollection({
    String? username,
    int limit = 50,
  }) async {
    final generation = _credentialGeneration;
    final credential = await _readAccessCredential();
    if (credential == null) throw const FormatException('请先绑定有效的 Bangumi 令牌');
    if (username == null) {
      final response = await _collectionRequest(
        'GET',
        Uri.parse('$_baseUrl/v0/me'),
        credential,
        generation,
      );
      final me = _collectionJson(response);
      final name = me['username'];
      username = name is String ? _blankToNull(name) : null;
      if (username == null) throw const FormatException('Bangumi 未返回用户名');
    }
    final collectionUri = Uri.parse(
      _baseUrl,
    ).replace(pathSegments: ['v0', 'users', username, 'collections']);
    final items = <BangumiWatchingItem>[];
    var offset = 0;
    while (true) {
      final uri = collectionUri.replace(
        queryParameters: {
          'subject_type': '2',
          'type': '3',
          'limit': '$limit',
          'offset': '$offset',
        },
      );
      final response = await _collectionRequest(
        'GET',
        uri,
        credential,
        generation,
      );
      final page = _collectionJson(response);
      final rows = page['data'];
      if (rows is! List) throw const FormatException('Bangumi 在看列表格式不正确');
      for (final row in rows) {
        if (row is! Map<String, dynamic> ||
            row['subject'] is! Map<String, dynamic>) {
          throw const FormatException('Bangumi 在看条目缺少作品资料');
        }
        final subject = _subjectFromJson(
          row['subject'] as Map<String, dynamic>,
        );
        final watched = _intValue(row['ep_status']);
        if (subject.id <= 0 || watched == null || watched < 0) {
          throw const FormatException('Bangumi 在看条目的编号或进度无效');
        }
        items.add(
          BangumiWatchingItem(
            subject: subject,
            watchedEpisodes: watched,
            updatedAt: DateTime.tryParse(row['updated_at']?.toString() ?? ''),
          ),
        );
      }
      offset += rows.length;
      if (rows.isEmpty || offset >= (_intValue(page['total']) ?? offset)) break;
    }
    return items;
  }

  Map<String, dynamic> _collectionJson(http.Response response) {
    if (response.statusCode != 200) {
      throw FormatException('读取 Bangumi 在看列表失败（HTTP ${response.statusCode}）');
    }
    try {
      return _decodeResponse(response);
    } on FormatException {
      throw const FormatException('Bangumi 返回的数据不是有效 JSON');
    }
  }

  Future<bool> markEpisodeWatched({
    required int subjectId,
    required int episodeId,
  }) async {
    if (subjectId <= 0 || episodeId <= 0) return false;
    final generation = _credentialGeneration;
    final credential = await _readAccessCredential();
    if (credential == null) return false;
    final episodeUri = Uri.parse(
      '$_baseUrl/v0/users/-/collections/-/episodes/$episodeId',
    );
    Future<http.Response> mark() =>
        _collectionRequest('PUT', episodeUri, credential, generation, type: 2);
    try {
      var result = await mark();
      if (result.statusCode == 400 || result.statusCode == 404) {
        final follow = await _collectionRequest(
          'POST',
          Uri.parse('$_baseUrl/v0/users/-/collections/$subjectId'),
          credential,
          generation,
          type: 3,
        );
        if (follow.statusCode ~/ 100 != 2) return false;
        result = await mark();
      }
      return result.statusCode ~/ 100 == 2;
    } on Exception {
      // A rejected token, cooldown or offline device must not interrupt playback.
      return false;
    }
  }

  Future<http.Response> _collectionRequest(
    String method,
    Uri uri,
    BangumiAccessCredential credential,
    int generation, {
    int? type,
  }) async {
    void checkCredential() {
      if (generation != _credentialGeneration) {
        throw const FormatException('Bangumi 账号或令牌已变更，请重新操作');
      }
    }

    checkCredential();
    _ensureRequestAllowed(uri);
    final request = http.Request(method, uri)
      ..followRedirects = false
      ..headers.addAll({
        ..._headers,
        'Authorization': 'Bearer ${credential.token}',
      });
    if (type != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode({'type': type});
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 12));
    checkCredential();
    if (response.statusCode == 401) {
      await _rejectUserToken(credential);
      throw const FormatException('Bangumi 令牌无效或已过期，请重新验证');
    }
    return _acceptResponse(response, uri);
  }

  AnimeHomeFeed fallbackHomeFeed() => _fallbackFeed;

  Future<AnimeHomeFeed> homeFeed() async {
    try {
      final recentFloor = _dateText(DateTime.now().subtract(_recentWindow));
      final batches = await Future.wait([
        _searchSubjectPages(
          keyword: '',
          sort: 'heat',
          filters: {
            'type': const [2],
            'air_date': ['>=$recentFloor'],
          },
          pageSize: 28,
          pages: 3,
        ),
        _searchSubjectPages(
          keyword: '',
          sort: 'score',
          filters: const {
            'type': [2],
          },
          pageSize: 30,
          pages: 3,
        ),
        _searchSubjectPages(
          keyword: '',
          sort: 'rank',
          filters: const {
            'type': [2],
          },
          pageSize: 42,
          pages: 3,
        ),
      ]).timeout(const Duration(seconds: 20));

      if (batches.every((items) => items.isEmpty)) return _fallbackFeed;

      final recentCandidates = _rankHomeSubjects(
        batches[0].isEmpty ? _fallbackSubjects : batches[0],
      );
      final recommendedCandidates = _rankHomeSubjects([
        ...(batches[1].isEmpty ? _fallbackSubjects : batches[1]),
        ...(batches[2].isEmpty ? _fallbackSubjects : batches[2]),
      ]);
      final index = _uniqueSubjects(
        batches[2].isEmpty ? _fallbackSubjects : batches[2],
      );
      final hero = _rankHomeSubjects([
        ...recentCandidates,
        ...recommendedCandidates,
      ]).firstOrNull;
      if (hero == null) return _fallbackFeed;

      final recent = recentCandidates
          .where((subject) => subject.id != hero.id)
          .toList(growable: false);
      final reservedIds = <int>{
        hero.id,
        ...recent.take(_distinctHomePrefix).map((subject) => subject.id),
      };
      final unseenRecommended = recommendedCandidates
          .where((subject) => !reservedIds.contains(subject.id))
          .toList(growable: false);
      final recommended = unseenRecommended.length < _distinctHomePrefix
          ? unseenRecommended
          : [
              ...unseenRecommended,
              ...recommendedCandidates.where(
                (subject) =>
                    subject.id != hero.id && reservedIds.contains(subject.id),
              ),
            ];
      return AnimeHomeFeed(
        hero: hero,
        recent: recent,
        recommended: recommended,
        index: index,
        categories: _buildCategories([
          hero,
          ...recent,
          ...recommended,
          ...index,
        ]),
        tags: _buildTags([hero, ...recent, ...recommended, ...index]),
      );
    } on BangumiRateLimitException {
      rethrow;
    } catch (_) {
      return _fallbackFeed;
    }
  }

  Future<List<AnimeSubject>> subjectsByCategory(String categoryName) async {
    final name = categoryName.trim();
    if (name.isEmpty) return const [];
    final queryNames = _bangumiQueryNames(name);
    final results = await Future.wait([
      for (final queryName in queryNames)
        searchSubjects(
          keyword: '',
          sort: 'heat',
          filters: {
            'type': [2],
            'tag': [queryName],
          },
          limit: 48,
        ),
      for (final queryName in queryNames)
        searchSubjects(
          keyword: '',
          sort: 'heat',
          filters: {
            'type': [2],
            'meta_tags': [queryName],
          },
          limit: 48,
        ),
      searchSubjects(keyword: name, sort: 'match', limit: 24),
    ]).timeout(const Duration(seconds: 20), onTimeout: () => const []);
    return _uniqueSubjects(results.expand((items) => items));
  }

  Future<List<AnimeSubject>> subjectsByTag(String tagName) async {
    final name = tagName.trim();
    if (name.isEmpty) return const [];
    final queryNames = _bangumiQueryNames(name);
    final results = await Future.wait([
      for (final queryName in queryNames)
        searchSubjects(
          keyword: '',
          sort: 'heat',
          filters: {
            'type': [2],
            'tag': [queryName],
          },
          limit: 60,
        ),
      searchSubjects(keyword: name, sort: 'match', limit: 36),
    ]).timeout(const Duration(seconds: 20), onTimeout: () => const []);
    return _uniqueSubjects(results.expand((items) => items));
  }

  /// Public metadata only. A brief cooldown avoids repeating a failed direct
  /// connection for every filter; rate limits are not bypassed through a relay.
  Future<T> withPublicCatalogFallback<T>(
    Future<T> Function() direct,
    Future<T> Function()? fallback, {
    bool preferRelay = false,
  }) async {
    if (preferRelay && fallback != null) {
      try {
        return await fallback();
      } on BangumiRateLimitException {
        rethrow;
      } catch (_) {
        return direct();
      }
    }
    if (fallback != null &&
        _publicCatalogDirectRetryAt?.isAfter(_clock()) == true) {
      return fallback();
    }
    try {
      final result = await direct();
      _publicCatalogDirectRetryAt = null;
      return result;
    } on BangumiRateLimitException {
      rethrow;
    } catch (_) {
      if (fallback == null) rethrow;
      _publicCatalogDirectRetryAt = _clock().add(const Duration(minutes: 2));
      return fallback();
    }
  }

  Future<Map<int, List<AnimeSubject>>> weeklySchedule({
    bool strict = false,
  }) async {
    try {
      final response = await _sendGet(
        Uri.parse('$_publicCatalogBaseUrl/calendar'),
        headers: _headers,
      ).timeout(const Duration(seconds: 16));
      if (response.statusCode != 200) throw StateError('放送日历暂不可用');
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! List) throw const FormatException('Invalid calendar');

      final schedule = {
        for (var day = 0; day < 7; day++) day: <AnimeSubject>[],
      };
      for (final rawGroup in decoded.whereType<Map>()) {
        final group = rawGroup.cast<String, dynamic>();
        final weekday = _intValue(_map(group['weekday'])['id']);
        final items = group['items'];
        if (weekday == null || weekday < 1 || weekday > 7 || items is! List) {
          continue;
        }
        final day = weekday % 7;
        schedule[day]!.addAll(
          items
              .whereType<Map>()
              .map(
                (item) =>
                    _subjectFromCalendarJson(item.cast<String, dynamic>()),
              )
              .where((item) => item.id > 0 && item.title.trim().isNotEmpty)
              .map((item) => item.copyWith(status: '连载中')),
        );
      }
      if (schedule.values.every((items) => items.isEmpty)) return const {};
      return {
        for (final entry in schedule.entries)
          entry.key: _uniqueSubjects(entry.value),
      };
    } on BangumiRateLimitException {
      rethrow;
    } catch (_) {
      if (strict) rethrow;
      return const {};
    }
  }

  /// Keeps the upstream cursor even when a page contains only movies, future
  /// releases or another language. Filtering must never terminate pagination.
  Future<CatalogPageResult> queryCatalog(
    CatalogQuery query, {
    String? cursor,
    bool includeNsfw = false,
  }) async {
    final latest = query.sort == CatalogSortMode.latest;
    final hentaiGenre = includeNsfw && query.genre == '里番';
    // Bangumi has no language field in search. Country tags are useful index
    // hints, followed by an untagged scan so hints never limit completeness.
    final languageTags = switch (query.language) {
      '日语' => const ['日本'],
      '国语' => const ['中国', '国产', '国创', '台湾', '香港'],
      '英语' => const ['美国', '英国'],
      '韩语' => const ['韩国'],
      _ => const <String>[],
    };
    var mode = latest
        ? 'date'
        : languageTags.isNotEmpty
        ? 'tagged'
        : 'search';
    final now = _clock();
    var year = query.year ?? now.year;
    var offset = 0;
    if (cursor != null) {
      final parts = cursor.split(':');
      if (parts.length != 3 ||
          !(latest ? const ['date'] : const ['tagged', 'search']).contains(
            parts[0],
          )) {
        throw const FormatException('Invalid catalogue cursor');
      }
      mode = parts[0];
      if (mode == 'tagged' && languageTags.isEmpty) {
        throw const FormatException('Invalid catalogue cursor');
      }
      year = int.parse(parts[1]);
      offset = int.parse(parts[2]);
      if (year < 1900 || year > now.year + 1 || offset < 0 || offset > 100000) {
        throw const FormatException('Invalid catalogue cursor');
      }
    }
    final result = <AnimeSubject>[];
    String? next;
    final maxScans = mode == 'tagged' ? 1 : 4;
    for (var scan = 0; scan < maxScans; scan++) {
      final pageSize = latest ? 100 : _subjectPageSize;
      final rawItems = <Map<String, dynamic>>[];
      var hasMore = false;
      // Search only accepts heat/rank/score, never a made-up "date" sort.
      // Date ordering comes from the browse endpoint, walking years backwards.
      final genres = query.genre == '全部' || query.genre == '动画' || hentaiGenre
          ? <String?>[null]
          : query.genre == '喜剧'
          ? <String?>['喜剧', '搞笑']
          : <String?>[query.genre];
      final combinations = [
        for (final genre in latest ? <String?>[null] : genres)
          for (final languageTag
              in mode == 'tagged' ? languageTags : <String?>[null])
            (genre, languageTag),
      ];
      for (final (genre, languageTag) in combinations) {
        final uri =
            Uri.parse(
              '$_publicCatalogBaseUrl/v0/${latest ? 'subjects' : 'search/subjects'}',
            ).replace(
              queryParameters: {
                'limit': '$pageSize',
                'offset': '$offset',
                if (latest) ...{'type': '2', 'sort': 'date', 'year': '$year'},
              },
            );
        final response =
            await (latest
                    ? _sendGet(uri, headers: _headers)
                    : _sendPost(
                        uri,
                        headers: const {
                          ..._headers,
                          'Content-Type': 'application/json',
                        },
                        body: jsonEncode({
                          'keyword': '',
                          'sort': query.sort == CatalogSortMode.topRated
                              ? 'score'
                              : 'heat',
                          'filter': {
                            'type': [2],
                            if (!includeNsfw)
                              'nsfw': false
                            else if (hentaiGenre)
                              'nsfw': true,
                            if (genre != null || languageTag != null)
                              'tag': [?genre, ?languageTag],
                            if (query.year != null)
                              'air_date': [
                                '>=${query.year}-01-01',
                                '<${query.year! + 1}-01-01',
                              ],
                          },
                        }),
                      ))
                .timeout(const Duration(seconds: 16));
        if (response.statusCode != 200) throw StateError('片库暂不可用');
        final json = _decodeResponse(response);
        final data = json['data'];
        if (data is! List) {
          throw const FormatException('Invalid catalogue page');
        }
        rawItems.addAll(
          data.whereType<Map>().map((item) => item.cast<String, dynamic>()),
        );
        final total = _intValue(json['total']);
        hasMore =
            hasMore ||
            (data.isNotEmpty &&
                (total == null
                    ? data.length >= pageSize
                    : offset + data.length < total));
      }
      for (final raw in rawItems) {
        final isNsfwItem = raw['nsfw'] == true;
        if (!includeNsfw && isNsfwItem) continue;
        if (hentaiGenre && !isNsfwItem) continue;
        var subject = _subjectFromJson(raw);
        if (isNsfwItem && !ContentSafety.isAdultSubject(subject)) {
          subject = subject.copyWith(
            tags: [
              ...subject.tags,
              const AnimeTag(name: '里番'),
            ],
          );
        }
        if (!includeNsfw && ContentSafety.isAdultSubject(subject)) continue;
        if (subject.id <= 0 ||
            subject.title.trim().isEmpty ||
            !query.matches(subject, now: now, matchGenre: false)) {
          continue;
        }
        // Search has already matched the complete tag index. For date-browse,
        // use all raw tags, not the shortened labels shown on poster cards.
        if (latest &&
            query.genre != '全部' &&
            query.genre != '动画' &&
            !hentaiGenre) {
          final labels = [
            ..._stringList(raw['meta_tags']),
            if (raw['tags'] is List)
              ...(raw['tags'] as List).whereType<Map>().map(
                (tag) => '${tag['name'] ?? ''}',
              ),
          ].join(' ').toLowerCase();
          if (!catalogGenreAliases(
            query.genre,
          ).any((tag) => labels.contains(tag.toLowerCase()))) {
            continue;
          }
        }
        result.add(subject);
      }
      if (hasMore) {
        offset += pageSize;
        next = '$mode:$year:$offset';
      } else if (mode == 'tagged') {
        // Sparse/missing country tags must not turn into a false end-of-list.
        mode = 'search';
        offset = 0;
        next = 'search:$year:0';
      } else if (latest && query.year == null && year > 1900) {
        year--;
        offset = 0;
        next = 'date:$year:0';
      } else {
        next = null;
      }
      if (next == null || result.length >= 20) break;
    }
    final unique = _uniqueSubjects(result);
    if (latest) {
      unique.sort((a, b) => (b.date ?? '').compareTo(a.date ?? ''));
    } else if (query.sort == CatalogSortMode.topRated) {
      unique.sort((a, b) => (b.ratingScore ?? 0).compareTo(a.ratingScore ?? 0));
    }
    return CatalogPageResult(subjects: unique, nextCursor: next);
  }

  Future<List<AnimeSubject>> discoverySubjects() async {
    final batches = await Future.wait([
      _searchSubjectPages(
        keyword: '',
        sort: 'heat',
        filters: const {
          'type': [2],
        },
        pageSize: 36,
        pages: 4,
      ).onError(_emptySubjectsOnRecoverableError),
      _searchSubjectPages(
        keyword: '',
        sort: 'rank',
        filters: const {
          'type': [2],
        },
        pageSize: 36,
        pages: 4,
      ).onError(_emptySubjectsOnRecoverableError),
      _searchSubjectPages(
        keyword: '',
        sort: 'score',
        filters: const {
          'type': [2],
        },
        pageSize: 36,
        pages: 4,
      ).onError(_emptySubjectsOnRecoverableError),
    ]).timeout(const Duration(seconds: 20), onTimeout: () => const []);
    return _uniqueSubjects(batches.expand((items) => items));
  }

  Future<List<AnimeSubject>> searchSubjects({
    required String keyword,
    String sort = 'match',
    Map<String, Object?> filters = const {
      'type': [2],
    },
    int limit = 24,
    int offset = 0,
  }) async {
    final requestLimit = limit.clamp(1, _subjectPageSize).toInt();
    final includeNsfw = filters['nsfw'] == true;
    final uri = Uri.parse(
      '$_baseUrl/v0/search/subjects',
    ).replace(queryParameters: {'limit': '$requestLimit', 'offset': '$offset'});
    final response = await _sendPost(
      uri,
      headers: const {..._headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'keyword': keyword, 'sort': sort, 'filter': filters}),
    );
    if (response.statusCode != 200) return const [];
    final json = _decodeResponse(response);
    final data = json['data'];
    if (data is! List) return const [];
    final subjects = <AnimeSubject>[];
    for (final raw in data.whereType<Map>()) {
      final map = raw.cast<String, dynamic>();
      final isNsfwItem = map['nsfw'] == true;
      if (!includeNsfw && isNsfwItem) continue;
      var subject = _subjectFromJson(map);
      if (isNsfwItem && !ContentSafety.isAdultSubject(subject)) {
        subject = subject.copyWith(
          tags: [
            ...subject.tags,
            const AnimeTag(name: '里番'),
          ],
        );
      }
      if (!includeNsfw && ContentSafety.isAdultSubject(subject)) continue;
      if (subject.title.trim().isEmpty) continue;
      subjects.add(subject);
    }
    return subjects;
  }

  Future<List<AnimeSubject>> _searchSubjectPages({
    required String keyword,
    required String sort,
    required Map<String, Object?> filters,
    required int pageSize,
    required int pages,
  }) async {
    final requestPageSize = pageSize.clamp(1, _subjectPageSize).toInt();
    final batches = await Future.wait([
      for (var page = 0; page < pages; page++)
        searchSubjects(
          keyword: keyword,
          sort: sort,
          filters: filters,
          limit: requestPageSize,
          offset: page * requestPageSize,
        ).onError(_emptySubjectsOnRecoverableError),
    ]);
    return _uniqueSubjects(batches.expand((items) => items));
  }

  Future<AnimeDetailBundle> enrichPublicDetail(AnimeDetailBundle base) async {
    Future<List<dynamic>> extras(String section) async {
      try {
        final uri = Uri.parse(
          '$_publicCatalogBaseUrl/v0/subjects/${base.subject.id}/$section',
        );
        // Public relay requests never carry the user's Bangumi credential.
        final response = await _sendGet(
          uri,
          headers: _headers,
        ).timeout(const Duration(seconds: 8));
        if (response.statusCode != 200) return const [];
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        return decoded is List ? decoded : const [];
      } on Exception {
        return const [];
      }
    }

    final parts = await Future.wait([
      extras('characters'),
      extras('persons'),
      extras('subjects'),
    ]);
    if (parts.every((part) => part.isEmpty)) return base;
    return AnimeDetailBundle(
      subject: base.subject,
      episodes: base.episodes,
      characters: parts[0]
          .whereType<Map>()
          .map((raw) => _characterFromJson(raw.cast<String, dynamic>()))
          .toList(),
      staff: parts[1]
          .whereType<Map>()
          .map((raw) => _staffFromJson(raw.cast<String, dynamic>()))
          .toList(),
      recommendations: parts[2]
          .whereType<Map>()
          .map((raw) => _recommendationFromJson(raw.cast<String, dynamic>()))
          .whereType<AnimeRecommendation>()
          .toList(),
      watchLinks: base.watchLinks,
    );
  }

  Future<AnimeDetailBundle> detail(
    int subjectId, {
    AnimeSubject? fallbackSubject,
  }) async {
    try {
      final results = await Future.wait([
        _getObject('/v0/subjects/$subjectId'),
        _getAllPaged('/v0/episodes', {'subject_id': '$subjectId', 'type': '0'}),
        _getList('/v0/subjects/$subjectId/characters'),
        _getList('/v0/subjects/$subjectId/persons'),
        _getList('/v0/subjects/$subjectId/subjects'),
      ]).timeout(const Duration(seconds: 22));

      final subject = _subjectFromJson(results[0] as Map<String, dynamic>);
      final episodes = _episodesFromRows(results[1] as List, subject);
      final characters = (results[2] as List)
          .whereType<Map>()
          .map((item) => _characterFromJson(item.cast<String, dynamic>()))
          .toList();
      final staff = (results[3] as List)
          .whereType<Map>()
          .map((item) => _staffFromJson(item.cast<String, dynamic>()))
          .toList();
      final recommendations = (results[4] as List)
          .whereType<Map>()
          .map((item) => _recommendationFromJson(item.cast<String, dynamic>()))
          .whereType<AnimeRecommendation>()
          .toList();

      return AnimeDetailBundle(
        subject: subject.copyWith(
          totalEpisodes: episodes.isEmpty
              ? subject.totalEpisodes
              : episodes.length,
          status: episodes.isEmpty ? subject.status : '全${episodes.length}集',
        ),
        episodes: episodes.isEmpty
            ? _fallbackEpisodes(subject)
            : inferSeasonEpisodeNumbers(episodes),
        characters: characters.isEmpty ? _fallbackCharacters : characters,
        staff: staff.isEmpty ? _fallbackStaff : staff,
        recommendations: recommendations.isEmpty
            ? _fallbackRecommendations(subject)
            : recommendations,
      );
    } on BangumiRateLimitException {
      rethrow;
    } catch (_) {
      final subject =
          fallbackSubject ??
          _fallbackSubjects.where((item) => item.id == subjectId).firstOrNull ??
          _unavailableSubject(subjectId);
      return AnimeDetailBundle(
        subject: subject,
        episodes: _fallbackEpisodes(subject),
        characters: _fallbackCharacters,
        staff: _fallbackStaff,
        recommendations: _fallbackRecommendations(subject),
      );
    }
  }

  /// Only regular episodes from the official API. Never synthesize air dates on error.
  Future<List<AnimeEpisode>> episodesForSubject(AnimeSubject subject) async {
    final rows = <dynamic>[];
    while (true) {
      final page = await _getPagedPage('/v0/episodes', {
        'subject_id': '${subject.id}',
        'type': '0',
        'limit': '$_episodePageSize',
        'offset': '${rows.length}',
      });
      if (!page.succeeded) throw const FormatException('读取 Bangumi 分集列表失败');
      rows.addAll(page.data);
      if (page.data.isEmpty || rows.length >= page.total) break;
    }
    return _episodesFromRows(rows, subject);
  }

  List<AnimeEpisode> _episodesFromRows(
    List<dynamic> rows,
    AnimeSubject subject,
  ) =>
      rows
          .whereType<Map<String, dynamic>>()
          .map((row) => _episodeFromJson(row, subject))
          .where((episode) => episode.number > 0)
          .toList()
        ..sort((a, b) => a.number.compareTo(b.number));

  Future<Map<String, dynamic>> _getObject(String path) async {
    final response = await _getWithOptionalAuth(Uri.parse('$_baseUrl$path'));
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Bangumi request failed with HTTP ${response.statusCode}',
        Uri.parse('$_baseUrl$path'),
      );
    }
    return _decodeResponse(response);
  }

  Future<List<dynamic>> _getList(String path) async {
    final response = await _getWithOptionalAuth(Uri.parse('$_baseUrl$path'));
    if (response.statusCode != 200) return const [];
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    return decoded is List ? decoded : const [];
  }

  Future<List<dynamic>> _getAllPaged(
    String path,
    Map<String, String> query,
  ) async {
    final firstPage = await _getPagedPage(path, {
      ...query,
      'limit': '$_episodePageSize',
      'offset': '0',
    });
    if (!firstPage.succeeded) return const [];

    final items = <dynamic>[...firstPage.data];
    final total = firstPage.total > 0 ? firstPage.total : items.length;
    final pageSize = firstPage.limit > 0 ? firstPage.limit : _episodePageSize;
    if (items.length >= total || pageSize <= 0) return items;

    final remainingPages = await Future.wait([
      for (var offset = pageSize; offset < total; offset += pageSize)
        _getPagedPage(path, {
          ...query,
          'limit': '$pageSize',
          'offset': '$offset',
        }).onError(_failedPageOnRecoverableError),
    ]);
    for (final page in remainingPages) {
      if (page.succeeded) items.addAll(page.data);
    }
    return items;
  }

  Future<_PagedResponse> _getPagedPage(
    String path,
    Map<String, String> query,
  ) async {
    final response = await _getWithOptionalAuth(
      Uri.parse('$_baseUrl$path').replace(queryParameters: query),
    );
    if (response.statusCode != 200) return const _PagedResponse.failed();
    final json = _decodeResponse(response);
    final data = json['data'];
    if (data is! List) return const _PagedResponse.failed();
    return _PagedResponse.succeeded(
      data: data,
      total: _intValue(json['total']) ?? data.length,
      limit:
          _intValue(json['limit']) ??
          int.tryParse(query['limit'] ?? '') ??
          data.length,
    );
  }

  List<AnimeSubject> _emptySubjectsOnRecoverableError(
    Object error,
    StackTrace stackTrace,
  ) {
    if (error is BangumiRateLimitException) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return const <AnimeSubject>[];
  }

  _PagedResponse _failedPageOnRecoverableError(
    Object error,
    StackTrace stackTrace,
  ) {
    if (error is BangumiRateLimitException) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return const _PagedResponse.failed();
  }

  Future<http.Response> _sendGet(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    _ensureRequestAllowed(uri);
    final response = await _client.get(uri, headers: headers);
    return _acceptResponse(response, uri);
  }

  Future<http.Response> _sendPost(
    Uri uri, {
    required Map<String, String> headers,
    Object? body,
  }) async {
    _ensureRequestAllowed(uri);
    final response = await _client.post(uri, headers: headers, body: body);
    return _acceptResponse(response, uri);
  }

  http.Response _acceptResponse(http.Response response, Uri uri) {
    if (response.statusCode != 429) return response;
    final seconds = int.tryParse(response.headers['retry-after']?.trim() ?? '');
    final cooldownSeconds = seconds == null
        ? _defaultRateLimitCooldown.inSeconds
        : seconds.clamp(1, _maxRateLimitCooldown.inSeconds).toInt();
    final candidate = _clock().toUtc().add(Duration(seconds: cooldownSeconds));
    final current = _rateLimitedUntil;
    if (current == null || candidate.isAfter(current)) {
      _rateLimitedUntil = candidate;
    }
    throw BangumiRateLimitException(retryAt: _rateLimitedUntil!, uri: uri);
  }

  void _ensureRequestAllowed(Uri uri) {
    final until = _rateLimitedUntil;
    if (until == null) return;
    if (!until.isAfter(_clock().toUtc())) {
      _rateLimitedUntil = null;
      return;
    }
    throw BangumiRateLimitException(retryAt: until, uri: uri);
  }

  Future<http.Response> _getWithOptionalAuth(Uri uri) async {
    final credentialGeneration = _credentialGeneration;
    final publicToken = _publicMetadataToken;
    final credential = publicToken == null
        ? await _readAccessCredential()
        : _publicTokenRejected
        ? null
        : BangumiAccessCredential(token: publicToken);
    if (credential == null || credentialGeneration != _credentialGeneration) {
      return _sendGet(uri, headers: _headers);
    }

    final response = await _sendGet(
      uri,
      headers: {..._headers, 'Authorization': 'Bearer ${credential.token}'},
    );
    if (credentialGeneration != _credentialGeneration) {
      return _sendGet(uri, headers: _headers);
    }
    if (response.statusCode == 401) {
      if (publicToken == null) {
        await _rejectUserToken(credential);
      } else {
        _publicTokenRejected = true;
      }
      return _sendGet(uri, headers: _headers);
    }
    if (response.statusCode == 403) {
      return _sendGet(uri, headers: _headers);
    }
    return response;
  }

  Future<void> _rejectUserToken(BangumiAccessCredential credential) async {
    _suppressAccessToken = true;
    _credentialGeneration++;
    try {
      await _onAccessTokenRejected?.call(credential);
    } on Exception {
      // Secure storage can be unavailable; the token is still disabled in memory.
    }
  }

  Future<BangumiAccessCredential?> _readAccessCredential() async {
    if (_suppressAccessToken) return null;
    try {
      final credential = await _accessCredentialProvider?.call();
      final token = credential?.token.trim() ?? '';
      if (token.isEmpty || RegExp(r'[\r\n]').hasMatch(token)) return null;
      return BangumiAccessCredential(
        token: token,
        accountId: credential?.accountId,
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _decodeResponse(http.Response response) {
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  AnimeSubject _subjectFromJson(Map<String, dynamic> json) {
    final images = _map(json['images']);
    final tags = _tagsFromJson(json['tags']);
    final metaTags = _stringList(json['meta_tags']);
    final countryTags = [
      ...metaTags,
      if (json['tags'] is List)
        ...(json['tags'] as List).whereType<Map>().map(
          (item) => '${item['name'] ?? ''}',
        ),
    ];
    final categories = _categoriesFrom(
      metaTags,
      tags,
      json['platform']?.toString(),
    );
    final rating = _map(json['rating']);
    final title = _bestSubjectTitle(json);
    final originalTitle = json['name']?.toString() ?? title;
    final date = _blankToNull(json['date']?.toString());
    final platform = _blankToNull(json['platform']?.toString()) ?? 'TV';
    final total =
        _intValue(json['total_episodes']) ?? _intValue(json['eps']) ?? 0;
    return AnimeSubject(
      id: _intValue(json['id']) ?? 0,
      title: title,
      originalTitle: originalTitle,
      summary: _cleanChineseSummary(json['summary']?.toString()),
      coverUrl:
          _blankToNull(images['common']?.toString()) ??
          _blankToNull(images['large']?.toString()) ??
          _blankToNull(json['image']?.toString()),
      bannerUrl: null,
      date: date,
      platform: platform,
      language: _languageFrom(countryTags, originalTitle),
      region: _regionFrom(countryTags, originalTitle),
      status: total > 0 ? '全$total集' : '未确定',
      categories: categories,
      tags: tags,
      totalEpisodes: total,
      ratingScore: double.tryParse('${rating['score']}'),
      ratingRank: _intValue(rating['rank']),
      ratingTotal: _intValue(rating['total']),
    );
  }

  AnimeSubject _subjectFromCalendarJson(Map<String, dynamic> json) {
    final rating = _map(json['rating']);
    return _subjectFromJson({
      ...json,
      'date': json['air_date'],
      'platform': _blankToNull(json['platform']?.toString()) ?? 'TV',
      'rating': {...rating, if (json['rank'] != null) 'rank': json['rank']},
    });
  }

  AnimeEpisode _episodeFromJson(
    Map<String, dynamic> json,
    AnimeSubject subject,
  ) {
    final ep = _intValue(json['ep']);
    final sort = _intValue(json['sort']);
    final number = ep ?? sort ?? 0;
    final title = _bestChineseTitle(json['name_cn']);
    return AnimeEpisode(
      id: _intValue(json['id']) ?? 0,
      subjectId: subject.id,
      number: number,
      title: title.startsWith('第') ? '' : title,
      airdate: _blankToNull(json['airdate']?.toString()),
      duration:
          _blankToNull(json['duration']?.toString()) ??
          _formatSeconds(_intValue(json['duration_seconds']) ?? 0),
      description: _cleanChineseDescription(json['desc']?.toString()),
      thumbnailUrl: subject.coverUrl,
    );
  }

  AnimeCharacter _characterFromJson(Map<String, dynamic> json) {
    final actors = json['actors'] is List ? json['actors'] as List : const [];
    final cv = actors
        .whereType<Map>()
        .map((item) => _bestTitle(item['name_cn'], item['name']))
        .where((item) => item.isNotEmpty)
        .take(2)
        .join(' / ');
    return AnimeCharacter(
      id: _intValue(json['id']) ?? 0,
      name: _bestTitle(json['name_cn'], json['name']),
      relation: _blankToNull(json['relation']?.toString()) ?? '角色',
      cv: cv.isEmpty ? '未知' : cv,
      summary: _cleanChineseSummary(json['summary']?.toString()),
      imageUrl: _imageFrom(json['images']),
    );
  }

  AnimeStaff _staffFromJson(Map<String, dynamic> json) {
    final career = _stringList(json['career']).join('/');
    return AnimeStaff(
      id: _intValue(json['id']) ?? 0,
      name: _bestTitle(json['name_cn'], json['name']),
      role: _blankToNull(json['relation']?.toString()) ?? '制作人员',
      career: career.isEmpty
          ? _blankToNull(json['eps']?.toString()) ?? '制作'
          : career,
      imageUrl: _imageFrom(json['images']),
    );
  }

  AnimeRecommendation? _recommendationFromJson(Map<String, dynamic> json) {
    final id = _intValue(json['id']);
    if (id == null) return null;
    final subject = AnimeSubject(
      id: id,
      title: _bestSubjectTitle(json),
      originalTitle: json['name']?.toString() ?? '',
      summary: '',
      coverUrl: _imageFrom(json['images']),
      bannerUrl: null,
      date: null,
      platform: '',
      language: '日语',
      region: '日本',
      status: '',
      categories: const [AnimeCategory(name: '动画')],
      tags: const [],
      totalEpisodes: 0,
    );
    return AnimeRecommendation(
      subject: subject,
      relation:
          verifiedChineseText(json['relation']?.toString(), title: true) ??
          '相关',
    );
  }

  List<AnimeTag> _tagsFromJson(Object? value) {
    if (value is! List) return const [];
    final localized = <String, AnimeTag>{};
    for (final item in value.whereType<Map>()) {
      final name = _localizedTagName(item['name']?.toString() ?? '');
      if (!isLikelyChineseTitle(name)) continue;
      final tag = AnimeTag(name: name, count: _intValue(item['count']) ?? 0);
      final current = localized[name];
      if (current == null || tag.count > current.count) localized[name] = tag;
      if (localized.length >= 28) break;
    }
    return localized.values.toList(growable: false);
  }

  List<AnimeCategory> _categoriesFrom(
    List<String> metaTags,
    List<AnimeTag> tags,
    String? platform,
  ) {
    final names = <String>{};
    final all = [...metaTags, ...tags.map((item) => item.name), ?platform];
    for (final rawItem in all) {
      final item = _localizedTagName(rawItem);
      if (_categoryNames.contains(item)) names.add(item);
      if (item.contains('动画')) names.add('动画');
      if (item.contains('喜剧')) names.add('喜剧');
      if (item.contains('奇幻')) names.add('奇幻');
      if (item.contains('动作')) names.add('动作冒险');
      if (item.contains('冒险')) names.add('冒险');
      if (item.contains('剧情')) names.add('剧情');
      if (item.contains('科幻')) names.add('科幻');
      if (item.contains('校园')) names.add('校园');
    }
    if (names.isEmpty) names.add('动画');
    return names.take(4).map((name) => AnimeCategory(name: name)).toList();
  }

  List<AnimeCategory> _buildCategories(List<AnimeSubject> subjects) {
    final uniqueSubjects = _uniqueSubjects(subjects);
    final counts = <String, int>{};
    final candidates = <String, List<AnimeSubject>>{};
    for (final subject in uniqueSubjects) {
      for (final category in subject.categories) {
        counts[category.name] = (counts[category.name] ?? 0) + 1;
        candidates.putIfAbsent(category.name, () => []).add(subject);
      }
    }
    final entries = counts.entries.toList()
      ..sort((a, b) {
        final countOrder = b.value.compareTo(a.value);
        return countOrder != 0 ? countOrder : a.key.compareTo(b.key);
      });
    final usedImages = <String>{};
    return [
      for (final entry in entries.take(60))
        AnimeCategory(
          name: entry.key,
          count: entry.value,
          imageUrl: _representativeImage(
            candidates[entry.key] ?? const [],
            usedImages,
          ),
        ),
    ];
  }

  List<AnimeTag> _buildTags(List<AnimeSubject> subjects) {
    final uniqueSubjects = _uniqueSubjects(subjects);
    final counts = <String, int>{};
    final candidates = <String, List<AnimeSubject>>{};
    for (final subject in uniqueSubjects) {
      for (final tag in subject.tags) {
        counts[tag.name] = max(counts[tag.name] ?? 0, tag.count);
        candidates.putIfAbsent(tag.name, () => []).add(subject);
      }
    }
    final entries = counts.entries.toList()
      ..sort((a, b) {
        final countOrder = b.value.compareTo(a.value);
        return countOrder != 0 ? countOrder : a.key.compareTo(b.key);
      });
    final usedImages = <String>{};
    return [
      for (final entry in entries.take(90))
        AnimeTag(
          name: entry.key,
          count: entry.value,
          imageUrl: _representativeImage(
            candidates[entry.key] ?? const [],
            usedImages,
          ),
        ),
    ];
  }

  List<AnimeSubject> _uniqueSubjects(Iterable<AnimeSubject> subjects) {
    final seen = <int>{};
    final unique = <AnimeSubject>[];
    for (final subject in subjects) {
      if (subject.id <= 0 || !seen.add(subject.id)) continue;
      unique.add(subject);
    }
    return unique;
  }

  List<AnimeSubject> _rankHomeSubjects(Iterable<AnimeSubject> subjects) {
    final unique = _uniqueSubjects(subjects);
    if (unique.length <= 1) return unique;
    final now = DateTime.now();
    final seed = now.year * 1000 + now.dayOfYear;
    final ranked =
        [
          for (final subject in unique)
            MapEntry(_homeQualityScore(subject, now), subject),
        ]..sort((a, b) {
          final scoreOrder = b.key.compareTo(a.key);
          if (scoreOrder != 0) return scoreOrder;
          return _stableDailyScore(
            a.value,
            seed,
          ).compareTo(_stableDailyScore(b.value, seed));
        });
    return ranked.map((entry) => entry.value).toList(growable: false);
  }

  int _homeQualityScore(AnimeSubject subject, DateTime now) {
    var score = 0;
    if (subject.coverUrl != null) score += 1000;
    if (subject.bannerUrl != null) score += 250;

    final date = DateTime.tryParse(subject.date ?? '');
    if (date != null) {
      final age = now.difference(date).inDays;
      score += age < 0 ? 620 : max(0, 600 - age * 2);
    }

    final ratingScore = subject.ratingScore;
    if (ratingScore != null) score += 180 + (ratingScore * 18).round();
    final ratingTotal = subject.ratingTotal;
    if (ratingTotal != null && ratingTotal > 0) {
      score += min(180, (log(ratingTotal + 1) * 18).round());
    }
    final ratingRank = subject.ratingRank;
    if (ratingRank != null && ratingRank > 0) {
      score += max(0, 120 - ratingRank ~/ 100);
    }
    if (ratingScore != null && ratingTotal != null && ratingRank != null) {
      score += 120;
    }
    return score;
  }

  String? _representativeImage(
    Iterable<AnimeSubject> subjects,
    Set<String> usedImages,
  ) {
    final images = _rankHomeSubjects(subjects)
        .map((subject) => subject.bannerUrl ?? subject.coverUrl)
        .whereType<String>()
        .where((image) => image.trim().isNotEmpty)
        .toList(growable: false);
    for (final image in images) {
      if (usedImages.add(image)) return image;
    }
    return images.firstOrNull;
  }

  Map<String, dynamic> _map(Object? value) {
    if (value is Map) return value.cast<String, dynamic>();
    return const {};
  }

  List<String> _stringList(Object? value) {
    if (value is List) return value.map((item) => item.toString()).toList();
    if (value is String && value.isNotEmpty) return [value];
    return const [];
  }

  String? _imageFrom(Object? images) {
    final map = _map(images);
    return _blankToNull(map['large']?.toString()) ??
        _blankToNull(map['medium']?.toString()) ??
        _blankToNull(map['grid']?.toString()) ??
        _blankToNull(map['small']?.toString());
  }

  String _bestTitle(Object? cn, Object? original) {
    final cnText = cn?.toString().trim() ?? '';
    if (cnText.isNotEmpty) return cnText;
    return original?.toString().trim() ?? '';
  }

  String _bestSubjectTitle(Map<String, dynamic> json) {
    final candidates = <({int score, String value})>[];

    void addCandidate(Object? rawValue, int score) {
      final value = verifiedChineseText(rawValue?.toString(), title: true);
      if (value == null) return;
      candidates.add((score: score, value: value));
    }

    final chineseName = json['name_cn']?.toString().trim() ?? '';
    addCandidate(chineseName, 1000);
    final infobox = json['infobox'];
    if (infobox is List) {
      for (final rawItem in infobox.whereType<Map>()) {
        final item = rawItem.cast<Object?, Object?>();
        final key = item['key']?.toString().trim() ?? '';
        if (!_isChineseTitleInfoboxKey(key)) continue;
        final baseScore = _chineseTitleKeyScore(key);
        final value = item['value'];
        if (value is List) {
          for (final rawAlias in value) {
            if (rawAlias is Map) {
              final aliasKey =
                  rawAlias['k']?.toString().trim() ??
                  rawAlias['key']?.toString().trim() ??
                  '';
              final aliasValue =
                  rawAlias['v'] ?? rawAlias['value'] ?? rawAlias['name'];
              addCandidate(
                aliasValue,
                baseScore + _chineseTitleKeyScore(aliasKey),
              );
            } else {
              addCandidate(rawAlias, baseScore);
            }
          }
        } else if (value is Map) {
          final aliasKey =
              value['k']?.toString().trim() ??
              value['key']?.toString().trim() ??
              '';
          addCandidate(
            value['v'] ?? value['value'] ?? value['name'],
            baseScore + _chineseTitleKeyScore(aliasKey),
          );
        } else {
          addCandidate(value, baseScore);
        }
      }
    }
    if (candidates.isNotEmpty) {
      candidates.sort((first, second) {
        final scoreOrder = second.score.compareTo(first.score);
        if (scoreOrder != 0) return scoreOrder;
        return first.value.length.compareTo(second.value.length);
      });
      return candidates.first.value;
    }
    if (chineseName.isNotEmpty) return chineseName;
    return json['name']?.toString().trim() ?? '';
  }

  String _bestChineseTitle(Object? cn) {
    return verifiedChineseText(cn?.toString(), title: true) ?? '';
  }

  bool _isChineseTitleInfoboxKey(String value) {
    final key = value.toLowerCase();
    return key.contains('中文名') ||
        key.contains('中文译') ||
        key.contains('简体') ||
        key.contains('大陆') ||
        key == '别名';
  }

  int _chineseTitleKeyScore(String value) {
    final key = value.toLowerCase();
    if (key.contains('大陆版权译') || key.contains('大陆官方')) return 1200;
    if (key.contains('简体中文') || key.contains('简中')) return 1100;
    if (key.contains('中文名') || key.contains('中文译')) return 900;
    if (key.contains('大陆') || key.contains('中文')) return 800;
    if (key == '别名') return 40;
    return 0;
  }

  String _localizedTagName(String value) {
    final text = value.trim();
    if (text.isEmpty) return '';
    return _bangumiTagTranslations[text.toLowerCase()] ?? text;
  }

  List<String> _bangumiQueryNames(String value) {
    return <String>{
      value,
      ?_bangumiLocalizedQueryAliases[value],
    }.toList(growable: false);
  }

  int? _intValue(Object? value) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '');
  }

  String? _blankToNull(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return null;
    return text;
  }

  String _cleanChineseSummary(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return '暂无中文简介。';
    final extracted = _extractChineseSummary(text);
    return extracted ?? '暂无中文简介。';
  }

  String _cleanChineseDescription(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return '';
    return _extractChineseSummary(text) ?? '';
  }

  String? _extractChineseSummary(String value) {
    final normalized = value.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final chineseMarker = RegExp(
      r'[\[【（(]\s*(?:中文简介|中文介绍|中文剧情简介)\s*[\]】）)]',
      caseSensitive: false,
    );
    final originalMarker = RegExp(
      r'[\[【（(]\s*(?:简介原文|原文简介|原文)\s*[\]】）)]',
      caseSensitive: false,
    );

    final chineseMatch = chineseMarker.firstMatch(normalized);
    if (chineseMatch != null) {
      var localized = normalized.substring(chineseMatch.end);
      final followingOriginal = originalMarker.firstMatch(localized);
      if (followingOriginal != null) {
        localized = localized.substring(0, followingOriginal.start);
      }
      final selected = _bestChineseSummaryBlock(localized);
      if (selected != null) return selected;
    }

    final originalMatch = originalMarker.firstMatch(normalized);
    if (originalMatch != null) {
      final selected = _bestChineseSummaryBlock(
        normalized.substring(0, originalMatch.start),
      );
      if (selected != null) return selected;
    }
    return _bestChineseSummaryBlock(normalized);
  }

  String? _bestChineseSummaryBlock(String value) {
    final candidates = <String>[];

    void addGroup(List<String> blocks) {
      if (blocks.isEmpty) return;
      final text = blocks.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
      if (isLikelyChineseText(text)) candidates.add(text);
    }

    void collect(Iterable<String> rawBlocks) {
      var group = <String>[];
      for (final rawBlock in rawBlocks) {
        final block = rawBlock.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (block.isEmpty) continue;
        if (isLikelyChineseText(block)) {
          group.add(block);
        } else {
          addGroup(group);
          group = <String>[];
        }
      }
      addGroup(group);
    }

    final paragraphs = value.split(RegExp(r'\n\s*\n+'));
    if (paragraphs.length > 1) collect(paragraphs);
    final lines = value.split('\n');
    if (lines.length > 1) collect(lines);
    final sentences = <String>[];
    var sentenceStart = 0;
    for (final match in RegExp(r'[。！？!?]+').allMatches(value)) {
      sentences.add(value.substring(sentenceStart, match.end));
      sentenceStart = match.end;
    }
    if (sentenceStart < value.length) {
      sentences.add(value.substring(sentenceStart));
    }
    if (sentences.length > 1) collect(sentences);
    final compact = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (candidates.isEmpty && isLikelyChineseText(compact)) {
      candidates.add(compact);
    }
    if (candidates.isEmpty) return null;
    candidates.sort((first, second) {
      final firstHan = RegExp(r'[\u3400-\u9fff]').allMatches(first).length;
      final secondHan = RegExp(r'[\u3400-\u9fff]').allMatches(second).length;
      final hanOrder = secondHan.compareTo(firstHan);
      return hanOrder != 0 ? hanOrder : second.length.compareTo(first.length);
    });
    return candidates.first;
  }

  String _formatSeconds(int seconds) {
    if (seconds <= 0) return '';
    final minutes = (seconds ~/ 60).toString().padLeft(2, '0');
    final rest = (seconds % 60).toString().padLeft(2, '0');
    return '$minutes:$rest';
  }

  String _dateText(DateTime date) {
    final month = '${date.month}'.padLeft(2, '0');
    final day = '${date.day}'.padLeft(2, '0');
    return '${date.year}-$month-$day';
  }

  String _languageFrom(List<String> tags, String originalTitle) {
    final text = tags.join('/').toLowerCase();
    if (['国产', '国创', '国漫', '中国', '台湾', '香港', 'chinese'].any(text.contains)) {
      return '国语';
    }
    if (['美国', '英国', '英语', 'english'].any(text.contains)) return '英语';
    if (['韩国', 'korean'].any(text.contains)) return '韩语';
    if (['法国', 'french'].any(text.contains)) return '法语';
    if (['德国', 'german'].any(text.contains)) return '德语';
    if (['日本', 'japanese'].any(text.contains) ||
        RegExp(r'[ぁ-ゟ゠-ヿ]').hasMatch(originalTitle)) {
      return '日语';
    }
    return '未知';
  }

  String _regionFrom(List<String> tags, String originalTitle) =>
      switch (_languageFrom(tags, originalTitle)) {
        '国语' => '中国',
        '英语' => '欧美',
        '韩语' => '韩国',
        '法语' => '法国',
        '德语' => '德国',
        '日语' => '日本',
        _ => '未知',
      };
}

const _bangumiTagTranslations = <String, String>{
  'anime': '动画',
  'animation': '动画',
  'tv': '电视动画',
  'web': '网络动画',
  'movie': '动画电影',
  'ova': '原创动画录像',
  'ona': '网络动画',
  'action': '动作',
  'adventure': '冒险',
  'comedy': '喜剧',
  'drama': '剧情',
  'fantasy': '奇幻',
  'romance': '恋爱',
  'mystery': '悬疑',
  'horror': '恐怖',
  'music': '音乐',
  'school': '校园',
  'sci-fi': '科幻',
  'science fiction': '科幻',
  'slice of life': '日常',
  'supernatural': '超自然',
  'manga adaptation': '漫画改',
  'novel adaptation': '小说改',
  'original': '原创',
};

const _bangumiLocalizedQueryAliases = <String, String>{
  '动画': 'Animation',
  '电视动画': 'TV',
  '网络动画': 'ONA',
  '动画电影': 'Movie',
  '原创动画录像': 'OVA',
  '动作': 'Action',
  '动作冒险': 'Action',
  '冒险': 'Adventure',
  '喜剧': 'Comedy',
  '剧情': 'Drama',
  '奇幻': 'Fantasy',
  '恋爱': 'Romance',
  '悬疑': 'Mystery',
  '恐怖': 'Horror',
  '音乐': 'Music',
  '校园': 'School',
  '科幻': 'Sci-Fi',
  '日常': 'Slice of Life',
  '超自然': 'Supernatural',
  '漫画改': 'Manga adaptation',
  '小说改': 'Novel adaptation',
  '原创': 'Original',
};

const _categoryNames = {
  '动画',
  '电视动画',
  '网络动画',
  '动画电影',
  '原创动画录像',
  '喜剧',
  '奇幻',
  '家庭',
  '儿童',
  '动作冒险',
  '剧情',
  '冒险',
  '动作',
  '科幻',
  '悬疑',
  '恐怖',
  '战斗',
  '音乐',
  '校园',
  '恋爱',
  '日常',
  '超自然',
};

const _fallbackBocchiId = 328609;
const _fallbackBocchiCoverUrl =
    'https://api.bgm.tv/v0/subjects/328609/image?type=common';
const _fallbackFrierenId = 400602;
const _fallbackFrierenCoverUrl =
    'https://api.bgm.tv/v0/subjects/400602/image?type=common';
const _fallbackDungeonMeshiId = 395378;
const _fallbackDungeonMeshiCoverUrl =
    'https://api.bgm.tv/v0/subjects/395378/image?type=common';

AnimeSubject _unavailableSubject(int subjectId) => AnimeSubject(
  id: subjectId,
  title: 'Bangumi 条目 $subjectId',
  originalTitle: 'Bangumi subject $subjectId',
  summary: 'Bangumi 资料暂时不可用，请稍后重试。',
  coverUrl: 'https://api.bgm.tv/v0/subjects/$subjectId/image?type=common',
  bannerUrl: null,
  date: null,
  platform: 'TV',
  language: '未知',
  region: '未知',
  status: '资料暂不可用',
  categories: const [],
  tags: const [],
  totalEpisodes: 0,
);

final _fallbackSubjects = [
  const AnimeSubject(
    id: _fallbackBocchiId,
    title: '孤独摇滚！',
    originalTitle: 'ぼっち・ざ・ろっく！',
    summary: '极度怕生的少女后藤一里因为吉他结识乐队伙伴，在舞台和日常里一点点靠近自己真正想成为的样子。',
    coverUrl: _fallbackBocchiCoverUrl,
    bannerUrl: null,
    date: '2022-10-08',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '全12集',
    categories: [
      AnimeCategory(name: '动画'),
      AnimeCategory(name: '音乐'),
      AnimeCategory(name: '日常'),
    ],
    tags: [
      AnimeTag(name: '音乐', count: 120),
      AnimeTag(name: '乐队', count: 88),
      AnimeTag(name: '芳文社', count: 61),
    ],
    totalEpisodes: 12,
    ratingScore: 8.3,
    ratingRank: 130,
    ratingTotal: 12000,
  ),
  const AnimeSubject(
    id: _fallbackFrierenId,
    title: '葬送的芙莉莲',
    originalTitle: '葬送のフリーレン',
    summary: '勇者一行讨伐魔王之后，长寿精灵芙莉莲重新踏上旅途，学习理解人类短暂却明亮的一生。',
    coverUrl: _fallbackFrierenCoverUrl,
    bannerUrl: null,
    date: '2023-09-29',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '全28集',
    categories: [
      AnimeCategory(name: '动画'),
      AnimeCategory(name: '奇幻'),
      AnimeCategory(name: '冒险'),
    ],
    tags: [
      AnimeTag(name: '奇幻', count: 160),
      AnimeTag(name: '旅行', count: 70),
      AnimeTag(name: '漫画改', count: 110),
    ],
    totalEpisodes: 28,
    ratingScore: 8.8,
    ratingRank: 30,
    ratingTotal: 16000,
  ),
  const AnimeSubject(
    id: _fallbackDungeonMeshiId,
    title: '迷宫饭',
    originalTitle: 'ダンジョン飯',
    summary: '一支冒险队深入地下城救人，同时认真研究如何把沿途魔物做成一顿像样的饭。',
    coverUrl: _fallbackDungeonMeshiCoverUrl,
    bannerUrl: null,
    date: '2024-01-04',
    platform: 'TV',
    language: '日语',
    region: '日本',
    status: '全24集',
    categories: [
      AnimeCategory(name: '动画'),
      AnimeCategory(name: '奇幻'),
      AnimeCategory(name: '喜剧'),
    ],
    tags: [
      AnimeTag(name: '美食', count: 78),
      AnimeTag(name: '奇幻', count: 120),
      AnimeTag(name: 'TRIGGER', count: 64),
    ],
    totalEpisodes: 24,
    ratingScore: 8.1,
    ratingRank: 220,
    ratingTotal: 9800,
  ),
];

AnimeHomeFeed get _fallbackFeed {
  final recommended = _rotateSubjectsForToday(_fallbackSubjects);
  return AnimeHomeFeed(
    hero: recommended.firstOrNull ?? _fallbackSubjects.first,
    recent: _fallbackSubjects,
    recommended: recommended,
    index: _fallbackSubjects,
    categories: const [
      AnimeCategory(
        name: '动画',
        count: 35681,
        imageUrl: _fallbackFrierenCoverUrl,
      ),
      AnimeCategory(
        name: '喜剧',
        count: 11599,
        imageUrl: _fallbackDungeonMeshiCoverUrl,
      ),
      AnimeCategory(name: '奇幻', count: 8676, imageUrl: _fallbackBocchiCoverUrl),
    ],
    tags: const [
      AnimeTag(name: 'TV', count: 12883, imageUrl: _fallbackBocchiCoverUrl),
      AnimeTag(name: '日本', count: 10822, imageUrl: _fallbackFrierenCoverUrl),
      AnimeTag(
        name: '漫画改',
        count: 5899,
        imageUrl: _fallbackDungeonMeshiCoverUrl,
      ),
    ],
  );
}

List<AnimeEpisode> _fallbackEpisodes(AnimeSubject subject) {
  final count = subject.totalEpisodes <= 0
      ? 12
      : min(subject.totalEpisodes, 28);
  return [
    for (var i = 1; i <= count; i++)
      AnimeEpisode(
        id: subject.id * 1000 + i,
        subjectId: subject.id,
        number: i,
        title: '',
        airdate: subject.date,
        duration: '24:00',
        description: '${subject.title} 第$i集资料，播放线路后续从你自己的源接口接入。',
        thumbnailUrl: subject.coverUrl,
      ),
  ];
}

final _fallbackCharacters = [
  const AnimeCharacter(
    id: 1,
    name: '主角',
    relation: '主角',
    cv: '未知',
    summary: '角色资料待 Bangumi 返回。',
  ),
  const AnimeCharacter(
    id: 2,
    name: '伙伴',
    relation: '配角',
    cv: '未知',
    summary: '角色资料待 Bangumi 返回。',
  ),
];

final _fallbackStaff = [
  const AnimeStaff(
    id: 1,
    name: '制作团队',
    role: '动画制作',
    career: '制作',
    imageUrl: null,
  ),
  const AnimeStaff(
    id: 2,
    name: '监督',
    role: '监督',
    career: 'director',
    imageUrl: null,
  ),
];

List<AnimeRecommendation> _fallbackRecommendations(AnimeSubject subject) {
  return [
    for (final item in _fallbackSubjects.where((item) => item.id != subject.id))
      AnimeRecommendation(subject: item, relation: '推荐'),
  ];
}

List<AnimeSubject> _rotateSubjectsForToday(List<AnimeSubject> subjects) {
  if (subjects.length <= 1) return subjects;
  final now = DateTime.now();
  final seed = now.year * 1000 + now.dayOfYear;
  final decorated = [
    for (final subject in subjects)
      MapEntry(_stableDailyScore(subject, seed), subject),
  ]..sort((a, b) => a.key.compareTo(b.key));
  return decorated.map((entry) => entry.value).toList(growable: false);
}

int _stableDailyScore(AnimeSubject subject, int seed) {
  var value = subject.id ^ seed ^ _stableTextHash(subject.title);
  value = 0x1fffffff & (value + 0x7ed55d16 + (value << 12));
  value = 0x1fffffff & (value ^ 0xc761c23c ^ (value >> 19));
  value = 0x1fffffff & (value + 0x165667b1 + (value << 5));
  value = 0x1fffffff & (value + 0xd3a2646c ^ (value << 9));
  value = 0x1fffffff & (value + 0xfd7046c5 + (value << 3));
  value = 0x1fffffff & (value ^ 0xb55a4f09 ^ (value >> 16));
  return value;
}

int _stableTextHash(String text) {
  var hash = 0x811c9dc5;
  for (final unit in text.codeUnits) {
    hash ^= unit;
    hash = 0x1fffffff & (hash * 0x01000193);
  }
  return hash;
}

extension _FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
