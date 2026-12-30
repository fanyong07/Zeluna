import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/reviewed_hls.dart';
import '../domain/route_ad_risk.dart';
import '../domain/episode_matching.dart';
import '../playback/catalog_short_clip.dart';
import '../playback/live_action_routes.dart';
import '../domain/client_media_resolver.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_playback_resolver.dart';
import '../rules/rule_plugin_repository.dart';
import 'playback_backend_endpoint.dart';
import 'playback_source_repository.dart';

/// One cursor per logical expanded scan. A late subscriber starts at zero
/// even if a different viewer has already received the current snapshot.
final class PlaybackScanProgress {
  PlaybackScanProgress([this.revision = 0]) : earlyProbe = false;
  PlaybackScanProgress.early([this.revision = 0]) : earlyProbe = true;

  final bool earlyProbe;

  // null means no authoritative statement about provisional results. An
  // empty snapshot, in contrast, can retire the last in-flight candidate.
  Set<PlaybackLine>? provisional;

  int revision;
  bool pending = false;
}

class ZelunaBackendPlaybackRepository extends PlaybackSourceRepository {
  ZelunaBackendPlaybackRepository({
    required String baseUrl,
    http.Client? client,
    this.service = NetworkServiceKind.officialPlaybackBackend,
    this.allowInsecureSelfHosted = false,
    this.requestTimeout = const Duration(seconds: 18),
  }) : assert(
         service == NetworkServiceKind.officialPlaybackBackend ||
             service == NetworkServiceKind.selfHostedPlaybackBackend,
       ),
       _baseUri = normalizeBaseUrl(
         baseUrl,
         service: service,
         allowInsecureSelfHosted: allowInsecureSelfHosted,
       ),
       _client = createNetworkHttpClient(
         NetworkRequestPolicy.forService(
           service,
           allowInsecureSelfHosted: allowInsecureSelfHosted,
         ),
         borrowed: client,
       );

  final Uri? _baseUri;
  final http.Client _client;
  final NetworkServiceKind service;
  final bool allowInsecureSelfHosted;
  final Duration requestTimeout;

  bool get isConfigured => _baseUri != null;

