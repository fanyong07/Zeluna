import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../core/network/source_host_policy.dart';
import '../data/async_single_flight.dart';
import '../domain/anime_models.dart';
import 'source_catalog_models.dart';
import 'source_proxy_uri.dart';

typedef SourceAdapterClock = DateTime Function();

/// A small, controller-friendly contract shared by runtime source adapters.
abstract interface class SourceSearchAdapter<T> {
  bool supports(VideoSource source);

  Future<SourceAdapterBatch<T>> search({
    required Iterable<VideoSource> sources,
    required String query,
    int limit = 60,
  });

  void clearCache();

  void close();
}

class SourceAdapterBatch<T> {
  const SourceAdapterBatch({this.items = const [], this.failures = const []});

  final List<T> items;
  final List<SourceAdapterFailure> failures;

  bool get hasFailures => failures.isNotEmpty;
}

class SourceAdapterFailure {
  const SourceAdapterFailure({
    required this.sourceId,
    required this.sourceName,
    required this.message,
  });

  final String sourceId;
  final String sourceName;
  final String message;
}

/// Conservative URL validation for catalog-controlled remote requests.
///
/// Redirects are checked again by the HTTP transport. Hostnames that resolve
/// to private addresses still need to be blocked by a production proxy; this
/// client-side guard prevents direct private literals and common local names.
class SourceUriPolicy {
  const SourceUriPolicy();

  bool isAllowed(Uri uri, {Set<String> allowedHosts = const {}}) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (!uri.hasAuthority || uri.host.trim().isEmpty) return false;
    if (uri.userInfo.isNotEmpty) return false;

    final host = _normalizedHost(uri.host);
    if (host.isEmpty || isBlockedSourceHost(host)) return false;
    if (allowedHosts.isNotEmpty) {
      final normalizedAllowed = allowedHosts.map(_normalizedHost).toSet();
      if (!normalizedAllowed.contains(host)) return false;
    }
    return true;
  }

  void ensureAllowed(Uri uri, {Set<String> allowedHosts = const {}}) {
    if (!isAllowed(uri, allowedHosts: allowedHosts)) {
      throw const SourceAdapterException('地址协议或主机不在允许范围内。');
    }
  }
}

class M3uChannel {
  const M3uChannel({
    required this.id,
    required this.sourceId,
    required this.sourceName,
    required this.name,
    required this.streamUri,
    this.group = '',
    this.tvgId = '',
    this.logoUrl,
    this.headers = const {},
  });

  final String id;
  final String sourceId;
  final String sourceName;
  final String name;
  final String group;
  final String tvgId;
  final String? logoUrl;
  final Uri streamUri;
  final Map<String, String> headers;

  bool get requiresExternalClient => false;

  String get subjectKey =>
      stableSubjectKey(source: 'm3u-channel:$sourceId', identifier: id);

  int get subjectId => stableInt63(subjectKey);

  int get episodeId => stableInt63(
    stableEpisodeKey(subjectKey: subjectKey, normalizedNumber: 1),
  );

  PlaybackLine toPlaybackLine({int? episodeId}) {
    return PlaybackLine(
      id: 'm3u:$sourceId:$id',
      episodeId: episodeId ?? this.episodeId,
      providerId: sourceId,
      providerName: sourceName,
      title: group.isEmpty ? name : '$name · $group',
      quality: '直播',
      format: _formatForStreamUri(streamUri),
      url: streamUri.toString(),
      headers: headers,
      isLive: true,
      available: true,
      message: '已从 M3U 解析直播地址，实际可用性会在打开时确认。',
    );
  }

  AnimeSubject toSubject() {
    final category = group.trim().isEmpty ? '直播' : group.trim();
    return AnimeSubject(
      id: subjectId,
      title: name,
      originalTitle: name,
      summary: group.trim().isEmpty
          ? '来自 $sourceName 的直播频道。'
          : '来自 $sourceName 的直播频道，分组：$group。',
      coverUrl: logoUrl,
      bannerUrl: null,
      date: null,
      platform: '直播',
      language: '未知',
      region: '未知',
      status: '直播',
      categories: [AnimeCategory(name: category)],
      tags: const [
        AnimeTag(name: '直播'),
        AnimeTag(name: 'M3U'),
      ],
      totalEpisodes: 1,
      source: 'm3u-channel:$sourceId:$id',
    );
  }

  AnimeEpisode toEpisode() {
    return AnimeEpisode(
      id: episodeId,
      subjectId: subjectId,
      number: 1,
      title: '直播',
      airdate: null,
      duration: '直播',
      description: group.trim().isEmpty ? name : '$name · $group',
      thumbnailUrl: logoUrl,
    );
  }

  AnimeDetailBundle toDetailBundle() {
    return AnimeDetailBundle(
      subject: toSubject(),
      episodes: [toEpisode()],
      characters: const [],
      staff: const [],
      recommendations: const [],
    );
  }
}

