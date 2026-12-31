import 'dart:async';

import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../catalog/catalog_detail.dart';
import '../catalog/catalog_query.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/content_classification.dart';
import 'catalog_json.dart';
import 'chinese_text.dart';

extension _DateSeed on DateTime {
  int get dayOfYear => difference(DateTime(year)).inDays + 1;
}

extension _BangumiPage<T> on Future<T> {
  Future<T> recover(T fallback) => onError(
    (_, _) => fallback,
    test: (error) => error is! BangumiRateLimitException,
  );
}

class _HomeFacets {
  final _counts = <String, int>{};
  final _images = <String, List<String>>{};

  void add(String name, String? image, {int? peak}) {
    final count = _counts[name] ?? 0;
    _counts[name] = peak == null ? count + 1 : max(count, peak);
    if (image != null && image.trim().isNotEmpty) {
      (_images[name] ??= []).add(image);
    }
  }

  List<T> build<T>(
    int limit,
    T Function({
      required String name,
      required int count,
      required String? imageUrl,
    })
    item,
  ) {
    final sorted = _counts.entries.toList()
      ..sort((a, b) {
        final diff = b.value.compareTo(a.value);
        return diff != 0 ? diff : a.key.compareTo(b.key);
      });
    final used = <String>{};
    String? pick(String name) {
      final choices = _images[name];
      if (choices == null) return null;
      for (final image in choices) {
        if (used.add(image)) return image;
      }
      return choices.first;
    }

    return [
      for (final entry in sorted.take(limit))
        item(name: entry.key, count: entry.value, imageUrl: pick(entry.key)),
    ];
  }
}

typedef _EpisodePage = ({List<dynamic> data, int total, int limit});