  static const normalizeBaseUrl = PlaybackBackendEndpoint.normalizeBaseUrl;

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    PlaybackScanProgress? progress,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (_baseUri == null || cancellationToken?.isCancelled == true) {
      return const [];
    }
    final stableId = _stableSubjectId(subject);
    if (stableId == null) return const [];
    if (!expandAll || service != NetworkServiceKind.officialPlaybackBackend) {
      progress = null;
    }
    final contentType = subjectContentTypeOf(subject);
    final season = playbackEpisodeSeason(subject, episode, type: contentType);
    final relative = episode.seasonEpisodeNumber;
    final hasRelative =
        relative != null &&
        relative > 0 &&
        relative != episode.number &&
        contentType != SubjectContentType.movie;
    final animation = usesAnimationSources(subject);
    final askEarly = progress?.earlyProbe == true && animation;
    progress?.provisional = null;
    final query = {
      if (askEarly) 'early_probe': '1',
      if (progress != null) 'progress_since': '${progress.revision}',
      if (hasRelative) 'season_episode': '$relative',
      if (season != null) 'season_number': '$season',
      'episode': '${episode.number}',
      'title': subject.title,
      'original_title': subject.originalTitle,
      'content_type': contentType.apiName,
      if (subject.year != '未知') 'year': subject.year,
    };
    Uri playbackUri({bool quick = false}) => _endpoint([
      'api',
      'v3',
      quick ? 'quick-playback' : 'playback',
      stableId,
    ], query: query);
    try {
      var uri = playbackUri(quick: !expandAll);
      var response = await _getPlayback(uri, cancellationToken);
      // Keep new clients compatible while an older backend is being rolled
      // forward. A real quick response (including an empty list) is final.
      if (!expandAll &&
          (response.statusCode == 404 || response.statusCode == 405) &&
          cancellationToken?.isCancelled != true) {
        uri = playbackUri();
        response = await _getPlayback(uri, cancellationToken);
      }
      if (response.statusCode != 200 ||
          cancellationToken?.isCancelled == true) {
        return const [];
      }
      bool wrongSeason(http.Response result) {
        final receipt = result.headers['x-zeluna-season-number'];
        return query['season_number'] != null &&
            receipt != null &&
            receipt.trim() != query['season_number'];
      }

      if (wrongSeason(response)) return const [];
      // Filter even legacy caches before the episode-miss decision. A CDN
      // host or a displayed tag alone cannot identify a provider.
      List<dynamic> eligibleRows(http.Response response) {
        final rows = _responseItems(response);
        if (animation && season == null) return rows;
        return rows.where((row) {
          if (row is! Map) return true;
          if (!animation && _animeMirror(row)) return false;
          if (season == null) return true;
          final value = row['season_number'];
          if (value != null && value != '') {
            final declared = _nonNegativeInt(value);
            if (declared != 0 && declared != season) return false;
          }
          final label = row['title'];
          if (label is! String) return true;
          final named = seasonNumberInLabel(label);
          return named == null || named == season;
        }).toList();
      }

      var items = eligibleRows(response);
      final pendingScan = response.headers['x-zeluna-discovery'] == 'pending';
      final snapshot =
          askEarly && response.headers['x-zeluna-early-probe'] == 'snapshot'
          ? <PlaybackLine>{}
          : null;
      if (progress != null) {
        final revision = int.tryParse(
          response.headers['x-zeluna-progress'] ?? '',
        );
        if (revision != null && revision > 0) progress.revision = revision;
        progress.pending = pendingScan;
      }
      // Legacy servers ignore season_episode. Retry only confirmed episode-miss
      // sources (source-scoped), never during a pending scan, and never delay
      // quick first-play when an absolute-episode route is already playable.
      final legacyMissSources =
          hasRelative &&
              response.headers['x-zeluna-season-number'] == null &&
              response.headers['x-zeluna-season-episode'] == null &&
              !pendingScan &&
              cancellationToken?.isCancelled != true
          ? _legacyEpisodeMissSources(items, expandAll: expandAll)
          : const <String>{};
      if (legacyMissSources.isNotEmpty) {
        final next = uri.replace(
          queryParameters: {...query, 'episode': '$relative'}
            ..remove('season_episode')
            ..remove('early_probe')
            ..remove('progress_since'),
        );
        try {
          final fallback = await _getPlayback(next, cancellationToken);
          if (cancellationToken?.isCancelled == true) return const [];
          if (fallback.statusCode == 200 && !wrongSeason(fallback)) {
            final recovered = eligibleRows(fallback);
            final hits = recovered
                .whereType<Map>()
                .where(
                  (r) =>
                      legacyMissSources.contains(_routeSource(r)) &&
                      ((r['url']?.toString().trim().isNotEmpty == true &&
                              (r['available'] != false ||
                                  r['status'] == 'client_probe_required')) ||
                          r['status'] == 'client_resolver_required'),
                )
                .toList();
            final replaced = hits.map(_routeSource).toSet();
            items = [
              ...items.where(
                (r) => r is! Map || !replaced.contains(_routeSource(r)),
              ),
              ...hits,
            ];
          }
        } on TimeoutException {
          /* Keep the original miss. */
        } on http.ClientException {
          /* Keep the original miss. */
        } on FormatException {
          /* Keep the original miss. */
        }
      }
      if (cancellationToken?.isCancelled == true) return const [];
      final catalog = !const {
        'direct',
        'peertube',
        'archive',
        'commons',
        'live',
      }.contains(subject.source.toLowerCase().split(':').first);
      final episodeKey = stableEpisodeKey(
        subjectKey: stableId,
        normalizedNumber: episode.number,
      );
      final runtime = catalog ? episode.catalogRuntime : null;
      final lines = <PlaybackLine>[];
      for (final (index, row, _) in _byScore(items)) {
        final line = _decodeLine(
          row,
          index,
          stableId: stableId,
          episode: episode,
          episodeKey: episodeKey,
          runtime: runtime,
          pendingScan: pendingScan,
          acceptEarly: snapshot != null && pendingScan,
          subject: subject,
        );
        if (line == null) continue;
        lines.add(line);
        if (row['early_probe'] == true) snapshot!.add(line);
      }
      progress?.provisional = snapshot;
      return lines;
    } on TimeoutException {
      return const [];
    } on http.ClientException {
      return const [];
    } on NetworkSecurityException {
      return const [];
    } on FormatException {
      return const [];
    }
  }

  Future<http.Response> _getPlayback(
    Uri uri,
    RulePlaybackCancellationToken? token,
  ) async {
    final abort = Completer<void>();
    void cancel() {
      if (!abort.isCompleted) abort.complete();
    }

    final unregister = token?.register(cancel);
    try {
      final request = http.AbortableRequest(
        'GET',
        uri,
        abortTrigger: abort.future,
      );
      return await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(
            requestTimeout,
            onTimeout: () {
              cancel();
              throw TimeoutException('Playback lookup timed out');
            },
          );
    } finally {
      unregister?.call();
    }
  }

  /// Returns static protocol metadata only. No source search runs on the VPS.
  Future<Map<String, dynamic>> localSourceDescriptor(String inventoryId) async {
    if (_baseUri == null || !_registered.hasMatch(inventoryId)) {
      throw StateError('此来源暂不支持本机查询');
    }
    final response = await _client
        .get(_endpoint(['api', 'v3', 'playback-source', inventoryId]))
        .timeout(requestTimeout);
    if (response.statusCode != 200) throw StateError('此来源暂不支持本机查询');
    final descriptor = jsonDecode(utf8.decode(response.bodyBytes));
    if (descriptor is! Map ||
        descriptor['inventory_source_id'] != inventoryId ||
        descriptor['protocol'] != 'maccms-json') {
      throw StateError('本机查询配置不正确');
    }
    return descriptor.cast<String, dynamic>();
  }

  Uri _endpoint(List<String> segments, {Map<String, String>? query}) {
    final base = _baseUri!;
    final baseSegments = base.pathSegments.where((item) => item.isNotEmpty);
    return base.replace(
      pathSegments: [...baseSegments, ...segments],
      queryParameters: query,
    );
  }

  void dispose() => _client.close();
}

