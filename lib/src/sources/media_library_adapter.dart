import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_playback_cancellation.dart';

final mediaLibraryAdapterProvider = Provider<MediaLibraryAdapter?>(
  (ref) => kIsWeb ? null : MediaLibraryAdapter(),
);

enum MediaLibraryKind {
  emby('Emby'),
  jellyfin('Jellyfin'),
  alist('OpenList / AList 网盘'),
  webdav('WebDAV');

  const MediaLibraryKind(this.label);
  final String label;
}

final class MediaLibraryConfig {
  MediaLibraryConfig._({
    required this.id,
    required String name,
    required this.kind,
    required String endpoint,
    required String username,
    required String secret,
    String userId = '',
  }) : name = name.trim(),
       endpoint = _libraryEndpoint(endpoint),
       _username = username.trim(),
       _secret = kind == MediaLibraryKind.webdav ? secret : secret.trim(),
       userId = userId.trim() {
    if (this.name.isEmpty) throw const FormatException('请输入媒体库名称');
    if (kind == MediaLibraryKind.webdav) {
      final hasUser = _username.isNotEmpty;
      final hasSecret = _secret.isNotEmpty;
      if (_username.contains(':') || (hasUser != hasSecret)) {
        throw const FormatException('请输入有效的 WebDAV 用户名和密码，或留空以匿名访问');
      }
    } else if (kind == MediaLibraryKind.alist) {
      if (_username.contains(':') || _secret.contains('\n')) {
        throw const FormatException('请输入有效的 OpenList / AList 凭据');
      }
    } else if (!RegExp(r'^[A-Za-z0-9._~-]+$').hasMatch(_secret)) {
      throw const FormatException('请输入有效的 API 密钥或访问令牌');
    }
  }

  final String id;
  final String name;
  final MediaLibraryKind kind;
  final Uri endpoint;
  final String _username;
  final String _secret;
  final String userId;

  bool get usesPasswordAuth => _username.isNotEmpty;

  String get _itemsPath => userId.isEmpty ? 'Items' : 'Users/$userId/Items';

  factory MediaLibraryConfig._fromRecord(Map<String, dynamic> record) =>
      MediaLibraryConfig._(
        id: record['id'] as String,
        name: record['name'] as String,
        kind: MediaLibraryKind.values.byName(record['kind'] as String),
        endpoint: record['endpoint'] as String,
        username: (record['username'] as String?) ?? '',
        secret: (record['secret'] as String?) ?? '',
        userId: (record['userId'] as String?) ?? '',
      );

  Map<String, String> _toRecord() => {
    'id': id,
    'name': name,
    'kind': kind.name,
    'endpoint': endpoint.toString(),
    'username': _username,
    'secret': _secret,
    if (userId.isNotEmpty) 'userId': userId,
  };

  Map<String, String> _requestHeaders() => switch (kind) {
    MediaLibraryKind.emby => {'X-Emby-Token': _secret},
    MediaLibraryKind.jellyfin => {
      'Authorization':
          'MediaBrowser Token="$_secret", Client="Zeluna", '
          'Device="Zeluna", DeviceId="$id", Version="1"',
    },
    MediaLibraryKind.alist =>
      _username.isEmpty && _secret.isNotEmpty
          ? {'Authorization': _secret}
          : const {},
    MediaLibraryKind.webdav =>
      _username.isEmpty && _secret.isEmpty
          ? const {}
          : {
              'Authorization':
                  'Basic ${base64Encode(utf8.encode('$_username:$_secret'))}',
            },
  };
}

/// A trust marker that public inventory/rule parsers cannot construct. Never
/// carry credentials on a generic [PlaybackLine] (e.g. into offline storage).
final class MediaLibraryPlaybackLine extends PlaybackLine {
  MediaLibraryPlaybackLine._({
    required MediaLibraryConfig library,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required Uri target,
    required super.format,
  }) : _libraryId = library.id,
       super(
         id: stablePlaybackLineKey(
           providerId: _provider(library),
           episodeKey: episode.identityKey(subjectKey: subject.identityKey),
           uri: target.toString(),
         ),
         episodeId: episode.id,
         providerId: _provider(library),
         providerName: library.name,
         title: subject.title,
         quality: '原画',

         url: target.toString(),
         queryLocation: 'client',
         available: true,
       );

  final String _libraryId;

  @override
  bool get acceptsPublicProbe => false;

  static String _provider(MediaLibraryConfig library) =>
      'private-library:${library.kind.name}:${library.id}';
}

/// Device-local configuration and on-demand discovery. Only the platform
/// secure store persists data; the DAV file index lives in memory.
final class MediaLibraryAdapter {
  MediaLibraryAdapter({
    FlutterSecureStorage? storage,
    http.Client Function()? createClient,
    DateTime Function()? now,
  }) : _storage = storage ?? _defaultStorage,
       _createClient = createClient,
       _now = now ?? DateTime.now;