class TorrentResource {
  const TorrentResource({
    required this.id,
    required this.sourceId,
    required this.sourceName,
    required this.title,
    required this.magnetUri,
    required this.infoHash,
    this.category = '',
    this.sizeLabel,
    this.publisher,
    this.postedAt,
    this.seeders,
    this.downloads,
    this.completions,
    this.detailUri,
  });

  final String id;
  final String sourceId;
  final String sourceName;
  final String title;
  final String category;
  final String? sizeLabel;
  final String? publisher;
  final DateTime? postedAt;
  final int? seeders;
  final int? downloads;
  final int? completions;
  final Uri magnetUri;
  final String infoHash;
  final Uri? detailUri;

  bool get requiresExternalClient => true;

  PlaybackLine toExternalPlaybackLine({required int episodeId}) {
    return PlaybackLine(
      id: 'external:$sourceId:$infoHash',
      episodeId: episodeId,
      providerId: sourceId,
      providerName: sourceName,
      title: title,
      quality: '外部资源',
      format: 'Magnet',
      url: magnetUri.toString(),
      sizeLabel: sizeLabel,
      available: false,
      message: 'BT/磁力资源需要交给外部客户端处理，内置播放器不会直接打开。',
    );
  }
}

class M3uPlaylistParser {
  const M3uPlaylistParser({
    this.uriPolicy = const SourceUriPolicy(),
    this.maxChannels = 5000,
  });

  final SourceUriPolicy uriPolicy;
  final int maxChannels;

  List<M3uChannel> parse({
    required VideoSource source,
    required Uri playlistUri,
    required String text,
  }) {
    final normalized = _stripBom(text);
    final lines = const LineSplitter().convert(normalized);
    final hasHeader = lines.any(
      (line) => line.trimLeft().toUpperCase().startsWith('#EXTM3U'),
    );
    if (!hasHeader) {
      throw const SourceAdapterException('返回内容不是有效的 M3U 播放列表。');
    }

    final channels = <M3uChannel>[];
    final seen = <String>{};
    _PendingM3uEntry? pending;
    var looseIndex = 0;

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final upper = line.toUpperCase();
      if (upper.startsWith('#EXTINF:')) {
        pending = _parseExtInf(line);
        continue;
      }
      if (upper.startsWith('#EXTGRP:')) {
        final group = line.substring(line.indexOf(':') + 1).trim();
        if (pending != null && group.isNotEmpty) pending.group = group;
        continue;
      }
      if (upper.startsWith('#EXTVLCOPT:')) {
        if (pending != null) _applyVlcOption(pending.headers, line);
        continue;
      }
      if (upper.startsWith('#EXTHTTP:')) {
        if (pending != null) _applyExtHttp(pending.headers, line);
        continue;
      }
      if (line.startsWith('#')) continue;

      final split = _splitStreamUrlAndHeaders(line);
      final streamUri = _resolvePublicUri(split.url, playlistUri, uriPolicy);
      if (streamUri == null) {
        pending = null;
        continue;
      }

      final item = pending;
      final channelName = (item?.name ?? '').trim().isNotEmpty
          ? item!.name.trim()
          : (item?.attributes['tvg-name'] ?? '').trim().isNotEmpty
          ? item!.attributes['tvg-name']!.trim()
          : '频道 ${++looseIndex}';
      final group = (item?.group ?? item?.attributes['group-title'] ?? '')
          .trim();
      final tvgId = (item?.attributes['tvg-id'] ?? '').trim();
      final logo = _safeOptionalHttpUrl(
        item?.attributes['tvg-logo'],
        playlistUri,
        uriPolicy,
      );
      final identityKey = _m3uChannelIdentity(
        sourceId: source.id,
        tvgId: tvgId,
        name: channelName,
        group: group,
      );
      if (!seen.add(identityKey)) {
        pending = null;
        continue;
      }

      final headers = _sanitizeHeaders({
        ..._sourceHeadersForStream(source, streamUri),
        ...?item?.headers,
        ...split.headers,
      });
      channels.add(
        M3uChannel(
          id: _stableToken(identityKey),
          sourceId: source.id,
          sourceName: source.displayName,
          name: channelName,
          group: group,
          tvgId: tvgId,
          logoUrl: logo,
          streamUri: streamUri,
          headers: headers,
        ),
      );
      pending = null;
      if (channels.length >= maxChannels) break;
    }

    if (channels.isEmpty) {
      throw const SourceAdapterException('M3U 中没有可用的 HTTP/HTTPS 频道。');
    }
    return List.unmodifiable(channels);
  }
}