final _registered = RegExp(r'^registered:[a-f0-9]{24}$');

/// A missing score ranks below every numeric score. Ties retain the backend
/// order and the original index remains the fallback display number.
List<(int, Map, int?)> _byScore(List<dynamic> items) =>
    [
      for (final (i, row) in items.indexed)
        if (row is Map) (i, row, _nullableInt(row['score'])),
    ]..sort((a, b) {
      final order = switch ((a.$3, b.$3)) {
        (int x, int y) => y.compareTo(x),
        (null, null) => 0,
        (null, _) => 1,
        _ => -1,
      };
      return order == 0 ? a.$1.compareTo(b.$1) : order;
    });

PlaybackLine? _decodeLine(
  Map json,
  int index, {
  required String stableId,
  required AnimeEpisode episode,
  required String episodeKey,
  required String? runtime,
  required bool pendingScan,
  required bool acceptEarly,
  required AnimeSubject subject,
}) {
  // The backend aggregates hosted rules and may still contain a
  // specialty/adult provider while its inventory is being rolled over.
  // Apply the same centralized policy as managed rules before exposing
  // any line to autoplay or the normal route list.
  if (isSpecialtyAdultProvider(
    json['provider_id']?.toString() ?? '',
    json['provider_name']?.toString() ?? '',
    json['source_name']?.toString() ?? json['source']?.toString() ?? '',
    json['url']?.toString(),
  )) {
    return null;
  }
  final inventoryEntry = json['source_inventory_entry'] == true;
  final rawUrl = inventoryEntry ? '' : json['url']?.toString().trim() ?? '';
  final clientResolver =
      inventoryEntry ||
          json['status'] != 'client_resolver_required' ||
          rawUrl.isNotEmpty ||
          json['available'] != false
      ? null
      : ClientMediaResolverDescriptor.fromJson(json['client_resolver']);
  final url = _decodeAniChUrl(rawUrl);
  final mediaUri = Uri.tryParse(url);
  if (mediaUri != null && _isObviousPlaybackPageUri(mediaUri)) {
    return null;
  }
  final validMediaUrl =
      mediaUri != null &&
      mediaUri.hasAuthority &&
      (mediaUri.scheme == 'http' || mediaUri.scheme == 'https');
  final sizeBytes = _nonNegativeInt(json['size_bytes'] ?? json['sizeBytes']);
  final estimated =
      _nullableBool(json['size_estimated'] ?? json['sizeEstimated']) ?? false;
  final isLive = _nullableBool(json['is_live'] ?? json['isLive']);
  final live = isLive ?? false;
  final catalog = runtime != null;
  final format = json['format']?.toString().trim() ?? 'auto';
  final measuredSeconds = num.tryParse(
    '${json['duration_seconds'] ?? json['durationSeconds']}',
  );
  // Some otherwise verified movie files are extracts. They can go
  // straight to the decoder without another client-side probe.
  final incomplete =
      catalog &&
      !live &&
      validMediaUrl &&
      (isLive == false ||
          format.toLowerCase() == 'mp4' ||
          format == 'auto' && mediaUri.path.toLowerCase().endsWith('.mp4')) &&
      incompleteCatalogEpisode(runtime, measuredSeconds);
  final shortClip =
      catalog &&
      validMediaUrl &&
      catalogShortClip(
        mediaUri,
        format: format,
        bytes: sizeBytes,
        estimated: estimated,
        seconds: measuredSeconds,
        live: live,
        catalog: true,
      );
  final hasPlayableUrl = validMediaUrl && !shortClip && !incomplete;
  final status = json['status']?.toString().trim().toLowerCase() ?? '';
  final requiresClientProbe =
      (status == 'client_probe_required' && hasPlayableUrl) ||
      clientResolver != null;
  final serverVerified =
      hasPlayableUrl &&
      (status == 'server_verified' ||
          status == 'playable' ||
          (status.isEmpty && json['available'] != false));
  final available = serverVerified && json['available'] != false;
  if (!inventoryEntry && json['available'] != false && !validMediaUrl) {
    return null;
  }
  final expiresAt = inventoryEntry ? null : _epochDateTime(json['expires_at']);
  if (expiresAt != null &&
      expiresAt.isBefore(DateTime.now().add(const Duration(seconds: 15)))) {
    return null;
  }
  String text(String field, [int maxLength = 200]) =>
      _trustedServerText(json[field], maxLength: maxLength);
  final source = json['source']?.toString().trim() ?? '';
  final tag = text('tag', 80);
  final animeMirror = _animeMirror(json);
  // Only the expanded anime catalogue opts into the compact public name.
  // Keep the original tag for request identity, preferences and diagnostics.
  final policyMirror = animeMirror && usesAnimePlaybackPolicy(subject);
  final contentType = subjectContentTypeOf(subject);
  final animeEpisode = policyMirror && contentType == SubjectContentType.anime;
  final animeFeature = policyMirror && contentType == SubjectContentType.movie;
  final rawProvider = text('provider_id');
  // The catalogue and origin qualify the row. A known short code only
  // translates its display name, never its playback identity or trust.
  final mirrorLabel =
      (animeEpisode || animeFeature) &&
          json['origin_kind'] == 'anime_mirror' &&
          !PlaybackLine.isPublicRouteTag(tag)
      ? PlaybackLine.expandedAnimeLabel(tag) ??
            (tag.isEmpty
                ? PlaybackLine.expandedAnimeLabel(rawProvider)
                : null) ??
            (tag.isEmpty && rawProvider.isEmpty
                ? PlaybackLine.expandedAnimeLabel(source)
                : null)
      : null;
  final sourceHost = _trustedServerText(
    json['source_host'] ?? json['origin_host'] ?? json['delivery_host'],
    maxLength: 253,
  );
  final sourceAddress = _trustedServerText(
    json['source_address'] ?? json['origin_url'] ?? json['source_url'],
    maxLength: 2048,
  );
  final headers = <String, String>{};
  final rawHeaders = json['headers'];
  if (!inventoryEntry && rawHeaders is Map) {
    for (final entry in rawHeaders.entries) {
      final name = entry.key.toString().trim();
      final value = entry.value?.toString().trim() ?? '';
      if (name.isNotEmpty && value.isNotEmpty) headers[name] = value;
    }
  }
  final early = json['early_probe'] == true;
  if (json['early_probe'] != null && json['early_probe'] is! bool) {
    return null;
  }
  if (early &&
      (!acceptEarly ||
          !animeMirror ||
          !hasPlayableUrl ||
          live ||
          (json['expires_at'] != null && expiresAt == null) ||
          (rawHeaders != null &&
              (rawHeaders is! Map || rawHeaders.isNotEmpty)) ||
          inventoryEntry ||
          !requiresClientProbe ||
          json['quick'] != true ||
          json['available'] != false ||
          json['discovery_pending'] != true ||
          json['client_resolver'] != null)) {
    return null;
  }
  final cached = json['cached'] == true;
  final stale = json['stale'] == true;
  final rawCacheState = json['cache_state']?.toString().trim() ?? '';
  // A legacy cached playlist has no paired fingerprint. Only recheck
  // the relevant clock, never mark the clock or the provider as bad.
  final needsIdentity =
      available &&
      catalog &&
      !live &&
      clientResolver == null &&
      ReviewedHls.needsCheck(measuredSeconds) &&
      ReviewedHls.hasConflictFor(stableId) &&
      const {'hls', 'm3u8'}.contains(format.toLowerCase());
  final digest = needsIdentity && !stale && rawCacheState != 'stale'
      ? json['hls_content_sha256']
      : null;
  final reviewed = ReviewedHls.byContent(digest);
  final recheckMedia = needsIdentity && reviewed == null;
  // The scan is incomplete and its cached media can be stale at the
  // same time. Keep polling without losing the device recheck.
  final pending = pendingScan || json['discovery_pending'] == true;
  final recheckStale =
      pending && serverVerified && (stale || rawCacheState == 'stale');
  final cacheState = pending
      ? 'partial'
      : rawCacheState.isNotEmpty
      ? rawCacheState
      : stale
      ? 'stale'
      : cached
      ? 'fresh'
      : 'cold';
  // A full refresh may add the catalogue's generic name to a quick
  // result. It is not a different source slot. Keep a real source name,
  // and leave the request, header and verification checks intact.
  final rawSourceName = text('source_name');
  final originalTag = tag.isNotEmpty
      ? tag
      : mirrorLabel != null
      ? rawProvider
      : '';
  final sourceName =
      (animeEpisode || animeFeature) &&
          originalTag.isNotEmpty &&
          originalTag == rawProvider &&
          (PlaybackLine.isPublicRouteTag(originalTag) || mirrorLabel != null) &&
          const {'聚合线路', 'anich'}.contains(rawSourceName.toLowerCase())
      ? originalTag
      : rawSourceName;
  final title = json['title']?.toString().trim() ?? '';
  final message = json['message']?.toString().trim() ?? '';
  final route = hasPlayableUrl || clientResolver != null;
  final diagnosticStatus = PlaybackDiscoveryStatus.fromServer(
    json[route ? 'route_status' : 'diagnostic_status'] ?? status,
    inventory: inventoryEntry,
  );
  final inventoryId = text('inventory_source_id', 64);
  final sourceInventoryId = _registered.hasMatch(inventoryId)
      ? inventoryId
      : '';
  final discoveryElapsedMs = _nullableInt(json['elapsed_ms']);
  final sourceLatencyMs = _nonNegativeInt(
    json['source_latency_ms'] ?? json['sourceLatencyMs'],
  );
  final startupLatencyMs = _nonNegativeInt(
    json['startup_latency_ms'] ?? json['startupLatencyMs'],
  );
  final videoWidth = _nonNegativeInt(
    json['video_width'] ?? json['videoWidth'] ?? json['width'],
  );
  final videoHeight = _nonNegativeInt(
    json['video_height'] ?? json['videoHeight'] ?? json['height'],
  );
  final bitrate = _nonNegativeInt(json['bitrate'] ?? json['bitrate_bps']);
  final codecs = _metadataCodecs(json['codecs']);
  final startupProfile = _startupProfileFromJson(json['startup_profile']);
  final serverProviderId = rawProvider;
  final serverProviderName = text('provider_name');
  final serverLineId = text('line_id');
  final parts = source.split(':');
  final site = parts.length >= 2 ? parts[1].trim() : '';
  final providerId = serverProviderId.isNotEmpty
      ? serverProviderId
      : tag.isNotEmpty
      ? tag
      : site.isEmpty
      ? 'zeluna:$stableId'
      : 'zeluna:site:$site';
  final lineId = clientResolver != null
      ? 'client-resolver:${stableDigest('$providerId|$episodeKey|$serverLineId|${clientResolver.ruleId}|${clientResolver.pageUrl}')}'
      : serverLineId.isNotEmpty
      ? serverLineId
      : hasPlayableUrl
      ? stablePlaybackLineKey(
          providerId: providerId,
          episodeKey: episodeKey,
          uri: url,
          headers: headers,
        )
      : 'line:$stableIdentityVersion:${stableDigest(sourceInventoryId.isNotEmpty ? 'registered-placeholder|$sourceInventoryId|$episodeKey' : 'placeholder|$providerId|$episodeKey|$source|${json['title'] ?? ''}|$status')}';
  return PlaybackLine(
    id: sourceInventoryId.isNotEmpty && hasPlayableUrl
        ? 'registered-route:${stableDigest('$sourceInventoryId|$lineId')}'
        : lineId,
    episodeId: episode.id,
    catalogRuntime: runtime ?? '',
    managedLiveAction: !animeMirror && usesLiveActionRoutes(subject),
    seriesEpisodeCounts: animeMirror
        ? null
        : seriesEpisodeCounts(subject, json['series_episode_count']),
    providerId: providerId,
    providerName:
        mirrorLabel ??
        (animeMirror && PlaybackLine.isPublicRouteTag(tag)
            ? tag
            : serverProviderName.isNotEmpty
            ? serverProviderName
            : tag.isNotEmpty
            ? tag
            : _providerName(
                parts.length >= 2
                    ? site
                    : source.isEmpty
                    ? 'Zeluna'
                    : source,
              )),
    title: title.isNotEmpty ? title : '聚合线路${index + 1}',
    quality: json['quality']?.toString().trim() ?? '',
    format: format,
    url: hasPlayableUrl ? url : null,
    clientResolver: clientResolver,
    headers: Map<String, String>.unmodifiable(headers),
    latency: startupLatencyMs != null && startupLatencyMs > 0
        ? Duration(milliseconds: startupLatencyMs)
        : sourceLatencyMs != null && sourceLatencyMs > 0
        ? Duration(milliseconds: sourceLatencyMs)
        : null,
    sizeBytes: sizeBytes,
    sizeEstimated: sizeBytes != null && estimated,
    videoWidth: videoWidth,
    videoHeight: videoHeight,
    bitrate: bitrate,
    codecs: codecs.isEmpty ? null : codecs,
    isLive: live,
    adaptive: _nullableBool(json['adaptive']) ?? false,
    // Server-verified lines crossed the trusted backend boundary.
    // Candidate-only lines must repeat public-address, manifest and
    // first-segment validation from the user's own network.
    publicHttpOnly: requiresClientProbe || recheckMedia,
    serverVerified: serverVerified && !recheckMedia,
    animeStationPromotion:
        animeEpisode &&
        serverVerified &&
        !live &&
        !estimated &&
        format.toLowerCase() == 'mp4' &&
        RouteAdRisk.isReviewedAnimePromotion(
          subject: stableId,
          episode: episode.number,
          bytes: sizeBytes,
          seconds: measuredSeconds?.toDouble(),
        ),
    reviewedHls: reviewed,
    vodSeconds:
        serverVerified &&
            !live &&
            measuredSeconds != null &&
            measuredSeconds.isFinite &&
            measuredSeconds > 0
        ? measuredSeconds.toDouble()
        : null,
    requiresClientProbe: requiresClientProbe || recheckStale || recheckMedia,
    startupProfile: startupProfile,
    cacheState: cacheState,
    sourceErrorCategory: shortClip
        ? 'short_clip'
        : incomplete
        ? 'incomplete_episode'
        : json['error_category']?.toString().trim() ?? '',
    sourceName: sourceName.isNotEmpty
        ? sourceName
        : originalTag.isNotEmpty
        ? originalTag
        : sourceHost.isNotEmpty
        ? sourceHost
        : site,
    sourceAddress: sourceAddress,
    sourceInventoryId: sourceInventoryId,
    animeMirror: animeMirror,
    animeEpisodeMirror: animeEpisode,
    animeFeatureMirror: animeFeature,
    clientQuerySupported: json['client_query_supported'] == true,
    queryLocation:
        const {'vps', 'hybrid', 'local'}.contains(json['query_location'])
        ? json['query_location'].toString()
        : '',
    diagnosticStatus: shortClip || incomplete
        ? PlaybackDiscoveryStatus.routeUnavailable
        : diagnosticStatus,
    queried: inventoryEntry ? false : _nullableBool(json['queried']),
    aliasesAttempted: _nullableInt(json['aliases_attempted']),
    searchHitCount: _nullableInt(json['search_hit_count']),
    bestMatchScore: _nullableInt(json['best_match_score']),
    matched: inventoryEntry ? null : _nullableBool(json['matched']),
    episodeFound: inventoryEntry ? null : _nullableBool(json['episode_found']),
    discoveryElapsed: discoveryElapsedMs == null
        ? null
        : Duration(milliseconds: discoveryElapsedMs),
    expiresAt: expiresAt,
    available: available && !recheckMedia,
    message: shortClip
        ? catalogShortClipMessage
        : incomplete
        ? incompleteEpisodeMessage
        : available && !recheckMedia
        ? _playableLineMessage(stale, cached)
        : clientResolver != null
        ? '已找到本集章节，正在本机解析媒体'
        : requiresClientProbe || recheckMedia
        ? '正在用你的网络确认是否可播'
        : message.isNotEmpty
        ? message
        : '暂时没有可播放的线路',
  );
}

