import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/content_classification.dart';
import 'catalog_json.dart';

class ExternalServiceRepository {
  ExternalServiceRepository({
    http.Client? client,
    Future<String?> Function()? tmdbAccessTokenProvider,
    Future<void> Function(String rejectedToken)? onTmdbAccessTokenRejected,
  }) : _client =
           client ??
           createNetworkHttpClient(
             NetworkRequestPolicy.forService(NetworkServiceKind.metadataApi),
           ),
       _tmdbAccessTokenProvider = tmdbAccessTokenProvider,
       _onTmdbAccessTokenRejected = onTmdbAccessTokenRejected;

  final http.Client _client;
  final Future<String?> Function()? _tmdbAccessTokenProvider;
  final Future<void> Function(String rejectedToken)? _onTmdbAccessTokenRejected;
  final Set<String> _rejectedTmdbAccessTokens = <String>{};
  bool _suppressTmdbAccessToken = false;
  int _tmdbAccessTokenGeneration = 0;
  DateTime? _tmdbRateLimitedUntil;
  static const _tmdbBase = 'https://api.themoviedb.org/3';
  static const _tmdbImageBase = 'https://image.tmdb.org/t/p';
  static const _tmdbDefaultRateLimitCooldown = Duration(seconds: 15);
  static const _tmdbMaxRateLimitCooldown = Duration(minutes: 1);

  void resetTmdbAccessTokenState() {
    _tmdbAccessTokenGeneration++;
    _suppressTmdbAccessToken = false;
    _rejectedTmdbAccessTokens.clear();
    _tmdbRateLimitedUntil = null;
  }

  Future<AnimeDetailBundle?> tmdbDetail(AnimeSubject subject) async {
    final identity = _tmdbIdentity(subject);
    if (identity == null) return null;
    final response = await _tmdbGet(
      Uri.parse('$_tmdbBase/${identity.$1}/${identity.$2}').replace(
        queryParameters: const {
          'language': 'zh-CN',
          'append_to_response': 'credits,recommendations',
        },
      ),
    );
    if (response == null || response.statusCode != 200) return null;
    final json = _decodeJsonMap(response);
    if (json.isEmpty) return null;
    final detailedSubject = _subjectFromTmdb(json, identity.$1);
    if (detailedSubject.id != identity.$2 ||
        detailedSubject.title.trim().isEmpty) {
      return null;
    }
    final credits = catalogObject(json['credits']);
    final recommendations = catalogObject(json['recommendations']);
    return AnimeDetailBundle(
      subject: detailedSubject,
      // TMDB season totals describe the title but do not identify playable rows.
      episodes: const [],
      characters: _tmdbCharacters(credits),
      staff: _tmdbStaff(credits),
      recommendations: catalogRows(recommendations['results'])
          .map((row) => _subjectFromTmdb(row, identity.$1))
          .where(
            (item) =>
                item.id > 0 &&
                item.source != detailedSubject.source &&
                item.title.trim().isNotEmpty,
          )
          .take(12)
          .map(
            (item) => AnimeRecommendation(
              subject: item,
              relation: identity.$1 == 'tv' ? '相关剧集' : '相关电影',
            ),
          )
          .toList(growable: false),
    );
  }