abstract class _CachedSourceAdapter<T, V extends Object>
    implements SourceSearchAdapter<T> {
  _CachedSourceAdapter({
    http.Client? client,
    SourceAdapterClock? clock,
    required int maxEntries,
    required int maxBytes,
    required this.cacheTtl,
    this.timeout = const Duration(seconds: 12),
    this.failureTtl = const Duration(seconds: 30),
    this.uriPolicy = const SourceUriPolicy(),
  }) : _client =
           client ??
           createUntrustedSourceHttpClient(
             maxResponseBytes: maxBytes,
             timeout: timeout,
           ),
       _ownsClient = client == null,
       _cache = _TtlCache(clock: clock ?? DateTime.now, maxEntries: maxEntries),
       _failures = _TtlCache(
         clock: clock ?? DateTime.now,
         maxEntries: maxEntries,
       );

  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;
  final Duration cacheTtl;
  final Duration failureTtl;
  final SourceUriPolicy uriPolicy;
  final _TtlCache<V> _cache;
  final _TtlCache<String> _failures;
  final _requests = AsyncSingleFlight<String, V>();
  int _generation = 0;

  _SafeTextFetcher get _fetcher =>
      _SafeTextFetcher(client: _client, uriPolicy: uriPolicy);

  Future<V> _fetch(VideoSource source, String keyword);

  Future<V> _load(VideoSource source, String keyword) {
    // Local search normalisation can conflate distinct remote requests.
    final key = stableDigest(
      jsonEncode([
        source.id,
        source.displayName,
        source.baseUrl,
        source.importUrl,
        source.rawConfig['site']?.toString(),
        source.endpoints['search'],
        source.rawConfig['searchUrl']?.toString(),
        SplayTreeMap.of(source.headers),
        keyword,
      ]),
    );
    final cached = _cache.get(key);
    if (cached != null) return Future.value(cached);
    final failed = _failures.get(key);
    if (failed != null) return Future.error(SourceAdapterException(failed));

    final generation = _generation;
    return _requests.run(key, () async {
      try {
        final loaded = await _fetch(source, keyword);
        if (generation == _generation) {
          _cache.set(key, loaded, cacheTtl);
          _failures.remove(key);
        }
        return loaded;
      } catch (error) {
        final message = _safeErrorMessage(error);
        if (generation == _generation) _failures.set(key, message, failureTtl);
        throw SourceAdapterException(message);
      }
    });
  }

  Future<SourceAdapterBatch<T>> _collect(
    Iterable<VideoSource> sources,
    String keyword,
    Iterable<T> Function(List<V>) select,
  ) async {
    final generation = _generation;
    final results = await Future.wait(
      sources.map((source) async {
        try {
          return (await _load(source, keyword), null);
        } catch (error) {
          return (
            null,
            SourceAdapterFailure(
              sourceId: source.id,
              sourceName: source.displayName,
              message: _safeErrorMessage(error),
            ),
          );
        }
      }),
    );
    if (generation != _generation || results.isEmpty) {
      return SourceAdapterBatch<T>();
    }
    return SourceAdapterBatch(
      items: List.unmodifiable(
        select([for (final (value, _) in results) ?value]),
      ),
      failures: List.unmodifiable([for (final (_, error) in results) ?error]),
    );
  }

  @override
  void clearCache() {
    _generation++;
    _requests.clear();
    _cache.clear();
    _failures.clear();
  }

  @override
  void close() {
    clearCache();
    if (_ownsClient) _client.close();
  }
}

class M3uSourceAdapter extends _CachedSourceAdapter<M3uChannel, _M3uPlaylist> {
  M3uSourceAdapter({
    super.client,
    super.timeout,
    super.cacheTtl = const Duration(minutes: 20),
    super.failureTtl,
    this.maxPlaylistBytes = 5 * 1024 * 1024,
    super.uriPolicy,
    M3uPlaylistParser? parser,
    super.clock,
  }) : _parser = parser ?? M3uPlaylistParser(uriPolicy: uriPolicy),
       super(maxEntries: 48, maxBytes: maxPlaylistBytes);

  final int maxPlaylistBytes;
  final M3uPlaylistParser _parser;

  @override
  bool supports(VideoSource source) => source.kind == VideoSourceKind.liveM3u;

  @override
  Future<SourceAdapterBatch<M3uChannel>> search({
    required Iterable<VideoSource> sources,
    required String query,
    int limit = 60,
  }) => _collect(
    sources.where((source) => source.enabled && supports(source)),
    '',
    (playlists) => _M3uPlaylist.search(
      playlists,
      _normalizeSearchText(query),
    ).take(limit.clamp(1, 500)),
  );