  static const _defaultStorage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
    ),
    mOptions: MacOsOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
    ),
  );
  static const _storageKey = 'zeluna.private-media-libraries.v1';
  static const _storageTimeout = Duration(seconds: 2);
  static const _indexTtl = Duration(minutes: 10);
  static final _random = Random.secure();

  static String _randomId(int bytes) => List.generate(
    bytes,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  final FlutterSecureStorage _storage;
  final http.Client Function()? _createClient;
  final DateTime Function() _now;
  List<MediaLibraryConfig>? _configured;
  Future<List<MediaLibraryConfig>?>? _loading;
  bool _writing = false;
  final _davIndexes = <String, _DavIndex>{};
  final _alistTokens = <String, ({String token, DateTime expires})>{};

  // Only a completed, empty read rules out a preferred private match.
  bool get mayHaveLibraries => _writing || (_configured?.isNotEmpty ?? true);

  /// Null means the secure store could not be read, not an empty library list.
  Future<List<MediaLibraryConfig>?> libraries() {
    if (_configured case final configured?) return Future.value(configured);
    return _loading ??= _read().whenComplete(() => _loading = null);
  }

  Future<List<MediaLibraryConfig>?> _read() async {
    try {
      final raw = await _storage
          .read(key: _storageKey)
          .timeout(_storageTimeout);
      return _configured = List.unmodifiable([
        if (raw != null)
          for (final record in jsonDecode(raw) as List)
            MediaLibraryConfig._fromRecord(record as Map<String, dynamic>),
      ]);
    } catch (_) {
      // No fallback to Hive, and never overwrite unreadable credentials.
      return null;
    }
  }

  Future<bool> saveLibrary({
    String? replaceId,
    required String name,
    required MediaLibraryKind kind,
    required String endpoint,
    String username = '',
    required String secret,
    String userId = '',
  }) {
    final entry = MediaLibraryConfig._(
      // An edit invalidates previous lines, including same-origin path edits.
      id: _randomId(16),
      name: name,
      kind: kind,
      endpoint: endpoint,
      username: username,
      secret: secret,
      userId: userId,
    );
    return _update(replaceId, entry);
  }

  /// Authenticates an Emby / Jellyfin user with username + password and returns
  /// the server-issued access token and user ID without storing the password.
  Future<({String token, String userId})> authenticateApiUser({
    required MediaLibraryKind kind,
    required String endpoint,
    required String username,
    required String password,
  }) async {
    if (kind == MediaLibraryKind.webdav) {
      throw const FormatException('WebDAV 不支持账号密码令牌登录');
    }
    final cleanUser = username.trim();
    if (cleanUser.isEmpty) throw const FormatException('请输入用户名');
    final uri = _libraryEndpoint(endpoint);
    if (kind == MediaLibraryKind.alist) {
      return _withOriginClient(uri, (client) async {
        final token = await _authenticateAlistWithClient(
          client,
          uri,
          cleanUser,
          password,
        );
        return (token: token, userId: '');
      });
    }
    final deviceId = _randomId(8);
    final authHeader =
        'MediaBrowser Client="Zeluna", Device="Zeluna", '
        'DeviceId="$deviceId", Version="1"';
    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      if (kind == MediaLibraryKind.emby)
        'X-Emby-Authorization': authHeader
      else
        'Authorization': authHeader,
    };
    return _withOriginClient(uri, (client) async {
      final response = await client.post(
        uri.resolve('Users/AuthenticateByName'),
        headers: headers,
        body: jsonEncode({'Username': cleanUser, 'Pw': password}),
      );
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const FormatException('用户名或密码不正确');
      }
      if (response.statusCode == 404) {
        throw const FormatException('未找到登录接口，请检查服务器地址（Emby 可尝试添加 /emby）');
      }
      if (response.statusCode != 200) {
        throw FormatException('登录失败：HTTP ${response.statusCode}');
      }
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (data is! Map<String, dynamic>) {
        throw const FormatException('服务器返回格式异常');
      }
      final token = (data['AccessToken'] as String?)?.trim() ?? '';
      final user = data['User'];
      final userId = user is Map ? (user['Id']?.toString().trim() ?? '') : '';
      if (token.isEmpty) {
        throw const FormatException('服务器未返回访问令牌');
      }
      return (token: token, userId: userId);
    });
  }

  /// Tests connectivity and credentials before saving a library configuration.
  Future<String> testConnection({
    required MediaLibraryKind kind,
    required String endpoint,
    String username = '',
    required String secret,
    bool usePasswordAuth = false,
    String userId = '',
  }) async {
    final uri = _libraryEndpoint(endpoint);
    try {
      final api =
          kind == MediaLibraryKind.emby || kind == MediaLibraryKind.jellyfin;
      if (api && usePasswordAuth) {
        await authenticateApiUser(
          kind: kind,
          endpoint: endpoint,
          username: username,
          password: secret,
        );
        return '${kind.label} 登录验证成功';
      }
      final preview = MediaLibraryConfig._(
        id: 'probe',
        name: 'probe',
        kind: kind,
        endpoint: endpoint,
        username: api ? '' : username,
        secret: secret,
        userId: userId,
      );
      final watch = Stopwatch()..start();
      return await _withOriginClient(uri, (client) async {
        final response = switch (kind) {
          MediaLibraryKind.webdav => await _propfind(
            client,
            preview,
            uri,
            depth: 0,
          ),
          MediaLibraryKind.alist => await _probeAlist(client, preview),
          _ => await client.get(
            uri
                .resolve(preview._itemsPath)
                .replace(
                  queryParameters: const {'Limit': '1', 'Recursive': 'false'},
                ),
            headers: preview._requestHeaders(),
          ),
        };
        final code = response.statusCode;
        if (code == 200 || (kind == MediaLibraryKind.webdav && code == 207)) {
          if (kind == MediaLibraryKind.alist) {
            _alistDecode(response);
            return '${kind.label} 连接成功 (${watch.elapsedMilliseconds} ms)';
          }
          return '${kind.label} 连接成功';
        }
        throw FormatException(switch ((kind, code)) {
          (MediaLibraryKind.webdav, 401 || 403) => 'WebDAV 认证失败，请检查用户名和密码',
          (MediaLibraryKind.webdav, 404) => 'WebDAV 目录不存在，请检查路径',
          (MediaLibraryKind.webdav, 405) => '该地址不支持 WebDAV，Alist 请使用 /dav 路径',
          (MediaLibraryKind.webdav, _) => 'WebDAV 请求失败：HTTP $code',
          (MediaLibraryKind.alist, 401 || 403) =>
            'OpenList / AList 凭据无效或没有访问权限',
          (MediaLibraryKind.alist, _) => 'OpenList / AList 返回 HTTP $code',
          (_, 401 || 403) => 'API 密钥无效或没有访问权限',
          (_, 404) => '未找到媒体库接口，请检查地址（Emby 可尝试添加 /emby）',
          _ => '服务器返回 HTTP $code',
        });
      });
    } on FormatException {
      rethrow;
    } on TimeoutException {
      throw const FormatException('连接超时，请检查服务器地址与网络');
    } on NetworkSecurityException catch (error) {
      throw FormatException(error.message);
    } catch (error) {
      final text = error.toString();
      if (text.contains('HandshakeException') ||
          text.contains('CERTIFICATE_VERIFY_FAILED')) {
        throw FormatException(
          uri.scheme == 'https'
              ? 'HTTPS 证书校验失败；局域网设备可改用 http:// 地址'
              : 'TLS 连接失败',
        );
      }
      throw const FormatException('无法连接到服务器，请检查地址、端口和网络状态');
    }
  }

  Future<bool> removeLibrary(String id) => _update(id, null);

  Future<bool> _update(String? id, MediaLibraryConfig? entry) async {
    if (_writing) return false;
    _writing = true;
    try {
      final current = await libraries();
      if (current == null ||
          (id != null && !current.any((library) => library.id == id))) {
        return false;
      }
      final next = [
        for (final library in current)
          if (library.id != id) library else ?entry,
        if (id == null && entry != null) entry,
      ];
      await _storage
          .write(
            key: _storageKey,
            value: jsonEncode([
              for (final library in next) library._toRecord(),
            ]),
          )
          .timeout(_storageTimeout);
      _configured = List.unmodifiable(next);
      _davIndexes.remove(id);
      _alistTokens.remove(id);
      return true;
    } catch (_) {
      return false;
    } finally {
      _writing = false;
    }
  }

  /// Supplies credentials only at a native open and only for a live config.
  ({Uri origin, Map<String, String> headers}) playbackRequestFor(
    MediaLibraryPlaybackLine line,
  ) {
    final library = _configured
        ?.where((item) => item.id == line._libraryId)
        .firstOrNull;
    if (library == null) throw StateError('媒体库已变更，请重新查线');
    var headers = _cachedHeaders(library) ?? const <String, String>{};
    final target = Uri.tryParse(line.url ?? '');
    if (target != null) {
      headers = headersForNetworkRedirect(library.endpoint, target, headers);
    }
    return (origin: library.endpoint, headers: headers);
  }

  /// Emit matches as libraries finish. A bad credential or offline server
  /// in one library cannot hide a usable line from another.
  Stream<MediaLibraryPlaybackLine> lookup(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool forceRefresh = false,
  }) {
    final source = subject.source.toLowerCase();
    if (source != 'bangumi' && !source.startsWith('tmdb:')) {
      return const Stream.empty();
    }
    final owner = RulePlaybackCancellationToken();
    final events = StreamController<MediaLibraryPlaybackLine>(
      onCancel: owner.cancel,
    );
    events.onListen = () async {
      try {
        final configs = await libraries();
        if (configs == null || configs.isEmpty || owner.isCancelled) return;
        final match = _LibraryMatch(subject, episode);
        await Future.wait(
          configs.map((library) async {
            try {
              final dav = library.kind == MediaLibraryKind.webdav;
              final target = dav
                  ? await _findDavVideo(library, forceRefresh, match, owner)
                  : await _readLibrary(library, match, owner);
              if (target == null ||
                  owner.isCancelled ||
                  !_configured!.contains(library)) {
                return;
              }
              events.add(
                MediaLibraryPlaybackLine._(
                  library: library,
                  subject: subject,
                  episode: episode,
                  target: target,
                  format: dav
                      ? target.pathSegments.last.split('.').last.toUpperCase()
                      : 'Direct',
                ),
              );
            } catch (_) {
              // An offline library cannot suppress another server's results.
            }
          }),
        );
      } catch (error, stack) {
        events.addError(error, stack);
      } finally {
        await events.close();
      }
    };
    return events.stream;
  }

  Future<Uri?> _readLibrary(
    MediaLibraryConfig library,
    _LibraryMatch match,
    RulePlaybackCancellationToken owner,
  ) {
    final files = library.kind == MediaLibraryKind.alist;
    return _withOriginClient(
      library.endpoint,
      (client) async => files
          ? _findAlistVideo(
              client,
              library,
              match,
              headers: await _alistHeaders(client, library),
            )
          : _findApiVideo(client, library, match),
      owner: owner,
      rejectRedirects: !files,
    );
  }

  Future<http.Response> _probeAlist(
    http.Client client,
    MediaLibraryConfig preview,
  ) async {
    final headers = await _alistHeaders(client, preview);
    final response = await client.get(
      preview.endpoint.resolve('api/public/settings'),
      headers: headers,
    );
    if (response.statusCode != 404 && response.statusCode != 405) {
      return response;
    }
    return _alistPost(client, preview, headers, 'list', {
      'path': '/',
      'password': '',
    });
  }

  Map<String, String>? _cachedHeaders(MediaLibraryConfig library) {
    if (library.kind != MediaLibraryKind.alist || !library.usesPasswordAuth) {
      return library._requestHeaders();
    }
    if (_configured?.contains(library) != true) return null;
    final cached = _alistTokens[library.id];
    return cached != null && cached.expires.isAfter(_now())
        ? {'Authorization': cached.token}
        : null;
  }

  Future<Map<String, String>> _alistHeaders(
    http.Client client,
    MediaLibraryConfig library,
  ) async {
    if (_cachedHeaders(library) case final headers?) return headers;
    final token = await _authenticateAlistWithClient(
      client,
      library.endpoint,
      library._username,
      library._secret,
    );
    if (_configured?.contains(library) == true) {
      _alistTokens[library.id] = (
        token: token,
        expires: _alistTokenExpiry(token, _now()),
      );
    }
    return {'Authorization': token};
  }

  Future<T> _withOriginClient<T>(
    Uri origin,
    Future<T> Function(http.Client) run, {
    Duration overallTimeout = const Duration(seconds: 12),
    bool rejectRedirects = true,
    RulePlaybackCancellationToken? owner,
  }) async {
    final policy = NetworkRequestPolicy.privateMediaLibrary(
      origin: origin,
      maxResponseBytes: 4 * 1024 * 1024,
      requestTimeout: const Duration(seconds: 6),
      httpsOnly: false,
      rejectRedirects: rejectRedirects,
    );
    final wire = _createClient?.call();
    final client = wire == null
        ? createNetworkHttpClient(policy)
        : PolicyHttpClient(inner: wire, policy: policy);
    final detach = owner?.register(client.close);
    try {
      return await run(client).timeout(overallTimeout);
    } finally {
      detach?.call();
      if (owner?.isCancelled != true) client.close();
    }
  }

  Future<Uri?> _findDavVideo(
    MediaLibraryConfig library,
    bool refresh,
    _LibraryMatch match,
    RulePlaybackCancellationToken owner,
  ) async {
    var current = _davIndexes[library.id];
    if (refresh || current == null || !current.expires.isAfter(_now())) {
      current = _DavIndex(_now().add(_indexTtl));
      final scan = current.owner;
      current.entries = _withOriginClient(
        library.endpoint,
        (client) => _readDavIndex(client, library, scan),
        overallTimeout: const Duration(seconds: 22),
        owner: scan,
      );
      _davIndexes[library.id] = current;
    }
    final index = current;
    void forget() {
      if (identical(_davIndexes[library.id], index)) {
        _davIndexes.remove(library.id);
      }
    }

    index.readers.add(owner);
    final detach = owner.register(() {
      index.readers.remove(owner);
      if (index.readers.isEmpty) {
        forget();
        index.owner.cancel();
      }
    });
    try {
      final entries = await index.entries;
      return owner.isCancelled ? null : _findDavFile(entries, match);
    } catch (_) {
      forget();
      rethrow;
    } finally {
      index.readers.remove(owner);
      detach();
    }
  }
}