/// Remains an empty read-only list for general search. Localization caches
/// verified misses only, and must be able to distinguish unavailable pages.
final class UnavailableBangumiSearch
    extends UnmodifiableListView<AnimeSubject> {
  UnavailableBangumiSearch() : super(const []);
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

typedef CatalogSampleRequest =
    Future<http.Response> Function(
      Uri uri,
      Map<String, String> headers,
      String? body,
    );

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

  // A lookup and its subsequent mark must belong to the same binding.
  int get credentialVersion => _credentialGeneration;

  Future<bool> hasPersonalCredential() async =>
      await _readAccessCredential() != null;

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
      final response = await _request(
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
      final json = decodeCatalogObject(response);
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
        final rawSubject = row['subject'] as Map<String, dynamic>;
        final id = _exactInteger(rawSubject['id']);
        final watched = _exactInteger(row['ep_status']);
        if (id == null ||
            id == 0 ||
            watched == null ||
            row['subject_id'] != null &&
                _exactInteger(row['subject_id']) != id ||
            row['subject_type'] != null &&
                _exactInteger(row['subject_type']) != 2 ||
            rawSubject['type'] != null &&
                _exactInteger(rawSubject['type']) != 2 ||
            row['type'] != null && _exactInteger(row['type']) != 3) {
          throw const FormatException('Bangumi 在看条目的编号或进度无效');
        }
        final subject = _subjectFromJson(rawSubject);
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
      return decodeCatalogObject(response);
    } on FormatException {
      throw const FormatException('Bangumi 返回的数据不是有效 JSON');
    }
  }

  Future<bool> markEpisodeWatched({
    required int subjectId,
    required int episodeId,
    bool Function()? canContinue,
  }) async {
    if (subjectId <= 0 || episodeId <= 0 || canContinue?.call() == false) {
      return false;
    }
    final generation = _credentialGeneration;
    final credential = await _readAccessCredential();
    if (credential == null) return false;
    final episodeUri = Uri.parse(
      '$_baseUrl/v0/users/-/collections/-/episodes/$episodeId',
    );
    Future<http.Response> mark() => _collectionRequest(
      'PUT',
      episodeUri,
      credential,
      generation,
      type: 2,
      canContinue: canContinue,
    );
    try {
      var result = await mark();
      if (result.statusCode == 400 || result.statusCode == 404) {
        final follow = await _collectionRequest(
          'POST',
          Uri.parse('$_baseUrl/v0/users/-/collections/$subjectId'),
          credential,
          generation,
          type: 3,
          canContinue: canContinue,
        );
        if (follow.statusCode ~/ 100 != 2) return false;
        result = await mark();
      }
      return canContinue?.call() != false && result.statusCode ~/ 100 == 2;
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
    bool Function()? canContinue,
  }) async {
    void checkCredential() {
      if (generation != _credentialGeneration || canContinue?.call() == false) {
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
      final now = _clock();
      final recentFloor = _dateText(now.subtract(_recentWindow));
      final batches = await Future.wait([
        _searchSubjectPages('heat', recentFloor: recentFloor),
        _searchSubjectPages('score'),
        _searchSubjectPages('rank'),
      ]).timeout(const Duration(seconds: 20));

      if (batches.every((items) => items.isEmpty)) return _fallbackFeed;
      List<AnimeSubject> batch(int i) =>
          batches[i].isEmpty ? _fallbackSubjects : batches[i];

      final seed = now.year * 1000 + now.dayOfYear;
      final scores = Map<AnimeSubject, ({int quality, int daily})>.identity();
      List<AnimeSubject> rank(Iterable<AnimeSubject> items) {
        final result = _uniqueSubjects(items);
        for (final subject in result) {
          scores[subject] ??= (
            quality: _homeQualityScore(subject, now),
            daily: _stableDailyScore(subject, seed),
          );
        }
        return result..sort((a, b) {
          final left = scores[a]!;
          final right = scores[b]!;
          final order = right.quality.compareTo(left.quality);
          return order != 0 ? order : left.daily.compareTo(right.daily);
        });
      }

      final recentCandidates = rank(batch(0));
      final index = _uniqueSubjects(batch(2));
      final recommendedCandidates = rank([...batch(1), ...index]);
      final ranked = rank([...recentCandidates, ...recommendedCandidates]);
      final hero = ranked.firstOrNull;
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
      // These are the same first-by-id subjects as hero, recent, recommendations
      // and index. Each facet is a subsequence of this quality ranking.
      final categories = _HomeFacets();
      final tags = _HomeFacets();
      for (final subject in ranked) {
        final image = subject.bannerUrl ?? subject.coverUrl;
        for (final category in subject.categories) {
          categories.add(category.name, image);
        }
        for (final tag in subject.tags) {
          tags.add(tag.name, image, peak: tag.count);
        }
      }
      return AnimeHomeFeed(
        hero: hero,
        recent: recent,
        recommended: recommended,
        index: index,
        categories: categories.build(60, AnimeCategory.new),
        tags: tags.build(90, AnimeTag.new),
      );
    } on BangumiRateLimitException {
      rethrow;
    } catch (_) {
      return _fallbackFeed;
    }
  }

  Future<List<AnimeSubject>> subjectsByCategory(String categoryName) =>
      _subjectsByLabel(categoryName, category: true);

  Future<List<AnimeSubject>> subjectsByTag(String tagName) =>
      _subjectsByLabel(tagName, category: false);

  Future<List<AnimeSubject>> _subjectsByLabel(
    String value, {
    required bool category,
  }) async {
    final name = value.trim();
    if (name.isEmpty) return const [];
    final aliases = _bangumiQueryNames(name);
    final results = await Future.wait([
      for (final field in ['tag', if (category) 'meta_tags'])
        for (final alias in aliases)
          searchSubjects(
            keyword: '',
            sort: 'heat',
            filters: {
              'type': [2],
              field: [alias],
            },
            limit: category ? 48 : 60,
          ),
      searchSubjects(keyword: name, sort: 'match', limit: category ? 24 : 36),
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
      final response = await _request(
        Uri.parse('$_publicCatalogBaseUrl/calendar'),
      ).timeout(const Duration(seconds: 16));
      if (response.statusCode != 200) throw StateError('放送日历暂不可用');
      final decoded = decodeCatalogJson(response);
      if (decoded is! List) throw const FormatException('Invalid calendar');

      final schedule = {
        for (var day = 0; day < 7; day++) day: <AnimeSubject>[],
      };
      for (final rawGroup in decoded.whereType<Map>()) {
        final group = rawGroup.cast<String, dynamic>();
        final weekday = _intValue(catalogObject(group['weekday'])['id']);
        final items = group['items'];
        if (weekday == null || weekday < 1 || weekday > 7 || items is! List) {
          continue;
        }
        final day = weekday % 7;
        for (final raw in items.whereType<Map>()) {
          final item = _subjectFromJson(
            raw.cast<String, dynamic>(),
            calendar: true,
          );
          if (item.id > 0 && item.title.trim().isNotEmpty) {
            schedule[day]!.add(item);
          }
        }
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
    CatalogSampleRequest? sample,
  }) async {
    final latest = query.sort == CatalogSortMode.latest;
    // Bangumi has no language field in search. Country tags are useful index
    // hints, followed by an untagged scan so hints never limit completeness.
    final languageTags = switch (query.region == '全部' ? query.language : '全部') {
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
    final maxScans = sample != null || mode == 'tagged' ? 1 : 4;
    for (var scan = 0; scan < maxScans; scan++) {
      final pageSize = latest ? 100 : _subjectPageSize;
      // Search only accepts heat/rank/score, never a made-up "date" sort.
      // Date ordering comes from the browse endpoint, walking years backwards.
      final genres = query.genre == '全部' || query.genre == '动画'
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
      Future<({List<dynamic> rows, bool hasMore})> fetch(
        (String?, String?) pair,
      ) async {
        final (genre, languageTag) = pair;
        final tags = <String>{
          ?genre,
          ...query.tags,
          if (query.region != '全部') query.region,
          ?languageTag,
        };
        final search = latest
            ? null
            : <String, Object?>{
                'keyword': '',
                'sort': query.sort == CatalogSortMode.topRated
                    ? 'score'
                    : 'heat',
                'filter': {
                  'type': [2],
                  'nsfw': false,
                  if (tags.isNotEmpty) 'tag': tags.toList(),
                  if (query.year != null) 'air_date': query.airDates,
                },
              };
        final response = await _request(
          uri,
          search: search,
          sample: sample,
        ).timeout(const Duration(seconds: 16));
        if (response.statusCode != 200) throw StateError('片库暂不可用');
        final json = decodeCatalogObject(response);
        final data = json['data'];
        if (data is! List) {
          throw const FormatException('Invalid catalogue page');
        }
        final total = _intValue(json['total']);
        final more =
            data.isNotEmpty &&
            (total == null
                ? data.length >= pageSize
                : offset + data.length < total);
        return (rows: data, hasMore: more);
      }

      // Check the first response before widening the request window. A 429
      // must stop retries even when another request in the same window failed.
      final pages = [await fetch(combinations.first)];
      const width = 3;
      for (
        var start = 1;
        sample == null && start < combinations.length;
        start += width
      ) {
        final window = combinations.skip(start).take(width);
        try {
          pages.addAll(await window.map(fetch).wait);
        } on ParallelWaitError<List<Object?>, List<AsyncError?>> catch (group) {
          final errors = group.errors.nonNulls;
          final first = errors.firstWhere(
            (entry) => entry.error is BangumiRateLimitException,
            orElse: () => errors.first,
          );
          Error.throwWithStackTrace(first.error, first.stackTrace);
        }
      }

      for (final entry in pages.expand((page) => page.rows).whereType<Map>()) {
        final raw = entry.cast<String, dynamic>();
        if (raw['nsfw'] == true ||
            raw['adult'] == true ||
            raw['type'] != null && _intValue(raw['type']) != 2) {
          continue;
        }
        final subject = _subjectFromJson(raw);
        if (subject.id <= 0 ||
            subject.title.trim().isEmpty ||
            !query.matches(subject, now: now, matchGenre: false)) {
          continue;
        }
        // Search has already matched the complete tag index. For date-browse,
        // use all raw tags, not the shortened labels shown on poster cards.
        if (latest) {
          final labels = <String>[
            ..._stringList(raw['meta_tags']),
            if (raw['platform'] is String) raw['platform'] as String,
            if (raw['tags'] is List)
              ...(raw['tags'] as List).whereType<Map>().map(
                (tag) => '${tag['name'] ?? ''}',
              ),
          ].map((e) => e.trim().toLowerCase()).toSet();
          if (query.genre != '全部' &&
              query.genre != '动画' &&
              !catalogGenreAliases(
                query.genre,
              ).any((tag) => labels.contains(tag.toLowerCase()))) {
            continue;
          }
          if (query.tags.any((tag) => !labels.contains(tag.toLowerCase())) ||
              (query.region != '全部' &&
                  !labels.contains(query.region.toLowerCase()))) {
            continue;
          }
        }
        // Short cards omit all but the top labels. Keep explicit classification
        // from the exact index match so a saved card stays protected later.
        final restricted =
            query.tags.isNotEmpty &&
            ContentClassification.labels([
              ...query.tags,
              ..._stringList(raw['meta_tags']),
              for (final tag in catalogRows(raw['tags']))
                '${tag['name'] ?? ''}',
            ]);
        result.add(
          restricted ? subject.copyWith(restrictedContent: true) : subject,
        );
      }
      if (pages.any((page) => page.hasMore)) {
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
      for (final sort in const ['heat', 'rank', 'score'])
        _searchSubjectPages(sort, pages: 4).recover(const []),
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
    final uri = Uri.parse(
      '$_baseUrl/v0/search/subjects',
    ).replace(queryParameters: {'limit': '$requestLimit', 'offset': '$offset'});
    final response = await _request(
      uri,
      search: {'keyword': keyword, 'sort': sort, 'filter': filters},
    );
    if (response.statusCode != 200) return UnavailableBangumiSearch();
    final json = decodeCatalogObject(response);
    final data = json['data'];
    if (data is! List) return UnavailableBangumiSearch();
    final items = catalogRows(data)
        .map(_subjectFromJson)
        .where((item) => item.title.trim().isNotEmpty)
        .toList();
    return items.isEmpty && data.isNotEmpty
        ? UnavailableBangumiSearch()
        : items;
  }

  Future<List<AnimeSubject>> _searchSubjectPages(
    String sort, {
    int pages = 3,
    String? recentFloor,
  }) async {
    final filters = <String, Object?>{
      'type': const [2],
      if (recentFloor != null) 'air_date': ['>=$recentFloor'],
    };
    final batches = await Future.wait([
      for (var page = 0; page < pages; page++)
        searchSubjects(
          keyword: '',
          sort: sort,
          filters: filters,
          limit: _subjectPageSize,
          offset: page * _subjectPageSize,
        ).recover(const []),
    ]);
    return _uniqueSubjects(batches.expand((items) => items));
  }

  List<T> _decodeRows<T extends Object>(
    List rows,
    T? Function(Map<String, dynamic>) decode,
  ) => [for (final item in catalogRows(rows)) ?decode(item)];

  Future<AnimeDetailBundle> enrichPublicDetail(AnimeDetailBundle base) async {
    Future<List<dynamic>> extras(String section) async {
      try {
        final uri = Uri.parse(
          '$_publicCatalogBaseUrl/v0/subjects/${base.subject.id}/$section',
        );
        // Public relay requests never carry the user's Bangumi credential.
        final response = await _request(
          uri,
        ).timeout(const Duration(seconds: 8));
        if (response.statusCode != 200) return const [];
        return catalogList(decodeCatalogJson(response));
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
      characters: _decodeRows(parts[0], _characterFromJson),
      staff: _decodeRows(parts[1], _staffFromJson),
      recommendations: _decodeRows(parts[2], _recommendationFromJson),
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
        _allEpisodeRows(subjectId),
        _getList('/v0/subjects/$subjectId/characters'),
        _getList('/v0/subjects/$subjectId/persons'),
        _getList('/v0/subjects/$subjectId/subjects'),
      ]).timeout(const Duration(seconds: 22));

      final subject = _subjectFromJson(results[0] as Map<String, dynamic>);
      if (subject.id != subjectId) {
        throw const FormatException('Unexpected Bangumi subject');
      }
      final episodes = _episodesFromRows(results[1] as List, subject);
      final characters = _decodeRows(results[2] as List, _characterFromJson);
      final staff = _decodeRows(results[3] as List, _staffFromJson);
      final recommendations = _decodeRows(
        results[4] as List,
        _recommendationFromJson,
      );
      final sourceTotal = episodes.fold<int>(
        0,
        (largest, episode) => max(largest, episode.number),
      );
      final totalEpisodes = max(subject.totalEpisodes, sourceTotal);

      return AnimeDetailBundle(
        subject: subject.copyWith(
          totalEpisodes: episodes.isEmpty
              ? subject.totalEpisodes
              : totalEpisodes,
          status: episodes.isEmpty ? subject.status : '全$totalEpisodes集',
        ),
        episodes: episodes.isEmpty ? _fallbackEpisodes(subject) : episodes,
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
  Future<List<AnimeEpisode>> episodesForSubject(
    AnimeSubject subject, {
    bool Function()? canContinue,
  }) async {
    final rows = <dynamic>[];
    while (true) {
      final page = await _episodePage(
        subject.id,
        rows.length,
        canContinue: canContinue,
      );
      if (page == null) throw const FormatException('读取 Bangumi 分集列表失败');
      rows.addAll(page.data);
      if (page.data.isEmpty || rows.length >= page.total) break;
    }
    return _episodesFromRows(rows, subject);
  }

  /// Anonymous, single-page backup for slow catalogue reads. The public
  /// subject page can mix specials with chapters and omits part-local "ep".
  Future<AnimeDetailBundle?> publicChapters(
    AnimeSubject subject, {
    required Future<void> abortTrigger,
  }) async {
    if (!supportsBangumiChapters(subject)) return null;
    final uri = Uri.parse('$_baseUrl/subject/${subject.id}/ep');
    _ensureRequestAllowed(uri);
    final request =
        http.AbortableRequest('GET', uri, abortTrigger: abortTrigger)
          ..followRedirects = false
          ..headers.addAll(_headers);
    final response = _acceptResponse(
      await http.Response.fromStream(await _client.send(request)),
      uri,
    );
    if (response.statusCode != 200) return null;
    final page = decodeCatalogObject(response);
    final rows = page['eps'];
    if (page['id'] != subject.id || page['type'] != 2 || rows is! List) {
      return null;
    }
    final episodes = <AnimeEpisode>[];
    final trailingSpecials = <int>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic> || row['type'] is! int) return null;
      if (row['type'] == 1 &&
          row['status'] == 'Air' &&
          row['sort'] == subject.totalEpisodes &&
          (!row.containsKey('subject_id') || row['subject_id'] == subject.id)) {
        trailingSpecials.add(row['id'] is int ? row['id'] as int : 0);
      }
      if (row['type'] != 0) continue;
      if (row.containsKey('subject_id') && row['subject_id'] != subject.id ||
          row['id'] is! int ||
          row['sort'] is! int ||
          row['ep'] != null && (row['ep'] is! int || row['ep'] <= 0)) {
        return null;
      }
      episodes.add(_episodeFromJson(row, subject));
    }
    episodes.sort((a, b) => a.number.compareTo(b.number));
    for (final (index, episode) in episodes.indexed) {
      if (episode.seasonEpisodeNumber == null) {
        episodes[index] = episode.withSeasonMetadata(local: index + 1);
      }
    }
    if (!verifiedBangumiEpisodes(
      subject,
      episodes,
      trailingSpecialId: trailingSpecials.singleOrNull,
    )) {
      return null;
    }
    return AnimeDetailBundle(
      subject: subject,
      episodes: List.unmodifiable(episodes),
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }

  // Write targets and watched counts must be exact on both native and web.
  // Keep the tolerant parser for unrelated display metadata.
  static int? _exactInteger(Object? raw) {
    final value = switch (raw) {
      num n when n.isFinite && n == n.truncateToDouble() => n.toInt(),
      String s => int.tryParse(s.trim(), radix: 10),
      _ => null,
    };
    return value != null && value >= 0 && value <= 9007199254740991
        ? value
        : null;
  }

  List<AnimeEpisode> _episodesFromRows(
    List<dynamic> rows,
    AnimeSubject subject,
  ) {
    final byId = <int, AnimeEpisode>{};
    final displayOnly = <int, AnimeEpisode>{};
    final byNumber = <int, int>{};
    final ambiguousIds = <int>{};
    final ambiguousNumbers = <int>{};
    for (final row in rows.whereType<Map<String, dynamic>>()) {
      final id = row['id'] == null ? 0 : _exactInteger(row['id']);
      if (id == null) continue;
      // Never round a special to the next regular episode or replace a
      // malformed series number with a part-local number. ep=0 means unknown.
      if (row['subject_id'] != null &&
              _exactInteger(row['subject_id']) != subject.id ||
          row['type'] != null && _exactInteger(row['type']) != 0 ||
          row['sort'] != null && (_exactInteger(row['sort']) ?? 0) == 0 ||
          row['ep'] != null && _exactInteger(row['ep']) == null) {
        ambiguousIds.add(id);
        continue;
      }
      final episode = _episodeFromJson(row, subject);
      if (episode.number <= 0) continue;
      if (id == 0) {
        // The following calendar only needs an airdate. Never invent a target.
        displayOnly.putIfAbsent(episode.number, () => episode);
        continue;
      }
      // Pagination can overlap. Collapse identical references but never let
      // removing one conflict make a second one look unique.
      final previous = byId.putIfAbsent(id, () => episode);
      if (previous.number != episode.number ||
          previous.seasonEpisodeNumber != episode.seasonEpisodeNumber) {
        ambiguousIds.add(id);
      }
      if (byNumber.putIfAbsent(episode.number, () => id) != id) {
        ambiguousNumbers.add(episode.number);
      }
    }
    return [
      for (final episode in byId.values)
        if (!ambiguousIds.contains(episode.id) &&
            !ambiguousNumbers.contains(episode.number))
          episode,
      for (final episode in displayOnly.values)
        if (!byNumber.containsKey(episode.number)) episode,
    ]..sort((a, b) => a.number.compareTo(b.number));
  }

  Future<Map<String, dynamic>> _getObject(String path) async {
    final response = await _getWithOptionalAuth(Uri.parse('$_baseUrl$path'));
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Bangumi request failed with HTTP ${response.statusCode}',
        Uri.parse('$_baseUrl$path'),
      );
    }
    return decodeCatalogObject(response);
  }

  Future<List<dynamic>> _getList(String path) async {
    final response = await _getWithOptionalAuth(Uri.parse('$_baseUrl$path'));
    if (response.statusCode != 200) return const [];
    return catalogList(decodeCatalogJson(response));
  }

  // A partial detail page remains usable. The update tracker above instead
  // needs a complete list and advances by the actual number of returned rows.
  Future<List<dynamic>> _allEpisodeRows(int id) async {
    final first = await _episodePage(id, 0);
    if (first == null) return const [];
    if (first.data.length >= first.total) return first.data;
    final limit = first.limit > 0 ? first.limit : _episodePageSize;
    final pages = await Future.wait([
      for (var offset = limit; offset < first.total; offset += limit)
        _episodePage(id, offset, limit: limit).recover(null),
    ]);
    return [...first.data, for (final page in pages.nonNulls) ...page.data];
  }

  Future<_EpisodePage?> _episodePage(
    int id,
    int offset, {
    int limit = _episodePageSize,
    bool Function()? canContinue,
  }) async {
    final response = await _getWithOptionalAuth(
      Uri.parse('$_baseUrl/v0/episodes').replace(
        queryParameters: {
          'subject_id': '$id',
          'type': '0',
          'limit': '$limit',
          'offset': '$offset',
        },
      ),
      canContinue: canContinue,
    );
    if (response.statusCode != 200) return null;
    final json = decodeCatalogObject(response);
    final data = json['data'];
    if (data is! List) return null;
    return (
      data: data,
      total: _intValue(json['total']) ?? data.length,
      limit: _intValue(json['limit']) ?? limit,
    );
  }

  Future<http.Response> _request(
    Uri uri, {
    Map<String, String> headers = _headers,
    Map<String, Object?>? search,
    CatalogSampleRequest? sample,
  }) async {
    _ensureRequestAllowed(uri);
    final body = search == null ? null : jsonEncode(search);
    // Search and background sampling always use the public headers.
    final pending = sample != null
        ? sample(uri, _headers, body)
        : body == null
        ? _client.get(uri, headers: headers)
        : _client.post(
            uri,
            headers: const {..._headers, 'Content-Type': 'application/json'},
            body: body,
          );
    return _acceptResponse(await pending, uri);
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

  Future<http.Response> _getWithOptionalAuth(
    Uri uri, {
    bool Function()? canContinue,
  }) async {
    void checkActive() {
      if (canContinue?.call() == false) throw const FormatException('已停止自动同步');
    }

    checkActive();
    final credentialGeneration = _credentialGeneration;
    final publicToken = _publicMetadataToken;
    final credential = publicToken == null
        ? await _readAccessCredential()
        : _publicTokenRejected
        ? null
        : BangumiAccessCredential(token: publicToken);
    checkActive();
    if (credential == null || credentialGeneration != _credentialGeneration) {
      return _request(uri);
    }

    final response = await _request(
      uri,
      headers: {..._headers, 'Authorization': 'Bearer ${credential.token}'},
    );
    checkActive();
    if (credentialGeneration != _credentialGeneration) {
      return _request(uri);
    }
    if (response.statusCode == 401) {
      if (publicToken == null) {
        await _rejectUserToken(credential);
      } else {
        _publicTokenRejected = true;
      }
      checkActive();
      return _request(uri);
    }
    if (response.statusCode == 403) {
      return _request(uri);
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

  AnimeSubject _subjectFromJson(
    Map<String, dynamic> json, {
    bool calendar = false,
  }) {
    final images = catalogObject(json['images']);
    final tags = _tagsFromJson(json['tags']);
    final metaTags = _stringList(json['meta_tags']);
    final countryTags = [
      ...metaTags,
      for (final item in catalogRows(json['tags'])) '${item['name'] ?? ''}',
    ];
    final rawPlatform = json['platform']?.toString();
    final platform = _blankToNull(rawPlatform) ?? 'TV';
    final categories = _categoriesFrom(
      metaTags,
      tags,
      calendar ? platform : rawPlatform,
    );
    final rating = catalogObject(json['rating']);
    final title = _bestSubjectTitle(json);
    final originalTitle = json['name']?.toString() ?? title;
    final date = _blankToNull(json[calendar ? 'air_date' : 'date']?.toString());
    final (language, region) = _origin(countryTags, originalTitle);
    final total =
        _intValue(json['total_episodes']) ?? _intValue(json['eps']) ?? 0;
    return AnimeSubject(
      id: _intValue(json['id']) ?? 0,
      restrictedContent: ContentClassification.metadata(json),
      title: title,
      originalTitle: originalTitle,
      summary: _cleanChineseSummary(json['summary']?.toString()),
      coverUrl:
          _normalizeArtworkUrl(images['common']) ??
          _normalizeArtworkUrl(images['large']) ??
          _normalizeArtworkUrl(json['image']),
      bannerUrl: null,
      date: date,
      platform: platform,
      language: language,
      region: region,
      status: calendar
          ? '连载中'
          : total > 0
          ? '全$total集'
          : '未确定',
      categories: categories,
      tags: tags,
      totalEpisodes: total,
      ratingScore: finiteCatalogScore(rating['score']),
      ratingRank: _intValue(
        calendar ? json['rank'] ?? rating['rank'] : rating['rank'],
      ),
      ratingTotal: _intValue(rating['total']),
    );
  }

  AnimeEpisode _episodeFromJson(
    Map<String, dynamic> json,
    AnimeSubject subject,
  ) {
    final ep = _exactInteger(json['ep']);
    final sort = _exactInteger(json['sort']);
    // Bangumi uses `sort` as the series-wide number and `ep` as the
    // number within a part. Keep the stable source number for playback and
    // expose the part number only as display metadata.
    final number = sort ?? ep ?? 0;
    final episodeId = _exactInteger(json['id']) ?? 0;
    final title = _bestChineseTitle(json['name_cn']);
    final stableKey = episodeId > 0
        ? 'bangumi:${subject.id}:episode:$episodeId'
        : null;
    return AnimeEpisode(
      id: episodeId,
      subjectId: subject.id,
      number: number,
      title: title.startsWith('第') ? '' : title,
      airdate: _blankToNull(json['airdate']?.toString()),
      duration:
          _blankToNull(json['duration']?.toString()) ??
          _formatSeconds(_intValue(json['duration_seconds']) ?? 0),
      description: _cleanChineseSummary(json['desc']?.toString(), fallback: ''),
      thumbnailUrl: subject.coverUrl,
      stableKey: stableKey,
      seasonEpisodeNumber: sort != null && ep != null && ep > 0 ? ep : null,
    );
  }

  AnimeCharacter _characterFromJson(Map<String, dynamic> json) {
    final cv = catalogRows(json['actors'])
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
      restrictedContent: ContentClassification.metadata(json),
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
      if (names.length >= 4) break;
    }
    if (names.isEmpty) names.add('动画');
    return names.take(4).map((name) => AnimeCategory(name: name)).toList();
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

  List<String> _stringList(Object? value) {
    if (value is List) return value.map((item) => item.toString()).toList();
    if (value is String && value.isNotEmpty) return [value];
    return const [];
  }

  String? _imageFrom(Object? images) {
    final map = catalogObject(images);
    return _normalizeArtworkUrl(map['large']) ??
        _normalizeArtworkUrl(map['medium']) ??
        _normalizeArtworkUrl(map['grid']) ??
        _normalizeArtworkUrl(map['small']);
  }

  String? _normalizeArtworkUrl(Object? raw) {
    final value = _blankToNull(raw?.toString());
    if (value == null) return null;
    final uri = Uri.tryParse(value);
    if (uri == null || uri.scheme != 'http') return value;
    if (uri.host.toLowerCase() != 'lain.bgm.tv' &&
        uri.host.toLowerCase() != 'api.bgm.tv') {
      return value;
    }
    return uri.replace(scheme: 'https').toString();
  }

  String _bestTitle(Object? cn, Object? original) {
    final cnText = cn?.toString().trim() ?? '';
    if (cnText.isNotEmpty) return cnText;
    return original?.toString().trim() ?? '';
  }

  String _bestSubjectTitle(Map<String, dynamic> json) {
    final infobox = json['infobox'];
    if (infobox is! List || infobox.isEmpty) {
      return _bestTitle(json['name_cn'], json['name']);
    }
    final candidates = <({int score, String value})>[];

    void addCandidate(Object? rawValue, int score) {
      final value = verifiedChineseText(rawValue?.toString(), title: true);
      if (value == null) return;
      candidates.add((score: score, value: value));
    }

    addCandidate(json['name_cn'], 1000);
    for (final item in catalogRows(infobox)) {
      final key = item['key']?.toString().trim() ?? '';
      if (!_isChineseTitleInfoboxKey(key)) continue;
      final baseScore = _chineseTitleKeyScore(key);
      final value = item['value'];
      for (final alias in value is List ? value : [value]) {
        if (alias is Map) {
          final aliasKey =
              alias['k']?.toString().trim() ??
              alias['key']?.toString().trim() ??
              '';
          addCandidate(
            alias['v'] ?? alias['value'] ?? alias['name'],
            baseScore + _chineseTitleKeyScore(aliasKey),
          );
        } else {
          addCandidate(alias, baseScore);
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
    return _bestTitle(json['name_cn'], json['name']);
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

  String _cleanChineseSummary(String? value, {String fallback = '暂无中文简介。'}) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return fallback;
    return _extractChineseSummary(text) ?? fallback;
  }

  static final _markerStart = RegExp(r'[\[【（(]');
  static final _chineseMarker = RegExp(
    r'[\[【（(]\s*(?:中文简介|中文介绍|中文剧情简介)\s*[\]】）)]',
    caseSensitive: false,
  );
  static final _originalMarker = RegExp(
    r'[\[【（(]\s*(?:简介原文|原文简介|原文)\s*[\]】）)]',
    caseSensitive: false,
  );

  static final _sentences = RegExp(r'[。！？!?]+');
  static final _han = RegExp(r'[\u3400-\u9fff]');
  static final _spaces = RegExp(r'\s+');

  String? _extractChineseSummary(String value) {
    final normalized = value.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (!normalized.contains(_markerStart)) {
      return _bestChineseSummaryBlock(normalized);
    }
    final chineseMatch = _chineseMarker.firstMatch(normalized);
    if (chineseMatch != null) {
      var localized = normalized.substring(chineseMatch.end);
      final followingOriginal = _originalMarker.firstMatch(localized);
      if (followingOriginal != null) {
        localized = localized.substring(0, followingOriginal.start);
      }
      final selected = _bestChineseSummaryBlock(localized);
      if (selected != null) return selected;
    }

    final originalMatch = _originalMarker.firstMatch(normalized);
    if (originalMatch != null) {
      final selected = _bestChineseSummaryBlock(
        normalized.substring(0, originalMatch.start),
      );
      if (selected != null) return selected;
    }
    return _bestChineseSummaryBlock(normalized);
  }

  String? _bestChineseSummaryBlock(String value) {
    String compact(String text) => text.replaceAll(_spaces, ' ').trim();
    String? single() {
      final text = compact(value);
      return isLikelyChineseText(text) ? text : null;
    }

    final first = _sentences.firstMatch(value);
    if ((first == null || first.end == value.length) && !value.contains('\n')) {
      return single();
    }
    final candidates = <String>[];

    void addGroup(List<String> blocks) {
      if (blocks.isEmpty) return;
      final text = blocks.join(' ');
      if (blocks.length == 1 || isLikelyChineseText(text)) candidates.add(text);
    }

    void collect(Iterable<String> rawBlocks) {
      var group = <String>[];
      for (final rawBlock in rawBlocks) {
        final block = compact(rawBlock);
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
    for (final match in _sentences.allMatches(value)) {
      sentences.add(value.substring(sentenceStart, match.end));
      sentenceStart = match.end;
    }
    if (sentenceStart < value.length) {
      sentences.add(value.substring(sentenceStart));
    }
    if (sentences.length > 1) collect(sentences);
    if (candidates.isEmpty) return single();
    if (candidates.length == 1) return candidates.first;
    final ranked = [
      for (final text in candidates)
        (text: text, count: _han.allMatches(text).length),
    ];
    ranked.sort((a, b) {
      final order = b.count.compareTo(a.count);
      return order != 0 ? order : b.text.length.compareTo(a.text.length);
    });
    return ranked.first.text;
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

  (String, String) _origin(List<String> tags, String originalTitle) {
    final text = tags.join('/').toLowerCase();
    if (const [
      '国产',
      '国创',
      '国漫',
      '中国',
      '台湾',
      '香港',
      'chinese',
    ].any(text.contains)) {
      return ('国语', '中国');
    }
    if (const ['美国', '英国', '英语', 'english'].any(text.contains)) {
      return ('英语', '欧美');
    }
    if (const ['韩国', 'korean'].any(text.contains)) return ('韩语', '韩国');
    if (const ['法国', 'french'].any(text.contains)) return ('法语', '法国');
    if (const ['德国', 'german'].any(text.contains)) return ('德语', '德国');
    if (const ['日本', 'japanese'].any(text.contains) ||
        RegExp(r'[ぁ-ゟ゠-ヿ]').hasMatch(originalTitle)) {
      return ('日语', '日本');
    }
    return ('未知', '未知');
  }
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