List<dynamic> _responseItems(http.Response response) =>
    switch (jsonDecode(utf8.decode(response.bodyBytes))) {
      final List rows ||
      {'lines': final List rows} ||
      {'data': final List rows} => rows,
      _ => throw const FormatException('Expected a playback inventory.'),
    };

String _routeSource(Map item) =>
    (item['inventory_source_id'] ?? item['source'] ?? item['provider_id'] ?? '')
        .toString();
bool _animeMirror(Map<Object?, Object?> row) {
  for (final field in const ['catalog_source', 'provider_id', 'source']) {
    final id = row[field]?.toString().trim().toLowerCase() ?? '';
    if (id == '聚合线路' ||
        id == 'anich' ||
        id == 'crawler.anich' ||
        id == 'crawler:anich' ||
        id == 'zeluna:anich' ||
        id.startsWith('crawler:anich:') ||
        id.startsWith('crawler.anich:')) {
      return true;
    }
  }
  return false;
}

Set<String> _legacyEpisodeMissSources(
  List<dynamic> items, {
  required bool expandAll,
}) {
  final misses = <String>{};
  final other = <String>{};
  for (final row in items.whereType<Map>()) {
    if (row['source_inventory_entry'] == true) continue;
    if (row['discovery_pending'] == true) return const {};
    final available = row['available'] == true;
    final hasUrl = row['url']?.toString().trim().isNotEmpty ?? false;
    if (!expandAll && available && hasUrl) return const {};
    final source = _routeSource(row);
    if (source.isEmpty) continue;
    final missing =
        !available &&
        !hasUrl &&
        const {
          PlaybackDiscoveryStatus.matchedNoEpisode,
          'missing_episode',
        }.contains(row['diagnostic_status'] ?? row['status']);
    (missing ? misses : other).add(source);
  }
  return misses..removeAll(other);
}