final class _DavIndex {
  _DavIndex(this.expires);

  final DateTime expires;
  final owner = RulePlaybackCancellationToken();
  final readers = <RulePlaybackCancellationToken>{};
  late final Future<_DavFiles> entries;
}

Future<String> _authenticateAlistWithClient(
  http.Client client,
  Uri endpoint,
  String username,
  String password,
) async {
  final response = await client.post(
    endpoint.resolve('api/auth/login'),
    headers: const {'Content-Type': 'application/json; charset=utf-8'},
    body: jsonEncode({'username': username, 'password': password}),
  );
  if (response.statusCode == 401 || response.statusCode == 403) {
    throw const FormatException('OpenList / AList 用户名或密码错误');
  }
  if (response.statusCode != 200) {
    throw FormatException('OpenList / AList 登录失败：HTTP ${response.statusCode}');
  }
  final map = _alistDecode(response);
  final token = (map['token'] ?? map['access_token'] ?? map['accessToken'])
      ?.toString()
      .trim();
  if (token == null || token.isEmpty) {
    throw const FormatException('OpenList / AList 未返回访问令牌');
  }
  return token;
}

DateTime _alistTokenExpiry(String token, DateTime now) {
  var expiry = now.add(const Duration(minutes: 20));
  final parts = token.split('.');
  if (parts.length < 2) return now.add(const Duration(minutes: 10));
  try {
    final normalized = base64Url.normalize(parts[1]);
    final payload = jsonDecode(utf8.decode(base64Url.decode(normalized)));
    final exp = payload is Map ? int.tryParse('${payload['exp']}') : null;
    if (exp == null) return now.add(const Duration(minutes: 10));
    final jwtExpiry = DateTime.fromMillisecondsSinceEpoch(exp * 1000);
    final safeExpiry = jwtExpiry.subtract(const Duration(seconds: 30));
    if (safeExpiry.isBefore(now)) return now;
    if (safeExpiry.isBefore(expiry)) expiry = safeExpiry;
  } catch (_) {
    return now.add(const Duration(minutes: 10));
  }
  return expiry;
}

