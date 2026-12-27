import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/reviewed_hls.dart';
import '../domain/episode_matching.dart';
import '../playback/catalog_short_clip.dart';
import '../domain/client_media_resolver.dart';
import '../domain/subject_content_type.dart';
import '../rules/rule_playback_resolver.dart';
import '../rules/rule_plugin_repository.dart';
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

class ZelunaBackendPlaybackRepository implements PlaybackSourceRepository {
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
       _client = client == null
           ? createNetworkHttpClient(
               NetworkRequestPolicy.forService(
                 service,
                 allowInsecureSelfHosted: allowInsecureSelfHosted,
               ),
             )
           : PolicyHttpClient(
               inner: client,
               ownsInner: false,
               policy: NetworkRequestPolicy.forService(
                 service,
                 allowInsecureSelfHosted: allowInsecureSelfHosted,
               ),
             ),
       _ownsClient = true;

  final Uri? _baseUri;
  final http.Client _client;
  final bool _ownsClient;
  final NetworkServiceKind service;
  final bool allowInsecureSelfHosted;
  final Duration requestTimeout;

  bool get isConfigured => _baseUri != null;

  static Uri? normalizeBaseUrl(
    String value, {
    NetworkServiceKind service = NetworkServiceKind.officialPlaybackBackend,
    bool allowInsecureSelfHosted = false,
  }) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      return null;
    }
    if (service != NetworkServiceKind.officialPlaybackBackend &&
        service != NetworkServiceKind.selfHostedPlaybackBackend) {
      return null;
    }
    try {
      NetworkRequestPolicy.forService(
        service,
        allowInsecureSelfHosted: allowInsecureSelfHosted,
      ).ensureUriAllowed(uri);
    } on NetworkSecurityException {
      return null;
    }
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
  }

  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    return linesForEpisodeMode(
      subject,
      episode,
      cancellationToken: cancellationToken,
    );
  }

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
    return _loadLines(
      stableId,
      subject,
      episode,
      cancellationToken,
      expandAll: expandAll,
      progress:
          expandAll && service == NetworkServiceKind.officialPlaybackBackend
          ? progress
          : null,
    );
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async* {
    final lines = await linesForEpisodeMode(
      subject,
      episode,
      expandAll: true,
      cancellationToken: cancellationToken,
    );
    if (cancellationToken?.isCancelled == true) return;
    yield PlaybackLineLookupUpdate(
      lines: lines,
      completedRules: 1,
      totalRules: 1,
      phase: PlaybackLineLookupPhase.complete,
    );
  }

  Future<List<PlaybackLine>> _loadLines(
    String stableId,
    AnimeSubject subject,
    AnimeEpisode episode,
    RulePlaybackCancellationToken? cancellationToken, {
    required bool expandAll,
    required PlaybackScanProgress? progress,
  }) async {
    if (cancellationToken?.isCancelled == true) return const [];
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
      'content_type': switch (contentType) {
        SubjectContentType.anime => 'anime',
        SubjectContentType.series => 'tv',
        SubjectContentType.movie => 'movie',
      },
      if (subject.year != '未知') 'year': subject.year,
    };
    final primaryUri = _endpoint(
      expandAll
          ? ['api', 'v3', 'playback', stableId]
          : ['api', 'v3', 'quick-playback', stableId],
      query: query,
    );
    try {
      var uri = primaryUri;
      var response = await _getPlayback(uri, cancellationToken);
      // Keep new clients compatible while an older backend is being rolled
      // forward. A real quick response (including an empty list) is final.
      if (!expandAll &&
          (response.statusCode == 404 || response.statusCode == 405) &&
          cancellationToken?.isCancelled != true) {
        uri = _endpoint(['api', 'v3', 'playback', stableId], query: query);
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
      final orderedItems = items.indexed.toList(growable: false)
        ..sort((left, right) {
          final leftScore = _nullableInt(
            left.$2 is Map ? (left.$2 as Map)['score'] : null,
          );
          final rightScore = _nullableInt(
            right.$2 is Map ? (right.$2 as Map)['score'] : null,
          );
          if (leftScore != null && rightScore != null) {
            final scoreOrder = rightScore.compareTo(leftScore);
            if (scoreOrder != 0) return scoreOrder;
          } else if (leftScore != null) {
            return -1;
          } else if (rightScore != null) {
            return 1;
          }
          return left.$1.compareTo(right.$1);
        });
      final lines = <PlaybackLine>[];
      for (final entry in orderedItems) {
        final index = entry.$1;
        final item = entry.$2;
        if (item is! Map) continue;
        final json = item.cast<Object?, Object?>();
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
          continue;
        }
        final inventoryEntry = json['source_inventory_entry'] == true;
        final clientResolver =
            inventoryEntry ||
                json['status'] != 'client_resolver_required' ||
                (json['url']?.toString().trim().isNotEmpty ?? false) ||
                json['available'] != false
            ? null
            : ClientMediaResolverDescriptor.fromJson(json['client_resolver']);
        final rawUrl = inventoryEntry
            ? ''
            : json['url']?.toString().trim() ?? '';
        final url = _decodeAniChUrl(rawUrl);
        final mediaUri = Uri.tryParse(url);
        if (mediaUri != null && _isObviousPlaybackPageUri(mediaUri)) {
          continue;
        }
        final validMediaUrl =
            mediaUri != null &&
            mediaUri.hasAuthority &&
            (mediaUri.scheme == 'http' || mediaUri.scheme == 'https');
        final sizeBytes = _nonNegativeInt(
          json['size_bytes'] ?? json['sizeBytes'],
        );
        final estimated =
            _nullableBool(json['size_estimated'] ?? json['sizeEstimated']) ??
            false;
        final isLive = _nullableBool(json['is_live'] ?? json['isLive']);
        final live = isLive ?? false;
        final catalog = !{
          'direct',
          'peertube',
          'archive',
          'commons',
          'live',
        }.contains(subject.source.toLowerCase().split(':').first);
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
                format == 'auto' &&
                    mediaUri.path.toLowerCase().endsWith('.mp4')) &&
            incompleteCatalogEpisode(episode.catalogRuntime, measuredSeconds);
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
          continue;
        }
        final expiresAt = inventoryEntry
            ? null
            : _epochDateTime(json['expires_at']);
        if (expiresAt != null &&
            expiresAt.isBefore(
              DateTime.now().add(const Duration(seconds: 15)),
            )) {
          continue;
        }
        final source = json['source']?.toString().trim() ?? '';
        final tag = _trustedServerText(json['tag'], maxLength: 80);
        final animeMirror = _animeMirror(json);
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
          continue;
        }
        if (early &&
            (snapshot == null ||
                !pendingScan ||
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
          continue;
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
        final sourceErrorCategory =
            json['error_category']?.toString().trim() ?? '';
        final sourceName = _trustedServerText(
          json['source_name'],
          maxLength: 200,
        );
        var diagnosticStatus = _diagnosticStatusFromJson(
          hasPlayableUrl || clientResolver != null
              ? json['route_status'] ?? status
              : json['diagnostic_status'] ?? status,
        );
        if (inventoryEntry &&
            !const {
              PlaybackDiscoveryStatus.notQueried,
              PlaybackDiscoveryStatus.sourceDisabled,
              PlaybackDiscoveryStatus.candidateUnadmitted,
              PlaybackDiscoveryStatus.compatibilityInactive,
              PlaybackDiscoveryStatus.quarantined,
              PlaybackDiscoveryStatus.retired,
            }.contains(diagnosticStatus)) {
          diagnosticStatus = PlaybackDiscoveryStatus.notQueried;
        }
        final inventoryId = _trustedServerText(
          json['inventory_source_id'],
          maxLength: 64,
        );
        final sourceInventoryId =
            RegExp(r'^registered:[a-f0-9]{24}$').hasMatch(inventoryId)
            ? inventoryId
            : '';
        final queried = inventoryEntry ? false : _nullableBool(json['queried']);
        final aliasesAttempted = _nullableInt(json['aliases_attempted']);
        final searchHitCount = _nullableInt(json['search_hit_count']);
        final bestMatchScore = _nullableInt(json['best_match_score']);
        final matched = inventoryEntry ? null : _nullableBool(json['matched']);
        final episodeFound = inventoryEntry
            ? null
            : _nullableBool(json['episode_found']);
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
        final serverProviderId = _trustedServerText(
          json['provider_id'],
          maxLength: 200,
        );
        final serverProviderName = _trustedServerText(
          json['provider_name'],
          maxLength: 200,
        );
        final serverLineId = _trustedServerText(
          json['line_id'],
          maxLength: 200,
        );
        final providerId = serverProviderId.isNotEmpty
            ? serverProviderId
            : tag.isNotEmpty
            ? tag
            : _providerKey(source, stableId);
        final episodeKey = stableEpisodeKey(
          subjectKey: stableId,
          normalizedNumber: episode.number,
        );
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
        lines.add(
          PlaybackLine(
            id: sourceInventoryId.isNotEmpty && hasPlayableUrl
                ? 'registered-route:${stableDigest('$sourceInventoryId|$lineId')}'
                : lineId,
            episodeId: episode.id,
            catalogRuntime: catalog ? episode.catalogRuntime : '',
            providerId: providerId,
            providerName: animeMirror && PlaybackLine.isPublicRouteTag(tag)
                ? tag
                : serverProviderName.isNotEmpty
                ? serverProviderName
                : tag.isNotEmpty
                ? tag
                : _providerName(source),
            title: json['title']?.toString().trim().isNotEmpty == true
                ? json['title'].toString().trim()
                : '聚合线路${index + 1}',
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
            publicHttpOnly:
                requiresClientProbe || clientResolver != null || recheckMedia,
            serverVerified: serverVerified && !recheckMedia,
            reviewedHls: reviewed,
            vodSeconds:
                serverVerified &&
                    !live &&
                    measuredSeconds != null &&
                    measuredSeconds.isFinite &&
                    measuredSeconds > 0
                ? measuredSeconds.toDouble()
                : null,
            requiresClientProbe:
                requiresClientProbe || recheckStale || recheckMedia,
            startupProfile: startupProfile,
            cacheState: cacheState,
            sourceErrorCategory: shortClip
                ? 'short_clip'
                : incomplete
                ? 'incomplete_episode'
                : sourceErrorCategory,
            sourceName: sourceName.isNotEmpty
                ? sourceName
                : tag.isNotEmpty
                ? tag
                : sourceHost.isNotEmpty
                ? sourceHost
                : _sourceName(source),
            sourceAddress: sourceAddress,
            sourceInventoryId: sourceInventoryId,
            animeMirror: animeMirror,
            clientQuerySupported: json['client_query_supported'] == true,
            queryLocation:
                const {
                  'vps',
                  'hybrid',
                  'local',
                }.contains(json['query_location'])
                ? json['query_location'].toString()
                : '',
            diagnosticStatus: shortClip || incomplete
                ? PlaybackDiscoveryStatus.routeUnavailable
                : diagnosticStatus,
            queried: queried,
            aliasesAttempted: aliasesAttempted,
            searchHitCount: searchHitCount,
            bestMatchScore: bestMatchScore,
            matched: matched,
            episodeFound: episodeFound,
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
                ? _playableLineMessage(
                    stale: stale,
                    cached: cached,
                    tag: tag,
                    sourceHost: sourceHost,
                    sourceAddress: sourceAddress,
                  )
                : clientResolver != null
                ? '已找到本集章节，正在本机解析媒体'
                : requiresClientProbe || recheckMedia
                ? '正在用你的网络确认是否可播'
                : (json['message']?.toString().trim().isNotEmpty == true
                      ? json['message'].toString().trim()
                      : '暂时没有可播放的线路'),
          ),
        );
        if (early) snapshot!.add(lines.last);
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
    if (_baseUri == null ||
        !RegExp(r'^registered:[a-f0-9]{24}$').hasMatch(inventoryId)) {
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

  void dispose() {
    if (_ownsClient) _client.close();
  }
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
bool _isConfirmedEpisodeMissRow(Map item) {
  if (item['source_inventory_entry'] == true) return false;
  if (item['available'] == true) return false;
  if ((item['url']?.toString().trim() ?? '').isNotEmpty) return false;
  if (_routeSource(item).isEmpty) return false;
  return const {
    'matched_no_episode',
    'missing_episode',
  }.contains(item['diagnostic_status'] ?? item['status']);
}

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
  final queried = items
      .whereType<Map>()
      .where((i) => i['source_inventory_entry'] != true)
      .toList(growable: false);
  if (queried.isEmpty) return const <String>{};
  if (queried.any((i) => i['discovery_pending'] == true)) {
    return const <String>{};
  }
  if (!expandAll &&
      queried.any(
        (i) =>
            i['available'] == true &&
            (i['url']?.toString().trim().isNotEmpty ?? false),
      )) {
    return const <String>{};
  }
  final misses = <String>{};
  final nonMisses = <String>{};
  for (final item in queried) {
    final source = _routeSource(item);
    if (source.isEmpty) continue;
    if (_isConfirmedEpisodeMissRow(item)) {
      misses.add(source);
    } else {
      nonMisses.add(source);
    }
  }
  misses.removeAll(nonMisses);
  return misses;
}

String _playableLineMessage({
  required bool stale,
  required bool cached,
  required String tag,
  required String sourceHost,
  required String sourceAddress,
}) {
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

String _diagnosticStatusFromJson(Object? value) {
  return switch (value?.toString().trim().toLowerCase()) {
    PlaybackDiscoveryStatus.notQueried => PlaybackDiscoveryStatus.notQueried,
    PlaybackDiscoveryStatus.sourceDisabled =>
      PlaybackDiscoveryStatus.sourceDisabled,
    PlaybackDiscoveryStatus.candidateUnadmitted =>
      PlaybackDiscoveryStatus.candidateUnadmitted,
    PlaybackDiscoveryStatus.compatibilityInactive =>
      PlaybackDiscoveryStatus.compatibilityInactive,
    PlaybackDiscoveryStatus.unsupportedContentType =>
      PlaybackDiscoveryStatus.unsupportedContentType,
    PlaybackDiscoveryStatus.clientResolverRequired =>
      PlaybackDiscoveryStatus.clientResolverRequired,
    PlaybackDiscoveryStatus.searching => PlaybackDiscoveryStatus.searching,
    PlaybackDiscoveryStatus.searchTimeout =>
      PlaybackDiscoveryStatus.searchTimeout,
    PlaybackDiscoveryStatus.searchError => PlaybackDiscoveryStatus.searchError,
    PlaybackDiscoveryStatus.searchMiss => PlaybackDiscoveryStatus.searchMiss,
    PlaybackDiscoveryStatus.searchHitNoMatch =>
      PlaybackDiscoveryStatus.searchHitNoMatch,
    PlaybackDiscoveryStatus.matched => PlaybackDiscoveryStatus.matched,
    PlaybackDiscoveryStatus.matchedNoEpisode =>
      PlaybackDiscoveryStatus.matchedNoEpisode,
    PlaybackDiscoveryStatus.circuitSuppressed =>
      PlaybackDiscoveryStatus.circuitSuppressed,
    PlaybackDiscoveryStatus.routeUnavailable =>
      PlaybackDiscoveryStatus.routeUnavailable,
    PlaybackDiscoveryStatus.clientProbeRequired =>
      PlaybackDiscoveryStatus.clientProbeRequired,
    PlaybackDiscoveryStatus.serverVerified =>
      PlaybackDiscoveryStatus.serverVerified,
    PlaybackDiscoveryStatus.quarantined => PlaybackDiscoveryStatus.quarantined,
    PlaybackDiscoveryStatus.retired => PlaybackDiscoveryStatus.retired,
    _ => '',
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
  return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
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

String _providerName(String source) {
  final value = source.isNotEmpty ? source : 'Zeluna';
  final parts = value.split(':');
  final site = parts.length >= 2 ? parts[1].trim() : value.trim();
  return site.isEmpty ? '在线服务' : '在线服务 · $site';
}

String _sourceName(String source) {
  final parts = source.split(':');
  return parts.length >= 2 ? parts[1].trim() : '';
}

String _providerKey(String source, String stableId) {
  final parts = source.split(':');
  final site = parts.length >= 2 ? parts[1].trim() : '';
  return site.isEmpty ? 'zeluna:$stableId' : 'zeluna:site:$site';
}

String _trustedServerText(Object? value, {required int maxLength}) {
  final text = value?.toString().trim() ?? '';
  if (text.isEmpty || text.length > maxLength) return '';
  if (text.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) return '';
  return text;
}