String _playableLineMessage(bool stale, bool cached) {
  if (stale) return '来自可用缓存，正在后台更新线路';
  if (cached) return '来自在线服务（已缓存）';
  return '在线服务已确认可播';
}

String _decodeAniChUrl(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.contains('://')) return trimmed;
  if (trimmed.length < 5) return trimmed;
  try {
    final normalized = base64.normalize(
      trimmed.substring(0, 3) + trimmed.substring(4),
    );
    final decoded = utf8.decode(base64.decode(normalized));
    return decoded.trim();
  } catch (_) {
    return trimmed;
  }
}

String _startupProfileFromJson(Object? value) {
  return switch (value?.toString().trim().toLowerCase()) {
    PlaybackStartupProfile.hls => PlaybackStartupProfile.hls,
    PlaybackStartupProfile.mp4FastStart => PlaybackStartupProfile.mp4FastStart,
    PlaybackStartupProfile.mp4TailMoov => PlaybackStartupProfile.mp4TailMoov,
    _ => PlaybackStartupProfile.unknown,
  };
}

bool? _nullableBool(Object? value) {
  if (value is bool) return value;
  return switch (value?.toString().trim().toLowerCase()) {
    'true' => true,
    'false' => false,
    _ => null,
  };
}

int? _nullableInt(Object? value) {
  if (value == null) return null;
  return int.tryParse(value.toString());
}