Map<String, dynamic> _alistDecode(http.Response response) {
  final decoded = jsonDecode(utf8.decode(response.bodyBytes));
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('OpenList / AList 响应格式异常');
  }
  final code = decoded['code'];
  final numericCode = code == null ? null : int.tryParse('$code');
  if (code != null && numericCode != 200) {
    throw FormatException('OpenList / AList 返回错误码：$code');
  }
  final data = decoded['data'];
  return data is Map<String, dynamic> ? data : decoded;
}

Uri _libraryEndpoint(String endpoint) {
  final uri = Uri.tryParse(endpoint.trim());
  final scheme = uri?.scheme.toLowerCase();
  if (uri == null ||
      (scheme != 'https' && scheme != 'http') ||
      uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.authority.contains('@') ||
      !_validPath(uri)) {
    throw const FormatException('请输入不含凭据、参数或片段的 HTTP 或 HTTPS 地址');
  }
  return _directory(uri);
}

Uri _directory(Uri uri) =>
    uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');

bool _validPath(Uri uri) => !uri.pathSegments.any(
  (part) =>
      part == '.' || part == '..' || part.contains(RegExp(r'[/\\\x00-\x1f]')),
);

final _tmdbSourceId = RegExp(r'^tmdb:(?:movie|tv|series):(\d+)$');
final _seasonSuffix = RegExp(
  r'(?:[\s._-]+(?:season[\s._-]*|s)(\d+)|\s*第\s*([一二三四五六七八九十两兩\d]+)\s*[季期]|\s*シーズン\s*(\d+))$',
  caseSensitive: false,
);

final class _LibraryMatch {
  _LibraryMatch(AnimeSubject subject, AnimeEpisode episode)
    : movie = subjectContentTypeOf(subject) == SubjectContentType.movie,
      single = subject.totalEpisodes == 1,
      mainEpisode = isMainEpisode(episode),
      tmdbId = _tmdbSourceId.firstMatch(subject.source.toLowerCase())?.group(1),
      year = int.tryParse(subject.year) {
    final aliases = {subject.title.trim(), subject.originalTitle.trim()}
      ..remove('');
    final suffixes = aliases
        .map(normalizeOrdinalDigits)
        .map(_seasonSuffix.firstMatch)
        .nonNulls;
    season =
        episode.seasonNumber ??
        playbackEpisodeSeason(subject, episode) ??
        suffixes.map(_suffixSeason).nonNulls.firstOrNull ??
        1;
    number = episode.seasonEpisodeNumber ?? episode.number;
    // Bangumi often catalogs a season as its own subject. Search the show
    // name as well, but only when an explicit season suffix matches.
    queries = {
      ...aliases,
      if (!movie)
        for (final suffix in suffixes)
          if (_suffixSeason(suffix) == season)
            suffix.input.substring(0, suffix.start).trim(),
    }..remove('');
    names = queries.map(_titleKey).where((name) => name.isNotEmpty).toSet();
  }