  Future<M3uChannel?> resolveSubject({
    required Iterable<VideoSource> sources,
    required AnimeSubject subject,
  }) async {
    final generation = _generation;
    final marker = subject.source.trim();
    if (!marker.startsWith('m3u-channel:')) return null;

    for (final source in sources) {
      if (!source.enabled || !supports(source)) continue;
      final prefix = 'm3u-channel:${source.id}:';
      if (!marker.startsWith(prefix)) continue;
      final channelId = marker.substring(prefix.length).trim();
      if (channelId.isEmpty) return null;
      try {
        final channels = (await _load(source, '')).channels;
        if (generation != _generation) return null;
        for (final channel in channels) {
          if (channel.id == channelId && channel.subjectId == subject.id) {
            return channel;
          }
        }
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  @override
  Future<_M3uPlaylist> _fetch(VideoSource source, String keyword) async {
    final uri = _sourceUri(source);
    uriPolicy.ensureAllowed(uri);
    final fetched = await _fetcher.get(
      uri,
      headers: _sanitizeHeaders(source.headers),
      timeout: timeout,
      maxBytes: maxPlaylistBytes,
      accept:
          'application/vnd.apple.mpegurl,application/x-mpegURL,text/plain,*/*',
    );
    return _M3uPlaylist(
      _parser.parse(
        source: source,
        playlistUri: fetched.finalUri,
        text: fetched.text,
      ),
    );
  }

  Uri _sourceUri(VideoSource source) {
    final value = source.importUrl.trim().isNotEmpty
        ? source.importUrl.trim()
        : source.baseUrl.trim();
    final uri = Uri.tryParse(value);
    if (uri == null) throw const SourceAdapterException('数据源地址格式不正确。');
    return uri;
  }
}

class DmhySearchParser {
  const DmhySearchParser({this.uriPolicy = const SourceUriPolicy()});

  static const allowedHosts = {'dmhy.org', 'www.dmhy.org'};

  final SourceUriPolicy uriPolicy;

  List<TorrentResource> parse({
    required VideoSource source,
    required Uri searchUri,
    required String html,
  }) {
    final document = html_parser.parse(html);
    final rows = document.querySelectorAll('table#topic_list tbody tr');
    final results = <TorrentResource>[];
    final seen = <String>{};
    for (final row in rows) {
      final cells = row.querySelectorAll('td');
      final titleLink = row.querySelector('td.title a[href*="/topics/view/"]');
      final magnetLink = row.querySelector('a[href^="magnet:"]');
      final title = _cleanDomText(titleLink);
      final magnet = _validatedMagnet(magnetLink?.attributes['href']);
      if (title.isEmpty || magnet == null || !seen.add(magnet.infoHash)) {
        continue;
      }

      final detailUri = _safeDmhyDetailUri(
        titleLink?.attributes['href'],
        searchUri,
        uriPolicy,
      );
      results.add(
        TorrentResource(
          id: 'dmhy:${magnet.infoHash}',
          sourceId: source.id,
          sourceName: source.displayName,
          title: title,
          magnetUri: magnet.uri,
          infoHash: magnet.infoHash,
          category: cells.length > 1 ? _cleanDomText(cells[1]) : '',
          sizeLabel: cells.length > 4
              ? _blankToNull(_cleanDomText(cells[4]))
              : null,
          seeders: cells.length > 5
              ? _nullableCount(_cleanDomText(cells[5]))
              : null,
          downloads: cells.length > 6
              ? _nullableCount(_cleanDomText(cells[6]))
              : null,
          completions: cells.length > 7
              ? _nullableCount(_cleanDomText(cells[7]))
              : null,
          publisher: cells.length > 8
              ? _blankToNull(_cleanDomText(cells[8]))
              : null,
          postedAt: cells.isEmpty ? null : _dmhyDate(_cleanDomText(cells[0])),
          detailUri: detailUri,
        ),
      );
    }
    return List.unmodifiable(results);
  }
}

class DmhySourceAdapter
    extends _CachedSourceAdapter<TorrentResource, List<TorrentResource>> {
  DmhySourceAdapter({
    super.client,
    super.timeout,
    super.cacheTtl = const Duration(minutes: 3),
    super.failureTtl,
    this.maxResponseBytes = 4 * 1024 * 1024,
    super.uriPolicy,
    DmhySearchParser? parser,
    super.clock,
  }) : _parser = parser ?? DmhySearchParser(uriPolicy: uriPolicy),
       super(maxEntries: 64, maxBytes: maxResponseBytes);

  final int maxResponseBytes;
  final DmhySearchParser _parser;

  @override
  bool supports(VideoSource source) {
    if (source.kind != VideoSourceKind.torrent) return false;
    final site = source.rawConfig['site']?.toString().trim().toLowerCase();
    if (site == 'dmhy') return true;
    final uri = Uri.tryParse(source.baseUrl.trim());
    if (uri == null) return false;
    return DmhySearchParser.allowedHosts.contains(_normalizedHost(uri.host));
  }

  @override
  Future<SourceAdapterBatch<TorrentResource>> search({
    required Iterable<VideoSource> sources,
    required String query,
    int limit = 60,
  }) async {
    final keyword = query.trim();
    if (keyword.isEmpty) return const SourceAdapterBatch<TorrentResource>();
    if (keyword.length > 120) {
      return const SourceAdapterBatch<TorrentResource>(
        failures: [
          SourceAdapterFailure(
            sourceId: 'dmhy',
            sourceName: '动漫花园',
            message: '搜索关键词过长。',
          ),
        ],
      );
    }

    return _collect(
      sources.where(
        (source) => source.enabled && source.kind == VideoSourceKind.torrent,
      ),
      keyword,
      (lists) {
        final seen = <String>{};
        return lists
            .expand((items) => items)
            .where((item) => seen.add(item.infoHash))
            .take(limit.clamp(1, 200));
      },
    );
  }

  @override
  Future<List<TorrentResource>> _fetch(
    VideoSource source,
    String keyword,
  ) async {
    if (!supports(source)) {
      throw const SourceAdapterException('当前适配器只支持动漫花园公开检索。');
    }
    final uri = _dmhySearchUri(source, keyword);
    uriPolicy.ensureAllowed(uri, allowedHosts: DmhySearchParser.allowedHosts);
    final fetched = await _fetcher.get(
      uri,
      allowedHosts: DmhySearchParser.allowedHosts,
      headers: _sanitizeHeaders({
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 Chrome/124 Safari/537.36',
        ...source.headers,
      }),
      timeout: timeout,
      maxBytes: maxResponseBytes,
      accept: 'text/html,application/xhtml+xml',
    );
    return _parser.parse(
      source: source,
      searchUri: fetched.finalUri,
      html: fetched.text,
    );
  }

  Uri _dmhySearchUri(VideoSource source, String keyword) {
    final template = source.endpoints['search']?.trim().isNotEmpty == true
        ? source.endpoints['search']!.trim()
        : source.rawConfig['searchUrl']?.toString().trim().isNotEmpty == true
        ? source.rawConfig['searchUrl'].toString().trim()
        : 'https://dmhy.org/topics/list?keyword={keyword}';
    if (template.contains('{keyword}')) {
      final uri = Uri.tryParse(
        template.replaceAll('{keyword}', Uri.encodeQueryComponent(keyword)),
      );
      if (uri == null) {
        throw const SourceAdapterException('BT 搜索地址格式不正确。');
      }
      return uri;
    }
    final base = Uri.tryParse(template);
    if (base == null) throw const SourceAdapterException('BT 搜索地址格式不正确。');
    return base.replace(
      queryParameters: {...base.queryParameters, 'keyword': keyword},
    );
  }
}

class SourceAdapterException implements Exception {
  const SourceAdapterException(this.message);

  final String message;

  @override
  String toString() => message;
}

class _SafeTextFetcher {
  const _SafeTextFetcher({required this.client, required this.uriPolicy});

  final http.Client client;
  final SourceUriPolicy uriPolicy;

  Future<_FetchedSourceText> get(
    Uri initialUri, {
    required Duration timeout,
    required int maxBytes,
    required String accept,
    Map<String, String> headers = const {},
    Set<String> allowedHosts = const {},
  }) {
    return _getFollowingRedirects(
      initialUri,
      maxBytes: maxBytes,
      accept: accept,
      headers: headers,
      allowedHosts: allowedHosts,
    ).timeout(
      timeout,
      onTimeout: () => throw const SourceAdapterException('数据源请求超时。'),
    );
  }

  Future<_FetchedSourceText> _getFollowingRedirects(
    Uri initialUri, {
    required int maxBytes,
    required String accept,
    required Map<String, String> headers,
    required Set<String> allowedHosts,
  }) async {
    var current = initialUri;
    var requestHeaders = _sanitizeHeaders({'Accept': accept, ...headers});
    final usesSourceProxy =
        sourceProxyUri(initialUri, allowedHosts: allowedHosts) != initialUri;
    final proxySession = usesSourceProxy && headers.isNotEmpty
        ? await createSourceProxySession(
            target: initialUri,
            headers: headers,
            client: client,
          )
        : null;
    for (var redirectCount = 0; redirectCount <= 4; redirectCount++) {
      uriPolicy.ensureAllowed(current, allowedHosts: allowedHosts);
      final requestUri = sourceProxyUri(
        current,
        allowedHosts: allowedHosts,
        session: proxySession,
      );
      final usesProxy = requestUri != current;
      final request = http.Request('GET', requestUri)
        ..followRedirects = false
        ..maxRedirects = 0
        ..headers.addAll(
          usesProxy ? <String, String>{'Accept': accept} : requestHeaders,
        );
      final response = await client.send(request);
      if (_isRedirect(response.statusCode)) {
        final location = response.headers['location'];
        await _cancelResponse(response);
        if (location == null || location.trim().isEmpty) {
          throw const SourceAdapterException('数据源重定向缺少目标地址。');
        }
        if (redirectCount >= 4) {
          throw const SourceAdapterException('数据源重定向次数过多。');
        }
        final next = current.resolve(location.trim());
        if (current.origin != next.origin) {
          requestHeaders = _sourceRedirectHeaders(requestHeaders);
        }
        current = next;
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final status = response.statusCode;
        await _cancelResponse(response);
        throw SourceAdapterException('数据源返回 HTTP $status。');
      }
      final contentLength = int.tryParse(
        response.headers['content-length'] ?? '',
      );
      if (contentLength != null && contentLength > maxBytes) {
        await _cancelResponse(response);
        throw const SourceAdapterException('数据源响应超过安全读取上限。');
      }
      final bytes = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in response.stream) {
        total += chunk.length;
        if (total > maxBytes) {
          throw const SourceAdapterException('数据源响应超过安全读取上限。');
        }
        bytes.add(chunk);
      }
      var finalUri = current;
      if (usesProxy) {
        final reported = Uri.tryParse(
          response.headers['x-source-final-url']?.trim() ?? '',
        );
        if (reported != null) {
          uriPolicy.ensureAllowed(reported, allowedHosts: allowedHosts);
          finalUri = reported;
        }
      }
      return _FetchedSourceText(
        text: _decodeText(bytes.takeBytes()),
        finalUri: finalUri,
      );
    }
    throw const SourceAdapterException('数据源重定向次数过多。');
  }
}

class _FetchedSourceText {
  const _FetchedSourceText({required this.text, required this.finalUri});

  final String text;
  final Uri finalUri;
}

class _TtlCache<V> {
  _TtlCache({required SourceAdapterClock clock, required this.maxEntries})
    : _clock = clock;

  final SourceAdapterClock _clock;
  final int maxEntries;
  final _entries = <String, ({V value, DateTime expiresAt})>{};

  V? get(String key) {
    final entry = _entries.remove(key);
    if (entry == null) return null;
    if (!_clock().isBefore(entry.expiresAt)) return null;
    _entries[key] = entry;
    return entry.value;
  }

  void set(String key, V value, Duration ttl) {
    _entries.remove(key);
    _entries[key] = (value: value, expiresAt: _clock().add(ttl));
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void remove(String key) => _entries.remove(key);

  void clear() => _entries.clear();
}

class _PendingM3uEntry {
  _PendingM3uEntry({
    required this.name,
    required this.attributes,
    this.group = '',
  });

  final String name;
  final Map<String, String> attributes;
  final Map<String, String> headers = {};
  String group;
}

class _StreamUrlParts {
  const _StreamUrlParts(this.url, this.headers);

  final String url;
  final Map<String, String> headers;
}

class _ValidatedMagnet {
  const _ValidatedMagnet(this.uri, this.infoHash);

  final Uri uri;
  final String infoHash;
}

class _M3uPlaylist {
  _M3uPlaylist(this.channels);

  final List<M3uChannel> channels;
  late final _fields = [
    for (final channel in channels)
      (
        title: _normalizeSearchText(channel.name),
        group: _normalizeSearchText(channel.group),
        source: _normalizeSearchText(channel.sourceName),
        tvgId: _normalizeSearchText(channel.tvgId),
      ),
  ];

  int _score(int index, String query) {
    if (query.isEmpty) return 0;
    final (:title, :group, :source, :tvgId) = _fields[index];
    if (title == query) return 100;
    if (title.startsWith(query)) return 85;
    if (title.contains(query)) return 70;
    if (group.contains(query)) return 40;
    if (source.contains(query)) return 25;
    if (tvgId.contains(query)) return 15;
    return -1;
  }

  int _compare(int a, int b) => _compareNames(channels[a], channels[b]);

  static int _compareNames(M3uChannel a, M3uChannel b) {
    final source = a.sourceName.compareTo(b.sourceName);
    return source != 0 ? source : a.name.compareTo(b.name);
  }

  late final _ordered = _nameOrder();
  List<int>? _nameOrder() {
    final order = List.generate(channels.length, (i) => i)..sort(_compare);
    // Preserve the existing sort's tie order for identically named stations.
    for (var i = 1; i < order.length; i++) {
      if (_compare(order[i - 1], order[i]) == 0) return null;
    }
    return order;
  }

  static Iterable<M3uChannel> search(List<_M3uPlaylist> lists, String query) {
    final single = lists.length == 1 ? lists.single : null;
    final order = single?._ordered;
    if (single != null && order != null) {
      if (query.isEmpty) return order.map((i) => single.channels[i]);
      final buckets = <int, List<M3uChannel>>{};
      for (final i in order) {
        final score = single._score(i, query);
        if (score >= 0) (buckets[score] ??= []).add(single.channels[i]);
      }
      final scores = buckets.keys.toList()..sort();
      return scores.reversed.expand((score) => buckets[score]!);
    }

    final scored = <({M3uChannel channel, int score})>[];
    for (final list in lists) {
      for (var i = 0; i < list.channels.length; i++) {
        final score = list._score(i, query);
        if (score >= 0) scored.add((channel: list.channels[i], score: score));
      }
    }
    scored.sort((left, right) {
      final score = right.score.compareTo(left.score);
      return score != 0 ? score : _compareNames(left.channel, right.channel);
    });
    return scored.map((item) => item.channel);
  }
}

final RegExp _extInfAttributePattern = RegExp(
  r'''([A-Za-z0-9_-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s,]+))''',
);

_PendingM3uEntry _parseExtInf(String line) {
  final comma = _unquotedCommaIndex(line);
  final metadata = comma < 0 ? line : line.substring(0, comma);
  final name = comma < 0 ? '' : line.substring(comma + 1).trim();
  final attributes = <String, String>{};
  for (final match in _extInfAttributePattern.allMatches(metadata)) {
    final key = match.group(1)?.toLowerCase();
    final value = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
    if (key != null && key.isNotEmpty) attributes[key] = value.trim();
  }
  return _PendingM3uEntry(
    name: name,
    attributes: attributes,
    group: attributes['group-title'] ?? '',
  );
}

int _unquotedCommaIndex(String value) {
  var quote = '';
  for (var index = 0; index < value.length; index++) {
    final char = value[index];
    if ((char == '"' || char == "'") && (quote.isEmpty || quote == char)) {
      quote = quote.isEmpty ? char : '';
    } else if (char == ',' && quote.isEmpty) {
      return index;
    }
  }
  return -1;
}

void _applyVlcOption(Map<String, String> headers, String line) {
  final value = line.substring(line.indexOf(':') + 1);
  final separator = value.indexOf('=');
  if (separator <= 0) return;
  final name = _canonicalHeaderName(value.substring(0, separator));
  final headerValue = value.substring(separator + 1).trim();
  if (name != null && _safeHeaderValue(headerValue)) {
    headers[name] = headerValue;
  }
}

void _applyExtHttp(Map<String, String> headers, String line) {
  final value = line.substring(line.indexOf(':') + 1).trim();
  try {
    final decoded = jsonDecode(value);
    if (decoded is Map) {
      for (final entry in decoded.entries) {
        final name = _canonicalHeaderName(entry.key.toString());
        final headerValue = entry.value?.toString().trim() ?? '';
        if (name != null && _safeHeaderValue(headerValue)) {
          headers[name] = headerValue;
        }
      }
    }
  } catch (_) {
    // Ignore malformed optional per-channel headers.
  }
}

_StreamUrlParts _splitStreamUrlAndHeaders(String line) {
  final separator = line.indexOf('|');
  if (separator <= 0) return _StreamUrlParts(line.trim(), const {});
  final url = line.substring(0, separator).trim();
  final headers = <String, String>{};
  for (final pair in line.substring(separator + 1).split('&')) {
    final equals = pair.indexOf('=');
    if (equals <= 0) continue;
    final rawName = Uri.decodeQueryComponent(pair.substring(0, equals));
    final rawValue = Uri.decodeQueryComponent(pair.substring(equals + 1));
    final name = _canonicalHeaderName(rawName);
    if (name != null && _safeHeaderValue(rawValue)) headers[name] = rawValue;
  }
  return _StreamUrlParts(url, headers);
}

Uri? _resolvePublicUri(String value, Uri baseUri, SourceUriPolicy policy) {
  final text = value.trim();
  if (text.isEmpty) return null;
  try {
    final uri = baseUri.resolve(text);
    return policy.isAllowed(uri) ? uri : null;
  } catch (_) {
    return null;
  }
}

String? _safeOptionalHttpUrl(
  String? value,
  Uri baseUri,
  SourceUriPolicy policy,
) {
  if (value == null || value.trim().isEmpty) return null;
  return _resolvePublicUri(value, baseUri, policy)?.toString();
}

Map<String, String> _sanitizeHeaders(Map<String, String> headers) {
  final result = <String, String>{};
  for (final entry in headers.entries) {
    final name = _canonicalHeaderName(entry.key);
    final value = entry.value.trim();
    if (name != null && _safeHeaderValue(value)) result[name] = value;
  }
  return result;
}

Map<String, String> _sourceRedirectHeaders(Map<String, String> headers) {
  const safeAcrossOrigins = {
    'accept',
    'accept-language',
    'accept-encoding',
    'user-agent',
  };
  return {
    for (final entry in headers.entries)
      if (safeAcrossOrigins.contains(entry.key.toLowerCase()))
        entry.key: entry.value,
  };
}

Map<String, String> _sourceHeadersForStream(VideoSource source, Uri streamUri) {
  final headers = _sanitizeHeaders(source.headers);
  final configuredUri = _configuredSourceUri(source);
  if (configuredUri != null && configuredUri.origin == streamUri.origin) {
    return headers;
  }
  return _sourceRedirectHeaders(headers);
}

Uri? _configuredSourceUri(VideoSource source) {
  final value = source.importUrl.trim().isNotEmpty
      ? source.importUrl.trim()
      : source.baseUrl.trim();
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasAuthority ||
      (uri.scheme.toLowerCase() != 'http' &&
          uri.scheme.toLowerCase() != 'https')) {
    return null;
  }
  return uri;
}

String? _canonicalHeaderName(String value) {
  final normalized = value.trim().toLowerCase().replaceAll('_', '-');
  if (normalized.isEmpty ||
      !RegExp(r'^[a-z0-9-]+$').hasMatch(normalized) ||
      const {
        'host',
        'content-length',
        'connection',
        'transfer-encoding',
      }.contains(normalized)) {
    return null;
  }
  return switch (normalized) {
    'http-referrer' || 'referrer' || 'referer' => 'Referer',
    'http-user-agent' || 'user-agent' => 'User-Agent',
    'authorization' => 'Authorization',
    'cookie' => 'Cookie',
    'origin' => 'Origin',
    'accept' => 'Accept',
    'range' => 'Range',
    _ =>
      normalized
          .split('-')
          .map(
            (part) => part.isEmpty
                ? part
                : '${part[0].toUpperCase()}${part.substring(1)}',
          )
          .join('-'),
  };
}

bool _safeHeaderValue(String value) {
  return value.isNotEmpty && !value.contains('\r') && !value.contains('\n');
}

String _formatForStreamUri(Uri uri) {
  final text = uri.toString().toLowerCase();
  if (text.contains('.m3u8') || text.contains('type=m3u8')) return 'HLS';
  if (text.contains('.mp4')) return 'MP4';
  if (text.contains('.webm')) return 'WebM';
  if (text.contains('.flv')) return 'FLV';
  if (text.contains('.ts')) return 'MPEG-TS';
  return '直播流';
}

String _m3uChannelIdentity({
  required String sourceId,
  required String tvgId,
  required String name,
  required String group,
}) {
  final normalizedTvgId = _normalizeSearchText(tvgId);
  final normalizedName = _normalizeSearchText(name);
  final normalizedGroup = _normalizeSearchText(group);
  return '$sourceId|tvg:$normalizedTvgId|name:$normalizedName|'
      'group:$normalizedGroup';
}

final RegExp _searchTextStripPattern = RegExp(
  r'[\s\p{P}\p{S}]+',
  unicode: true,
);

// Printable ASCII and basic Han account for most playlist titles. Keep the
// Unicode categories for every other script, control character and symbol.
final _basicLabel = RegExp(r'^[\x20-\x7e\u4e00-\u9fff]*$');
final _basicStrip = RegExp(r'[^a-z0-9\u4e00-\u9fff]+');

String _normalizeSearchText(String value) {
  final lower = value.trim().toLowerCase();
  final strip = _basicLabel.hasMatch(lower)
      ? _basicStrip
      : _searchTextStripPattern;
  return lower.replaceAll(strip, '');
}

_ValidatedMagnet? _validatedMagnet(String? value) {
  if (value == null || value.trim().isEmpty) return null;
  final uri = Uri.tryParse(value.trim());
  if (uri == null || uri.scheme.toLowerCase() != 'magnet') return null;
  String? xt;
  for (final entry in uri.queryParametersAll.entries) {
    if (entry.key.toLowerCase() == 'xt' && entry.value.isNotEmpty) {
      xt = entry.value.first;
      break;
    }
  }
  final match = RegExp(
    r'^urn:btih:([A-Fa-f0-9]{40}|[A-Za-z2-7]{32})$',
  ).firstMatch(xt ?? '');
  if (match == null) return null;
  return _ValidatedMagnet(uri, match.group(1)!.toLowerCase());
}

Uri? _safeDmhyDetailUri(String? value, Uri searchUri, SourceUriPolicy policy) {
  if (value == null || value.trim().isEmpty) return null;
  try {
    final uri = searchUri.resolve(value.trim());
    return policy.isAllowed(uri, allowedHosts: DmhySearchParser.allowedHosts)
        ? uri
        : null;
  } catch (_) {
    return null;
  }
}

String _cleanDomText(dom.Element? element) {
  return element?.text.replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
}

DateTime? _dmhyDate(String value) {
  final match = RegExp(
    r'(\d{4})/(\d{1,2})/(\d{1,2})\s+(\d{1,2}):(\d{1,2})',
  ).firstMatch(value);
  if (match == null) return null;
  return DateTime(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
    int.parse(match.group(4)!),
    int.parse(match.group(5)!),
  );
}

int? _nullableCount(String value) {
  final match = RegExp(r'\d+').firstMatch(value.replaceAll(',', ''));
  return match == null ? null : int.tryParse(match.group(0)!);
}

String _decodeText(Uint8List bytes) {
  var offset = 0;
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    offset = 3;
  }
  return utf8.decode(bytes.sublist(offset), allowMalformed: true);
}

String _stripBom(String value) {
  return value.replaceFirst(RegExp(r'^\s*\uFEFF'), '');
}

bool _isRedirect(int statusCode) {
  return const {301, 302, 303, 307, 308}.contains(statusCode);
}

Future<void> _cancelResponse(http.StreamedResponse response) async {
  final subscription = response.stream.listen(null);
  await subscription.cancel();
}

String _safeErrorMessage(Object error) {
  if (error is SourceAdapterException) return error.message;
  if (error is TimeoutException) return '数据源请求超时。';
  if (error is FormatException || error is ArgumentError) {
    return '数据源内容格式不正确。';
  }
  if (error is http.ClientException) return '数据源网络请求失败。';
  return '数据源读取失败。';
}

String _normalizedHost(String host) {
  return host.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
}

String? _blankToNull(String value) {
  final text = value.trim();
  return text.isEmpty ? null : text;
}

String _stableToken(String value) {
  return stableDigest(
    'source-item|$stableIdentityVersion|$value',
  ).substring(0, 32);
}