// JSON numbers may arrive as integral doubles or decimal strings. Reject
// fractions, booleans, negatives and values beyond the cross-platform JSON
// integer range rather than truncating or overflowing them into real metadata.
int? _nonNegativeInt(Object? value) {
  const maxJsonInteger = 9007199254740991;
  if (value is bool || value == null) return null;
  if (value is int) {
    return value >= 0 && value <= maxJsonInteger ? value : null;
  }
  if (value is double) {
    if (!value.isFinite || value < 0 || value > maxJsonInteger) return null;
    return value == value.truncateToDouble() ? value.toInt() : null;
  }
  if (value is! String || !RegExp(r'^\d+$').hasMatch(value.trim())) return null;
  final parsed = int.tryParse(value.trim());
  return parsed != null && parsed <= maxJsonInteger ? parsed : null;
}

String _metadataCodecs(Object? value) {
  if (value is List) {
    if (value.any((item) => item is! String)) return '';
    return _trustedServerText(value.join(', '), maxLength: 512);
  }
  return value is String ? _trustedServerText(value, maxLength: 512) : '';
}

DateTime? _epochDateTime(Object? value) {
  final raw = int.tryParse(value?.toString() ?? '');
  if (raw == null || raw <= 0) return null;
  final milliseconds = raw > 10000000000 ? raw : raw * 1000;
  // An out-of-range deadline is unusable. Treat this row as expired.
  final clamped = milliseconds > 8640000000000000 ? 0 : milliseconds;
  return DateTime.fromMillisecondsSinceEpoch(clamped, isUtc: true);
}