  final bool movie;
  final bool single;
  final bool mainEpisode;
  final String? tmdbId;
  final int? year;
  late final int season;
  late final int number;
  late final Set<String> queries;
  late final Set<String> names;
}

final _titlePunctuation = RegExp(r'[^\p{L}\p{N}]', unicode: true);
String _titleKey(String value) => normalizeOrdinalDigits(
  value,
).toLowerCase().replaceAll(_titlePunctuation, '');

Future<Uri?> _findApiVideo(
  http.Client client,
  MediaLibraryConfig library,
  _LibraryMatch match,
) async {
  final type = match.movie ? 'Movie' : 'Series';
  final params = {
    'Recursive': 'true',
    'IncludeItemTypes': type,
    'Fields': 'ProviderIds,OriginalTitle',
    'EnableImages': 'false',
    'EnableUserData': 'false',
    'Limit': '50',
  };
  Future<List<Map<String, dynamic>>> items(Map<String, String> filters) =>
      _apiItems(client, library, library._itemsPath, {
        ...params,
        ...filters,
      }, type);

  Map<String, dynamic>? item;
  final tmdb = match.tmdbId;
  if (tmdb != null && library.kind == MediaLibraryKind.emby) {
    item = (await items({
      'AnyProviderIdEquals': 'tmdb.$tmdb',
    })).where((candidate) => _itemTmdb(candidate) == tmdb).firstOrNull;
  }
  if (item == null) {
    final byId = <String, Map<String, dynamic>>{};
    for (final hits in await Future.wait([
      for (final query in match.queries) items({'SearchTerm': query}),
    ])) {
      for (final hit in hits) {
        byId[hit['Id'] as String] = hit;
      }
    }
    final hits = byId.values;
    if (tmdb != null) {
      item = hits
          .where((candidate) => _itemTmdb(candidate) == tmdb)
          .firstOrNull;
    }
    if (item == null) {
      final exact = hits.where((candidate) {
        final provider = _itemTmdb(candidate);
        if (tmdb != null && provider != null && provider != tmdb) return false;
        final year = int.tryParse('${candidate['ProductionYear']}');
        if ((match.movie || tmdb != null) &&
            match.year != null &&
            year != null &&
            year != match.year) {
          return false;
        }
        return [
          candidate['Name'],
          candidate['OriginalTitle'],
        ].whereType<String>().map(_titleKey).any(match.names.contains);
      }).toList();
      if (exact.length == 1) item = exact.single;
    }
  }
  // Jellyfin does not expose Emby's AnyProviderIdEquals filter. On a title
  // miss, check a bounded page of ID-tagged items (including localized titles).
  if (item == null &&
      tmdb != null &&
      library.kind == MediaLibraryKind.jellyfin) {
    item = (await items({
      'HasTmdbId': 'true',
      if (match.year case final year?) 'Years': '$year',
      'Limit': '200',
    })).where((candidate) => _itemTmdb(candidate) == tmdb).firstOrNull;
  }
  if (item == null) return null;
  var id = item['Id'] as String;
  if (!match.movie) {
    if (match.number <= 0 || match.season < 0) return null;
    final episodes = await _apiItems(client, library, 'Shows/$id/Episodes', {
      if (library.userId.isNotEmpty) 'UserId': library.userId,
      'Season': '${match.season}',
      'IsMissing': 'false',
      'EnableImages': 'false',
      'EnableUserData': 'false',
    }, 'Episode');
    final episode = episodes.where((item) {
      final season = int.tryParse('${item['ParentIndexNumber']}');
      return (season == null || match.season == season) &&
          int.tryParse('${item['IndexNumber']}') == match.number;
    }).firstOrNull;
    if (episode == null) return null;
    id = episode['Id'] as String;
  }
  return library.endpoint
      .resolve('Videos/$id/stream')
      .replace(queryParameters: {'static': 'true'});
}

final _alistEpisode = RegExp(r'(?:^|[^a-z])e\s*0*(\d+)', caseSensitive: false);
final _alistChineseEpisode = RegExp(r'第\s*0*(\d+)\s*集');

String _alistItemPath(Map<String, dynamic> item, String name) {
  final direct = '${item['path'] ?? item['full_path'] ?? ''}'.trim();
  if (direct.isNotEmpty) return direct.startsWith('/') ? direct : '/$direct';
  final parent = item['parent'];
  final folder = parent is Map
      ? parent['path'] ?? parent['parent']
      : parent ?? item['parent_path'] ?? item['parentPath'];
  final base = '${folder ?? ''}'.trim();
  return base.endsWith('/') ? '$base$name' : '$base/$name';
}

Future<http.Response> _alistPost(
  http.Client client,
  MediaLibraryConfig library,
  Map<String, String> headers,
  String method,
  Map<String, Object> body,
) => client.post(
  library.endpoint.resolve('api/fs/$method'),
  headers: {...headers, 'Content-Type': 'application/json'},
  body: jsonEncode(body),
);