  Future<http.Response?> _tmdbGet(Uri uri) async {
    if (_tmdbRequestIsCoolingDown()) return null;
    final generation = _tmdbAccessTokenGeneration;
    final token = await _readTmdbAccessToken();
    if (token == null || generation != _tmdbAccessTokenGeneration) return null;
    try {
      final response = await _client
          .get(uri, headers: _tmdbHeaders(token))
          .timeout(const Duration(seconds: 8));
      if (generation != _tmdbAccessTokenGeneration) return null;
      _acceptTmdbRateLimit(response);
      if (response.statusCode == 403) {
        _startTmdbCooldown(_tmdbDefaultRateLimitCooldown);
      }
      if (response.statusCode == 401) {
        await _rejectTmdbAccessToken(token, generation);
      }
      return response;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _readTmdbAccessToken() async {
    if (_suppressTmdbAccessToken) return null;
    try {
      final token = (await _tmdbAccessTokenProvider?.call())?.trim() ?? '';
      if (token.length < 32 ||
          token.length > 2048 ||
          RegExp(r'[\r\n\s]').hasMatch(token)) {
        return null;
      }
      return token;
    } catch (_) {
      return null;
    }
  }

  Future<void> _rejectTmdbAccessToken(String token, int generation) async {
    if (generation != _tmdbAccessTokenGeneration ||
        _rejectedTmdbAccessTokens.contains(token)) {
      return;
    }
    String currentToken;
    try {
      currentToken = (await _tmdbAccessTokenProvider?.call())?.trim() ?? '';
    } catch (_) {
      return;
    }
    if (generation != _tmdbAccessTokenGeneration || currentToken != token) {
      return;
    }
    if (!_rejectedTmdbAccessTokens.add(token)) return;
    _suppressTmdbAccessToken = true;
    _tmdbAccessTokenGeneration++;
    try {
      await _onTmdbAccessTokenRejected?.call(token);
    } catch (_) {
      // Persisting the rejected state must not make metadata calls fail.
    }
  }

  Map<String, String> _tmdbHeaders(String token) => {
    'Accept': 'application/json',
    'Authorization': 'Bearer $token',
  };

  void _acceptTmdbRateLimit(http.Response response) {
    if (response.statusCode != 429) return;
    final retryAfter = int.tryParse(
      response.headers['retry-after']?.trim() ?? '',
    );
    final seconds = retryAfter == null
        ? _tmdbDefaultRateLimitCooldown.inSeconds
        : retryAfter.clamp(1, _tmdbMaxRateLimitCooldown.inSeconds).toInt();
    _startTmdbCooldown(Duration(seconds: seconds));
  }

  void _startTmdbCooldown(Duration duration) {
    final candidate = DateTime.now().toUtc().add(duration);
    final current = _tmdbRateLimitedUntil;
    if (current == null || candidate.isAfter(current)) {
      _tmdbRateLimitedUntil = candidate;
    }
  }

  bool _tmdbRequestIsCoolingDown() {
    final until = _tmdbRateLimitedUntil;
    if (until == null) return false;
    if (until.isAfter(DateTime.now().toUtc())) return true;
    _tmdbRateLimitedUntil = null;
    return false;
  }

  Map<String, dynamic> _decodeJsonMap(http.Response response) {
    try {
      return decodeCatalogObject(response);
    } catch (_) {
      return const {};
    }
  }

  (String, int)? _tmdbIdentity(AnimeSubject subject) {
    final parts = subject.source.split(':');
    // Unified-backend subjects carry "tmdb:tv"/"tmdb:movie" with the numeric
    // TMDB id stored in subject.id.
    if (parts.length == 2 && parts.first == 'tmdb') {
      final type = switch (parts[1]) {
        'movie' => 'movie',
        'tv' || 'series' => 'tv',
        _ => null,
      };
      if (type == null || subject.id <= 0) return null;
      return (type, subject.id);
    }
    if (parts.length != 3 || parts.first != 'tmdb') return null;
    final type = switch (parts[1]) {
      'movie' => 'movie',
      'series' => 'tv',
      _ => null,
    };
    final id = int.tryParse(parts[2]);
    if (type == null || id == null || id <= 0) return null;
    return (type, id);
  }

  AnimeSubject _subjectFromTmdb(Map<String, dynamic> json, String type) {
    final isSeries = type == 'tv';
    final id = _intValue(json['id']) ?? 0;
    final title = _bestText(
      isSeries ? json['name'] : json['title'],
      isSeries ? json['original_name'] : json['original_title'],
      '',
    );
    final originalTitle = _bestText(
      isSeries ? json['original_name'] : json['original_title'],
      title,
      '',
    );
    final totalEpisodes = isSeries
        ? _intValue(json['number_of_episodes']) ?? 0
        : 1;
    final categories = _tmdbCategories(json);
    final region = _tmdbRegion(json);
    final companies = catalogList(json['production_companies']);
    return AnimeSubject(
      id: id,
      restrictedContent: ContentClassification.metadata(json),
      title: title,
      originalTitle: originalTitle,
      summary: _cleanText(json['overview']?.toString()),
      coverUrl: _tmdbImageUrl(json['poster_path'], 'w500'),
      bannerUrl: _tmdbImageUrl(json['backdrop_path'], 'w1280'),
      date: _dateOnly(
        (isSeries ? json['first_air_date'] : json['release_date'])?.toString(),
      ),
      platform: isSeries ? 'Series' : 'Movie',
      language: _tmdbLanguageName(json['original_language']?.toString()),
      region: region,
      status: _tmdbStatus(json['status']?.toString(), isSeries, totalEpisodes),
      categories: categories,
      tags: [
        const AnimeTag(name: 'TMDB'),
        ...companies
            .whereType<Map>()
            .map((item) => item['name']?.toString().trim() ?? '')
            .where((name) => name.isNotEmpty)
            .take(5)
            .map((name) => AnimeTag(name: name)),
      ],
      totalEpisodes: totalEpisodes,
      ratingScore: finiteCatalogScore(json['vote_average']),
      ratingTotal: _intValue(json['vote_count']),
      source: 'tmdb:${isSeries ? 'series' : 'movie'}:$id',
    );
  }

  List<AnimeCategory> _tmdbCategories(Map<String, dynamic> json) {
    final genres = json['genres'];
    // The detail API supplies localized names. Discovery uses numeric IDs
    // and spells genre 99 differently from the compact UI label.
    final names = genres is List
        ? catalogRows(
            genres,
          ).map((item) => item['name']?.toString().trim() ?? '')
        : catalogList(json['genre_ids'])
              .map(_intValue)
              .nonNulls
              .where((id) => id > 0)
              .map((id) => id == 99 ? '纪录片' : tmdbGenreLabel('$id'));
    return names
        .where((name) => name.isNotEmpty)
        .take(6)
        .map((name) => AnimeCategory(name: name))
        .toList(growable: false);
  }

  String _tmdbRegion(Map<String, dynamic> json) {
    String names(Iterable<String> values) =>
        values.where((name) => name.isNotEmpty).take(3).join('/');
    final countries = names(
      catalogRows(json['production_countries']).map(
        (item) => _tmdbCountryName(
          item['iso_3166_1']?.toString(),
          item['name']?.toString(),
        ),
      ),
    );
    if (countries.isNotEmpty) return countries;
    final origins = names(
      catalogList(
        json['origin_country'],
      ).map((item) => _tmdbCountryName(item?.toString(), null)),
    );
    return origins.isEmpty ? 'TMDB' : origins;
  }

  List<AnimeCharacter> _tmdbCharacters(Map<String, dynamic> credits) {
    return catalogRows(credits['cast'])
        .map((item) {
          final actor = item['name']?.toString().trim() ?? '';
          final character = item['character']?.toString().trim() ?? '';
          final creditId = item['credit_id']?.toString() ?? '';
          return AnimeCharacter(
            id:
                _intValue(item['cast_id']) ??
                _intValue(item['id']) ??
                _stableInt('tmdb-cast:$creditId:$actor:$character'),
            name: character.isEmpty ? actor : character,
            relation: '角色',
            cv: actor,
            summary: '',
            imageUrl: _tmdbImageUrl(item['profile_path'], 'w500'),
          );
        })
        .where((item) => item.name.isNotEmpty)
        .take(24)
        .toList(growable: false);
  }

  List<AnimeStaff> _tmdbStaff(Map<String, dynamic> credits) {
    final items = catalogRows(credits['crew']).toList(growable: false)
      ..sort(
        (a, b) => _tmdbCrewPriority(
          a['department']?.toString(),
        ).compareTo(_tmdbCrewPriority(b['department']?.toString())),
      );
    final seen = <String>{};
    final result = <AnimeStaff>[];
    for (final item in items) {
      final name = item['name']?.toString().trim() ?? '';
      final job = item['job']?.toString().trim() ?? '';
      if (name.isEmpty || !seen.add('$name\u0000$job')) continue;
      result.add(
        AnimeStaff(
          id: _intValue(item['id']) ?? _stableInt('$name:$job'),
          name: name,
          role: _tmdbCrewRole(job, item['department']?.toString()),
          career: item['department']?.toString() ?? '',
          imageUrl: _tmdbImageUrl(item['profile_path'], 'w500'),
        ),
      );
      if (result.length >= 24) break;
    }
    return result;
  }

  String _tmdbStatus(String? status, bool isSeries, int totalEpisodes) {
    final translated = switch (status?.trim()) {
      'Returning Series' => '连载中',
      'In Production' => '制作中',
      'Planned' => '已计划',
      'Pilot' => '试播',
      'Ended' => '已完结',
      'Canceled' => '已取消',
      'Released' => '已上映',
      'Post Production' => '后期制作',
      'Rumored' => '传闻',
      _ => status?.trim() ?? '',
    };
    if (isSeries && totalEpisodes > 0) {
      return translated.isEmpty
          ? '全$totalEpisodes集'
          : '$translated · 全$totalEpisodes集';
    }
    return translated.isEmpty ? (isSeries ? '剧集' : '电影') : translated;
  }

  String _tmdbCrewRole(String job, String? department) {
    return switch (job) {
      'Director' => '导演',
      'Writer' || 'Screenplay' => '编剧',
      'Producer' => '制片人',
      'Executive Producer' => '执行制片人',
      'Director of Photography' => '摄影指导',
      'Original Music Composer' => '作曲',
      'Editor' => '剪辑',
      'Casting' => '选角',
      _ => job.isNotEmpty ? job : department?.trim() ?? '制作人员',
    };
  }

  int _tmdbCrewPriority(String? department) {
    return switch (department?.trim()) {
      'Directing' => 0,
      'Writing' => 1,
      'Production' => 2,
      'Camera' => 3,
      'Sound' => 4,
      'Editing' => 5,
      _ => 10,
    };
  }

  String _tmdbLanguageName(String? code) {
    return switch (code?.toLowerCase()) {
      'zh' => '中文',
      'ja' => '日语',
      'ko' => '韩语',
      'en' => '英语',
      'fr' => '法语',
      'de' => '德语',
      'es' => '西班牙语',
      'it' => '意大利语',
      'ru' => '俄语',
      null || '' => '未知',
      final code => code,
    };
  }

  String _tmdbCountryName(String? code, String? fallback) {
    final normalized = code?.toUpperCase().trim() ?? '';
    return switch (normalized) {
      'CN' => '中国大陆',
      'HK' => '中国香港',
      'TW' => '中国台湾',
      'JP' => '日本',
      'KR' => '韩国',
      'US' => '美国',
      'GB' => '英国',
      'FR' => '法国',
      'DE' => '德国',
      'IN' => '印度',
      _ => fallback?.trim().isNotEmpty == true ? fallback!.trim() : normalized,
    };
  }

  String? _tmdbImageUrl(Object? path, String size) {
    final value = path?.toString().trim() ?? '';
    if (value.isEmpty || !value.startsWith('/')) return null;
    return '$_tmdbImageBase/$size$value';
  }

  String _bestText(Object? first, Object? second, Object? third) {
    for (final item in [first, second, third]) {
      final text = item?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  String _cleanText(String? value) {
    final text = value?.trim();
    if (text == null || text.isEmpty) return '暂无简介。';
    return text
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  String? _dateOnly(String? value) {
    final text = value?.trim() ?? '';
    if (text.length >= 10) return text.substring(0, 10);
    final year = RegExp(r'(19|20)\d{2}').firstMatch(text)?.group(0);
    return year;
  }

  int _stableInt(String value) {
    final bytes = sha256.convert(utf8.encode(value)).bytes;
    final result =
        (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3];
    return result & 0x7fffffff;
  }

  int? _intValue(Object? value) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '');
  }
}