bool _isObviousPlaybackPageUri(Uri uri) {
  final path = uri.path.toLowerCase().replaceFirst(RegExp(r'/+$'), '');
  const mediaSuffixes = <String>{
    '.m3u8',
    '.mpd',
    '.mp4',
    '.m4v',
    '.mov',
    '.mkv',
    '.flv',
    '.webm',
  };
  if (mediaSuffixes.any(path.endsWith)) return false;
  if (const <String>{'.html', '.htm', '.shtml', '.xhtml'}.any(path.endsWith)) {
    return true;
  }
  final segments = uri.pathSegments
      .map((segment) => segment.trim().toLowerCase())
      .where((segment) => segment.isNotEmpty)
      .toList(growable: false);
  if (segments.any(const <String>{'embed', 'iframe', 'player'}.contains)) {
    return true;
  }
  final last = segments.isEmpty ? '' : segments.last;
  return last.startsWith('player.') ||
      last.startsWith('player-') ||
      last.startsWith('player_') ||
      last.startsWith('embed.') ||
      last.startsWith('embed-') ||
      last.startsWith('embed_');
}

String? _stableSubjectId(AnimeSubject subject) {
  final source = subject.source.trim().toLowerCase();
  if (source == 'bangumi') {
    return stableSubjectKey(source: source, identifier: subject.id);
  }
  final parts = source.split(':');
  if ((parts.length == 2 || parts.length == 3) && parts.first == 'tmdb') {
    final mediaType = parts[1] == 'series' ? 'tv' : parts[1];
    if (mediaType == 'tv' || mediaType == 'movie') {
      // Both short source labels and full provider labels are valid domain
      // representations. Prefer the canonical key: internal subject IDs may
      // be synthetic and must never replace an explicit TMDB provider ID.
      final canonical = subject.identityKey;
      final match = RegExp('^tmdb:$mediaType:([0-9]+)\$').firstMatch(canonical);
      if (match != null && (int.tryParse(match.group(1)!) ?? 0) > 0) {
        return canonical;
      }
    }
  }
  return null;
}

String _providerName(String site) => site.isEmpty ? '在线服务' : '在线服务 · $site';

String _trustedServerText(Object? value, {required int maxLength}) {
  final text = value?.toString().trim() ?? '';
  if (text.isEmpty || text.length > maxLength) return '';
  if (text.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) return '';
  return text;
}