Future<Uri?> _findAlistVideo(
  http.Client client,
  MediaLibraryConfig library,
  _LibraryMatch match, {
  required Map<String, String> headers,
}) async {
  final seen = <String>{};
  final candidates = <({String path, int score})>[];
  for (final query in match.queries) {
    final response = await _alistPost(client, library, headers, 'search', {
      'parent': '/',
      'keywords': query,
      'scope': 0,
      'page': 1,
      'per_page': 100,
    });
    if (response.statusCode != 200) continue;
    final data = _alistDecode(response);
    final content = data['content'] ?? data['items'] ?? data['results'];
    if (content is! List) continue;
    for (final item in content.whereType<Map<String, dynamic>>()) {
      final name = '${item['name'] ?? item['title'] ?? ''}'.trim();
      if (item['is_dir'] == true || _videoExtension(name) == null) continue;
      final path = _alistItemPath(item, name);
      if (!seen.add(path)) continue;
      final score = _alistMatchScore(match, name, path);
      if (score != null) candidates.add((path: path, score: score));
    }
  }
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) => b.score.compareTo(a.score));
  final path = candidates.first.path;
  final response = await _alistPost(client, library, headers, 'get', {
    'path': path,
  });
  if (response.statusCode >= 300 && response.statusCode < 400) {
    final location = response.headers['location']?.trim();
    if (location == null || location.isEmpty) return null;
    return _validatedAlistTarget(library, library.endpoint.resolve(location));
  }
  if (response.statusCode != 200) return null;
  final data = _alistDecode(response);
  final raw = '${data['raw_url'] ?? data['rawUrl'] ?? data['url'] ?? ''}'
      .trim();
  final sign = '${data['sign'] ?? ''}'.trim();
  Uri? target;
  if (raw.isNotEmpty) {
    target = Uri.tryParse(raw);
    if (target != null && !target.hasScheme) {
      target = library.endpoint.resolve(raw);
    }
  } else {
    final encoded = path
        .split('/')
        .where((part) => part.isNotEmpty)
        .map(Uri.encodeComponent)
        .join('/');
    target = library.endpoint
        .resolve('d/$encoded')
        .replace(queryParameters: sign.isEmpty ? null : {'sign': sign});
  }
  return _validatedAlistTarget(library, target);
}

Uri? _validatedAlistTarget(MediaLibraryConfig library, Uri? target) {
  if (target == null ||
      (target.scheme != 'http' && target.scheme != 'https') ||
      target.host.isEmpty ||
      target.userInfo.isNotEmpty) {
    return null;
  }
  try {
    NetworkRequestPolicy.privateMediaLibrary(
      origin: library.endpoint,
      maxResponseBytes: 4 * 1024 * 1024,
      requestTimeout: const Duration(seconds: 6),
      httpsOnly: false,
      allowCrossOriginPublicRedirect: true,
    ).ensureUriAllowed(target);
  } on NetworkSecurityException {
    return null;
  }
  return target;
}

int? _alistMatchScore(_LibraryMatch match, String name, String path) {
  final stem = name.substring(0, name.lastIndexOf('.'));
  if (_davTrailer.hasMatch(stem)) return null;
  final fileKey = _titleKey(name);
  final pathKey = _titleKey(path);
  if (!match.names.any(
    (key) => fileKey.contains(key) || pathKey.contains(key),
  )) {
    return null;
  }

  var score = 0;
  if (match.movie) {
    if (_alistEpisode.hasMatch(path) ||
        _alistChineseEpisode.hasMatch(path) ||
        _extractDavEpisodeNumber(stem) != null) {
      return null;
    }
  } else {
    final file = _matchingSeriesFile(
      match,
      path.split('/').where((s) => s.isNotEmpty).toList(),
      stem,
      allowSingle: match.single,
    );
    if (file == null) return null;
    if (file.episode == match.number) score += 16;
    if (file.season == match.season) score += 8;
  }
  final text = '$name $path'.toLowerCase();
  if (text.contains('s${match.season.toString().padLeft(2, '0')}')) score += 4;
  if (text.contains('e${match.number.toString().padLeft(2, '0')}')) score += 4;
  if (text.contains('第${match.season}季')) score += 4;
  if (text.contains('第${match.number}集')) score += 4;
  return score;
}

String? _itemTmdb(Map<String, dynamic> item) {
  final ids = item['ProviderIds'];
  if (ids is! Map<String, dynamic>) return null;
  final id = ids.entries
      .where((entry) => entry.key.toLowerCase() == 'tmdb')
      .firstOrNull
      ?.value;
  return id == null ? null : '$id';
}

final _apiId = RegExp(r'^[A-Za-z0-9_-]+$');

Future<List<Map<String, dynamic>>> _apiItems(
  http.Client client,
  MediaLibraryConfig library,
  String path,
  Map<String, String> params,
  String type,
) async {
  final response = await client.get(
    library.endpoint.resolve(path).replace(queryParameters: params),
    headers: library._requestHeaders(),
  );
  if (response.statusCode != 200) {
    throw const FormatException('Library query failed');
  }
  final data =
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  return (data['Items'] as List)
      .whereType<Map<String, dynamic>>()
      .where(
        (item) =>
            item['Type'] == type &&
            item['IsPlaceHolder'] != true &&
            item['LocationType'] != 'Virtual' &&
            _apiId.hasMatch('${item['Id'] ?? ''}') &&
            item['Id'] is String,
      )
      .toList();
}

const _videoExtensions = {
  'mp4',
  'mkv',
  'm4v',
  'mov',
  'avi',
  'webm',
  'wmv',
  'ts',
  'm2ts',
  'm3u8',
  'mpg',
  'mpeg',
};
String? _videoExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return null;
  final extension = name.substring(dot + 1).toLowerCase();
  return _videoExtensions.contains(extension) ? extension : null;
}

const _dav = 'DAV:';
final _davOk = RegExp(r'\s2\d\d(?:\s|$)');
const _propfindBody =
    '<d:propfind xmlns:d="DAV:"><d:prop>'
    '<d:resourcetype/></d:prop></d:propfind>';

Future<http.Response> _propfind(
  http.Client client,
  MediaLibraryConfig library,
  Uri directory, {
  required int depth,
}) async => http.Response.fromStream(
  await client.send(
    http.Request('PROPFIND', directory)
      ..headers.addAll({
        ...library._requestHeaders(),
        'Depth': '$depth',
        'Content-Type': 'application/xml; charset=utf-8',
      })
      ..body = _propfindBody,
  ),
);

Future<_DavFiles> _readDavIndex(
  http.Client client,
  MediaLibraryConfig library,
  RulePlaybackCancellationToken scan,
) async {
  final root = library.endpoint;
  final queue = Queue<Uri>();
  final seen = {root};
  final files = <Uri>{};
  const maxDirs = 400;
  const maxFiles = 15000;
  const concurrency = 6;
  const scanBudget = Duration(seconds: 18);
  final watch = Stopwatch()..start();
  Future<void> scanDirectory(Uri directory) async {
    try {
      final response = await _propfind(client, library, directory, depth: 1);
      if (scan.isCancelled || files.length >= maxFiles) return;
      if (response.statusCode != 207) {
        throw const FormatException('DAV listing failed');
      }
      final xml = XmlDocument.parse(utf8.decode(response.bodyBytes));
      for (final item in xml.rootElement.findElements(
        'response',
        namespace: _dav,
      )) {
        final href = item.getElement('href', namespace: _dav)?.innerText.trim();
        if (href == null || href.isEmpty) continue;
        final reference = Uri.tryParse(href);
        if (reference == null || !_validPath(reference)) continue;
        final target = directory.resolveUri(reference);
        if (target.scheme != root.scheme ||
            target.host != root.host ||
            target.port != root.port ||
            target.authority.contains('@') ||
            target.hasQuery ||
            target.hasFragment ||
            !target.path.startsWith(directory.path) ||
            target.path == directory.path ||
            !_validPath(target)) {
          continue;
        }
        final props = item
            .findElements('propstat', namespace: _dav)
            .where(
              (stat) => _davOk.hasMatch(
                stat.getElement('status', namespace: _dav)?.innerText ?? '',
              ),
            )
            .map((stat) => stat.getElement('prop', namespace: _dav))
            .nonNulls;
        final type = props
            .map((prop) => prop.getElement('resourcetype', namespace: _dav))
            .nonNulls
            .firstOrNull;
        if (type == null) continue;
        if (type.getElement('collection', namespace: _dav) != null) {
          final child = _directory(target);
          if (seen.length < maxDirs && seen.add(child)) queue.add(child);
        } else if (_videoExtension(target.pathSegments.last) != null) {
          files.add(target);
          if (files.length >= maxFiles) break;
        }
      }
    } catch (_) {
      if (directory == root) rethrow;
    }
  }

  // Only unique, in-budget directories can enter the queue.
  await scanDirectory(root);
  while (queue.isNotEmpty &&
      !scan.isCancelled &&
      files.length < maxFiles &&
      watch.elapsed < scanBudget) {
    await Future.wait(
      List.generate(
        min(queue.length, concurrency),
        (_) => scanDirectory(queue.removeFirst()),
      ),
    );
  }
  final sorted = files.toList()..sort((a, b) => a.path.compareTo(b.path));
  return (paths: sorted, keys: List<String?>.filled(sorted.length, null));
}

typedef _DavFiles = ({List<Uri> paths, List<String?> keys});

final _davEpisode = RegExp(
  r'^(.+?)[\s._-]*S(\d+)E(\d+)(?:[\s._\-\[【(].*)?$',
  caseSensitive: false,
);
const _davNumber =
    r'第\s*0*(\d{1,4})\s*[集话話回]'
    r'|(?:ep|e)\s*0*(\d{1,4})(?=$|[\s._\-\]\)】])'
    r'|-\s*0*(\d{1,3})(?=$|[\s._\-\[\(【])'
    r'|\[0*(\d{1,3})\]';
final _davNamedEpisode = RegExp(
  r'^(.+?)(?:[\s._\-\[\(【]+|(?=第|\[|-))(?:'
  '$_davNumber)',
  caseSensitive: false,
);
final _davStandaloneEpisode = RegExp(
  r'(?:^|[\s._\-\[\(【])(?:'
  '$_davNumber'
  r'|^0*(\d{1,3})(?=$|[\s._\-\[\(【]))',
  caseSensitive: false,
);
final _seasonEpisode = RegExp(r'S(\d+)E(\d+)', caseSensitive: false);
final _davSeasonFolder = RegExp(
  r'^(?:(?:season[\s._-]*|s)0*(\d+)|第\s*([一二三四五六七八九十两兩\d]+)\s*[季部期])$',
  caseSensitive: false,
);
final _davMovie = RegExp(
  r'^(.+?)[\s._(\[【-]+((?:18|19|20)\d{2})(?=$|[\s._)\-\]】])',
);
final _davLeadingTags = RegExp(r'^(?:\s*(?:\[[^\]]*\]|【[^】]*】|\([^)]*\)))+\s*');
final _davTrailingTags = RegExp(
  r'(?:[\s._-]+(?:2160p|1080p|720p|4k|uhd|web-?dl|bluray|bdrip|remux|hevc|x265|x264|hdr\d*|aac|flac).*|\s*(?:\[[^\]]*\]|【[^】]*】|\((?:18|19|20)\d{2}\)))+$',
  caseSensitive: false,
);
final _fileEpisodePrefix = RegExp(r'^[\s._-]+');
final _fileResolution = RegExp(
  r'[.．-](?=\d{3,4}[pi]|[248]k)',
  caseSensitive: false,
);
final _davTrailer = RegExp(
  r'(?:^sample$|[\s._\-\[\(【]sample(?:$|[\s._\-\]\)】])|(?:^|[\s._\-\[\(【])(?:trailer|teaser|pv\d*|(?:预告|預告|花絮|特辑|特輯)(?:片|版)?)(?:$|[\s._\-\]\)】]))',
  caseSensitive: false,
);

int? _folderSeason(String segment) {
  final folder = _davSeasonFolder.firstMatch(
    normalizeOrdinalDigits(segment.trim()),
  );
  return folder == null
      ? null
      : _parseSeasonNumberText(folder.group(1) ?? folder.group(2)!);
}

int? _parseSeasonNumberText(String raw) =>
    int.tryParse(raw) ?? seasonNumberInLabel('第$raw季');

int? _suffixSeason(RegExpMatch suffix) =>
    _parseSeasonNumberText(suffix[1] ?? suffix[2] ?? suffix[3]!);

({String title, int? season}) _cleanDavShowName(String raw) {
  var cleaned = normalizeOrdinalDigits(
    raw,
  ).replaceFirst(_davLeadingTags, '').trim();
  cleaned = cleaned.replaceFirst(_davTrailingTags, '').trim();
  final suffix = _seasonSuffix.firstMatch(cleaned);
  if (suffix != null) {
    final season = _suffixSeason(suffix);
    final base = cleaned.substring(0, suffix.start).trim();
    if (base.isNotEmpty) return (title: base, season: season);
  }
  return (title: cleaned, season: null);
}

int? _capturedNumber(RegExpMatch? match, {int start = 1}) {
  if (match == null) return null;
  for (var i = start; i <= match.groupCount; i++) {
    if (match[i] case final raw?) return int.tryParse(raw);
  }
  return null;
}

({int? season, int episode})? _extractDavEpisodeNumber(String stem) {
  final stripped = stem.replaceFirst(_davLeadingTags, '').trim();
  final text = stripped.isEmpty ? stem : stripped;
  final sxe = _seasonEpisode.firstMatch(text);
  if (sxe != null) {
    final season = int.tryParse(sxe[1]!);
    final episode = int.tryParse(sxe[2]!);
    if (season != null && episode != null) {
      return (season: season, episode: episode);
    }
  }
  final number = _capturedNumber(_davStandaloneEpisode.firstMatch(text));
  if (number == null ||
      number <= 0 ||
      const {480, 720, 1080}.contains(number)) {
    return null;
  }
  return (season: null, episode: number);
}

// Both file libraries may contain several shows with the same title prefix.
// A named file must identify the show itself. A folder can identify an
// unlabelled file, but must not override a conflicting title or season.
({int? season, int? episode})? _matchingSeriesFile(
  _LibraryMatch match,
  List<String> segments,
  String stem, {
  bool allowSingle = false,
}) {
  final normalized = normalizeOrdinalDigits(stem);
  final stripped = normalized.replaceFirst(_davLeadingTags, '').trim();
  final parent = segments.length >= 2 ? segments[segments.length - 2] : '';
  final folderSeason = _folderSeason(parent);
  if (folderSeason != null && folderSeason != match.season) return null;
  final folder = folderSeason != null && segments.length >= 3
      ? segments[segments.length - 3]
      : parent;
  final directory = _cleanDavShowName(folder);
  final namedSeason = match.names.contains(_titleKey(directory.title))
      ? directory.season
      : null;
  if (namedSeason != null && namedSeason != match.season) return null;

  final episode = _davEpisode.firstMatch(stripped);
  final named = episode == null ? _davNamedEpisode.firstMatch(stripped) : null;
  final prefix = episode?[1] ?? named?[1];
  final parsed = prefix == null ? _extractDavEpisodeNumber(normalized) : null;
  final number = episode != null
      ? int.tryParse(episode[3]!)
      : named != null
      ? _capturedNumber(named, start: 2)
      : parsed?.episode;
  if ((number ?? (allowSingle ? 1 : null)) != match.number) return null;

  final raw = prefix ?? (number == null ? stripped : folder);
  final show = raw == folder ? directory : _cleanDavShowName(raw);
  if (!match.names.contains(_titleKey(show.title)) &&
      !match.names.contains(_titleKey(raw))) {
    return null;
  }
  final explicitSeason = episode == null
      ? parsed?.season
      : int.tryParse(episode[2]!);
  if (show.season != null && show.season != match.season) return null;
  final season = explicitSeason ?? show.season ?? folderSeason ?? namedSeason;
  if ((season ?? 1) != match.season) return null;

  if (number != null) {
    // Only inspect the chapter suffix. A .1080p suffix is a resolution,
    // whereas .5, -E04 or a second [EP03] is not a single normal episode.
    var label = stripped
        .substring(prefix?.length ?? 0)
        .replaceFirst(_fileEpisodePrefix, '')
        .replaceAll(_fileResolution, ' ');
    if (match.mainEpisode && !isMainEpisodeLabel(label)) return null;
    if (label.isNotEmpty && int.tryParse(label[0]) != null) label = 'E$label';
    final marked = episodeLabelNumber(label);
    if (marked != null && marked != number) return null;
  }
  return (season: season, episode: number);
}

Uri? _findDavFile(_DavFiles entries, _LibraryMatch match) {
  bool matches(String title) => match.names.contains(_titleKey(title));
  Uri? unqualifiedMovie;
  final moviesByYear = <int, Uri>{};
  for (final (index, entry) in entries.paths.indexed) {
    final key = entries.keys[index] ??= _titleKey(entry.pathSegments.join('/'));
    if (!match.names.any(key.contains)) continue;
    final segments = entry.pathSegments.where((s) => s.isNotEmpty).toList();
    final name = segments.last;
    final dot = name.lastIndexOf('.');
    if (dot <= 0) continue;
    final stem = name.substring(0, dot);
    if (_davTrailer.hasMatch(stem)) continue;
    if (match.movie) {
      final stripped = stem.replaceFirst(_davLeadingTags, '').trim();
      if (_davEpisode.hasMatch(stripped)) continue;
      final parent = segments.length >= 2 ? segments[segments.length - 2] : '';
      final candidates = [stripped, parent];
      final dated = candidates
          .map(_davMovie.firstMatch)
          .nonNulls
          .where((m) => matches(_cleanDavShowName(m[1]!).title))
          .firstOrNull;
      if (dated != null) {
        final year = int.parse(dated[2]!);
        if (year == match.year) return entry;
        if (match.year == null) moviesByYear[year] ??= entry;
      } else if (candidates.any(
        (raw) => matches(_cleanDavShowName(raw).title),
      )) {
        unqualifiedMovie ??= entry;
      }
      continue;
    }

    if (_matchingSeriesFile(match, segments, stem) != null) return entry;
  }

  return unqualifiedMovie ??
      (moviesByYear.length == 1 ? moviesByYear.values.single : null);
}
