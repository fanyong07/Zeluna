import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

import '../core/identity/stable_identity.dart';
import '../core/network/media_request_headers.dart';
import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart'
    show NetworkSecurityException, headersForNetworkRedirect;
import '../domain/episode_matching.dart';
import '../domain/anime_models.dart';
import '../domain/reviewed_hls.dart';
import '../playback/catalog_entry_match.dart';
import '../playback/catalog_short_clip.dart';
import '../playback/hls_byte_range.dart';
import '../playback/local_route_ranker.dart';
import '../playback/verified_vod_manifests.dart';
import '../domain/subject_content_type.dart';
import 'android_csp_bridge.dart';
import 'animeko_webview_sniffer.dart';
import 'csp_rule_support.dart';
import 'drpy_runtime.dart';
import 'rule_models.dart';
import 'kazumi_api.dart';
import 'rule_media_resolver.dart';
import 'rule_http_policy.dart';
import 'rule_page_client.dart';
import 'rule_parse_worker.dart';
import 'rule_playback_cancellation.dart';
import 'rule_security.dart';

// Preserve the existing public import surface for callers.
export 'rule_playback_cancellation.dart';
export 'rule_page_client.dart' show HttpException;
export 'rule_http_policy.dart'
    show ruleRequestUriForWebTest, ruleRequestHeadersForWebTest;

// Keep the resolver parts in one library so policy, state, and helpers stay private.
part 'playback_resolver/anime_site_apis.dart';
part 'playback_resolver/animeko.dart';
part 'playback_resolver/candidate_search.dart';
part 'playback_resolver/media_metadata.dart';
part 'playback_resolver/media_probe.dart';
part 'playback_resolver/page_sources.dart';
part 'playback_resolver/script_sources.dart';
part 'playback_resolver/tvbox_api.dart';

final Object _rulePlaybackResolveContextKey = Object();
final Object _drpyPublicMediaProbeKey = Object();

RulePageRequestScope? get _activeRulePlaybackResolveContext =>
    Zone.current[_rulePlaybackResolveContextKey] as RulePageRequestScope?;

bool get _requiresDrpyPublicMediaProbe =>
    Zone.current[_drpyPublicMediaProbeKey] == true;

typedef _VodIdentity = ({int generation, VerifiedVodRoot identity});

class RulePlaybackResolver {
  RulePlaybackResolver({
    http.Client? client,
    http.Client? rulePublicClient,
    http.Client? drpyPublicClient,
    AndroidCspBridge? cspBridge,
    DrpyRuntime? drpyRuntime,
    AnimekoWebViewSniffer? animekoWebViewSniffer,
    this.timeout = const Duration(seconds: 10),
  }) : _client = client,
       _rulePublicClient = rulePublicClient,
       _drpyPublicClient = drpyPublicClient,
       _cspBridge = cspBridge ?? AndroidCspBridge(),
       _drpyRuntime = drpyRuntime ?? DrpyRuntime(),
       _animekoWebViewSniffer =
           animekoWebViewSniffer ?? createAnimekoWebViewSniffer();

  static const _desktopUserAgent = defaultMediaUserAgent;
  // Keep the single-rule sibling wait inside the repository's quick budget.
  static const quickRuleTimeout = Duration(milliseconds: 6500);

  final http.Client? _client;
  final http.Client? _rulePublicClient;
  final http.Client? _drpyPublicClient;
  final AndroidCspBridge _cspBridge;
  final DrpyRuntime _drpyRuntime;
  final AnimekoWebViewSniffer _animekoWebViewSniffer;
  final Duration timeout;
  late final _pages = RulePageClient(timeout: timeout);
  final _probeCache = <(String, bool), _TimedProbe>{};
  final _probeRequests = <String, _PendingProbes>{};
  // Display copies of one measurement share its single-use receipt. No
  // independent resolution, resolver or account can obtain it by URL.
  final _verifiedVod = Map<Object, VerifiedVodManifests>.identity();
  // Weak line ownership for public TVBox response reuse or a digest-only
  // fallback choice. The latter never grants permission to cache a response.
  final _publicVod = Expando<_VodIdentity>();
  Timer? _vodExpiry;

  VerifiedVodManifests? takeVerifiedVod(PlaybackLine line) {
    final start = _verifiedVod.remove(line.probeReceipt);
    if (_verifiedVod.isEmpty) {
      _vodExpiry?.cancel();
      _vodExpiry = null;
    }
    return start == null || start.expired ? null : start;
  }

  VerifiedVodManifests? vodForNativeOpen(
    PlaybackLine line, {
    bool allowBody = true,
    bool openingOnly = false,
  }) {
    final previous = _publicVod[line.probeReceipt];
    if (openingOnly) {
      final staged = _verifiedVod[line.probeReceipt];
      if (staged != null &&
          !staged.expired &&
          (!staged.supportsOpening ||
              !identical(previous?.identity, staged.identity))) {
        return null;
      }
    }
    final verified = allowBody ? takeVerifiedVod(line) : null;
    if (verified != null) return verified;
    if (previous == null ||
        previous.generation != _cacheGeneration ||
        !allowBody && !previous.identity.selectionOnly) {
      return null;
    }
    return previous.identity.recheck(
      Uri.parse(line.url!),
      effectiveMediaRequestHeaders(
        line.headers,
        catalogHls: previous.identity.publicHttpOnly,
      ),
    );
  }

  PlaybackLine _rememberVariant(PlaybackLine line, _PlayableProbeResult probe) {
    final identity = probe.variantIdentity;
    if (identity != null &&
        identity.generation == _cacheGeneration &&
        line.available &&
        !line.publicHttpOnly &&
        line.clientVerified &&
        !line.isLive &&
        line.url != null) {
      _publicVod[line.probeReceipt] = identity;
    }
    return line;
  }

  void _rememberVod(PlaybackLine line, VerifiedVodManifests start) {
    // After the one-shot body is consumed, use only the short-lived
    // failed-rendition decision on a freshly downloaded master.
    _publicVod[line.probeReceipt] ??= (
      generation: _cacheGeneration,
      identity: start.identity,
    );
    _verifiedVod.removeWhere((_, old) => old.expired);
    if (_verifiedVod.length >= 4) _verifiedVod.remove(_verifiedVod.keys.first);
    _verifiedVod[line.probeReceipt] = start;
    _vodExpiry?.cancel();
    _vodExpiry = Timer(VerifiedVodManifests.lifetime, _verifiedVod.clear);
  }

  // Reserve a wire slot for an explicit open/refresh. Inventory
  // expansion can enqueue dozens of slow candidates and must not delay the
  // selected route behind them. Total probe concurrency remains bounded.
  final _playableProbeLimiter = _AsyncLimiter(_maxConcurrentPlayableProbes - 1);
  final _foregroundProbeLimiter = _AsyncLimiter(1);
  final _metadataProbeLimiter = _AsyncLimiter(_maxConcurrentMetadataProbes);
  Future<AndroidCspCapabilities>? _cspCapabilitiesRequest;
  final Map<String, Future<void>> _cspPreparationRequests = {};
  var _cacheGeneration = 0;

  void clearCaches() {
    _cacheGeneration++;
    _pages.clearCaches();
    _vodExpiry?.cancel();
    _vodExpiry = null;
    _verifiedVod.clear();
    _probeCache.clear();
    _probeRequests.clear();
  }

  /// Retires account/context-owned script state as well as transient caches.
  /// Ordinary force refreshes must continue using [clearCaches] instead.
  void resetExecutionScope() {
    _drpyRuntime.resetExecutionScope();
    clearCaches();
  }

  /// Verifies a concrete media URL before it is handed to the player.
  ///
  /// `PlaybackLine.available` is intentionally upgraded here from a source
  /// claim to a real network/media probe result. This is also used by direct
  /// sources (backend client candidates/M3U/open media) that do not go through
  /// a rule parser.
  Future<PlaybackLine> verifyPlaybackLine({
    required PlaybackLine line,
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (!line.acceptsPublicProbe || cancellationToken?.isCancelled == true) {
      return line;
    }
    if (line.clientResolver != null) {
      return _resolveBackendChapter(
        line,
        enrichMetadata: enrichMetadata,
        forceRefresh: forceRefresh,
        cancellationToken: cancellationToken,
      );
    }
    final rawUrl = line.url?.trim() ?? '';
    final target = Uri.tryParse(rawUrl);
    if (target == null ||
        !const {'http', 'https'}.contains(target.scheme.toLowerCase()) ||
        target.host.isEmpty) {
      // Local/offline media is validated by the native player. Network-like
      // lines with no valid HTTP endpoint must never be marked playable.
      if (target != null && target.scheme.toLowerCase() == 'file') return line;
      return _copyPlaybackLineWithProbe(
        line,
        const _PlayableProbeResult(false, '视频地址格式不正确。'),
      );
    }

    // A caller can reuse its input map while verification is in flight.
    // Bind evidence and the returned request to the same immutable values.
    final request = line.hasFrozenHeaders
        ? line
        : line.withEvidence(freezeHeaders: true);
    final resolveContext = RulePageRequestScope(
      cancellationToken,
      rule: _activeRulePlaybackResolveContext?.rule,
    );
    return runZoned(() async {
      final injectedClient = line.publicHttpOnly
          ? _drpyPublicClient ?? _client
          : _client;
      final ownedClient = injectedClient == null;
      final client =
          injectedClient ??
          (line.publicHttpOnly
              ? _drpyRuntime.createPublicHttpClient()
              : createTrustedMediaProbeHttpClient());
      try {
        final catalogHls =
            !kIsWeb &&
            defaultTargetPlatform == TargetPlatform.windows &&
            line.publicHttpOnly &&
            line.sourceInventoryId.isNotEmpty &&
            !line.isLive &&
            VerifiedVodManifests.isPlainPlaylist(target, request.headers);
        final headers = effectiveMediaRequestHeaders(
          request.headers,
          catalogHls: catalogHls,
        );
        if (line.publicHttpOnly) {
          await _drpyRuntime.ensurePublicUri(target);
        }
        final generation = _cacheGeneration;
        final handoff =
            catalogHls ||
                forceRefresh &&
                    !line.isLive &&
                    !line.publicHttpOnly &&
                    _publicVod[line.probeReceipt]?.identity.selectionOnly ==
                        false &&
                    _publicVod[line.probeReceipt]?.generation == generation
            ? _HlsProbeSamples()
            : null;
        final probe = await runZoned(
          () => _probePlayableUrl(
            client,
            rawUrl,
            headers,
            catalog: line.sourceInventoryId.isNotEmpty,
            handoff: handoff,
            live: line.isLive,
            enrichMetadata: enrichMetadata,
            forceRefresh: forceRefresh,
          ),
          zoneValues: line.publicHttpOnly
              ? {_drpyPublicMediaProbeKey: true}
              : const <Object, Object?>{},
        );
        final result = _copyPlaybackLineWithProbe(request, probe);
        if (generation == _cacheGeneration &&
            cancellationToken?.isCancelled != true) {
          if (forceRefresh &&
              result.available &&
              _publicVod[line.probeReceipt]?.identity.selectionOnly == true) {
            _publicVod[line.probeReceipt] = probe.variantIdentity;
          }
          _rememberVariant(result, probe);
          final start = handoff?.forOpen(result, headers);
          if (start != null) _rememberVod(result, start);
        }
        return result;
      } catch (error) {
        if (cancellationToken?.isCancelled ?? false) return line;
        return _copyPlaybackLineWithProbe(
          request,
          _PlayableProbeResult(
            false,
            _friendlyError(error),
            errorCategory: _probeFailureCategory(error),
          ),
        );
      } finally {
        if (ownedClient) client.close();
      }
    }, zoneValues: {_rulePlaybackResolveContextKey: resolveContext});
  }

  /// Resolve the backend's explicit chapter task without installing a rule or
  /// treating its HTML as playable. The resulting request must pass the same
  /// manifest/segment probe as all other client-side media candidates.
  Future<PlaybackLine> _resolveBackendChapter(
    PlaybackLine line, {
    required bool enrichMetadata,
    required bool forceRefresh,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    final descriptor = line.clientResolver!;
    final manifest = RulePermissionManifest.official(
      id: 'backend:kazumi:${descriptor.ruleId}',
      name: descriptor.ruleName,
      version: '1',
      engine: 'backend-chapter',
      contentTypes: const ['anime'],
      pageDomains: descriptor.pageHosts,
      mediaDomains: descriptor.mediaHosts,
      javascript: true,
      webViewSniffing: true,
      cleartextHttp: descriptor.pageUrl.scheme == 'http',
      customReferer: true,
      customUserAgent: true,
    );
    final rule = RulePlugin(
      id: manifest.id,
      name: descriptor.ruleName,
      version: '1',
      source: RuleSourceKind.kazumi,
      contentType: RuleContentType.anime,
      engine: 'backend-chapter',
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
      qualityScore: 0,
      tags: const ['Kazumi'],
      baseUrl: descriptor.pageUrl.toString(),
      searchUrl: '',
      searchable: false,
      quickSearch: false,
      filterable: false,
      permissionManifest: manifest,
    );
    final injected = _rulePublicClient ?? _client;
    final client =
        injected ?? createUntrustedSourceHttpClient(timeout: timeout);
    final child = RulePlaybackCancellationToken();
    final unlink = cancellationToken?.register(child.cancel);
    final timer = Timer(timeout, child.cancel);
    final watch = Stopwatch()..start();
    Map<String, String> headersFor(Uri referer) => {
      'Referer': referer.toString(),
      'User-Agent': descriptor.userAgent.isEmpty
          ? _desktopUserAgent
          : descriptor.userAgent,
    };
    try {
      final resolved = await runZoned(
        () async {
          final body = await _get(
            client,
            descriptor.pageUrl,
            headersFor(descriptor.referer),
          );
          return RuleMediaResolver(
            readPage: (uri, headers) => _get(client, uri, headers),
            extract: _extractCurrentChapterMedia,
            headersFor: headersFor,
            sniffer: _animekoWebViewSniffer,
          ).resolve(
            page: descriptor.pageUrl,
            body: body,
            manifest: _effectiveScopeManifest(rule),
            cancellationToken: child,
            budget: timeout - watch.elapsed,
          );
        },
        zoneValues: {
          _rulePlaybackResolveContextKey: RulePageRequestScope(
            child,
            rule: rule,
          ),
        },
      ).timeout(timeout);
      if (cancellationToken?.isCancelled == true) return line;
      if (resolved == null || child.isCancelled) {
        return _copyPlaybackLineWithProbe(
          line,
          const _PlayableProbeResult(false, '本集章节尚未解析出媒体，请尝试其他线路。'),
        );
      }
      final candidate = PlaybackLine(
        id: line.id,
        episodeId: line.episodeId,
        catalogRuntime: line.catalogRuntime,
        providerId: line.providerId,
        providerName: line.providerName,
        title: line.title,
        quality: line.quality,
        format: 'auto',
        url: resolved.url,
        headers: resolved.headers,
        publicHttpOnly: true,
        requiresClientProbe: true,
        cacheState: line.cacheState,
        sourceName: line.sourceName,
        animeMirror: line.animeMirror,
        sourceInventoryId: line.sourceInventoryId,
        clientQuerySupported: line.clientQuerySupported,
        queryLocation: line.queryLocation == 'hybrid' ? 'hybrid' : 'local',
        sourceAddress: line.sourceAddress,
        diagnosticStatus: PlaybackDiscoveryStatus.clientProbeRequired,
        queried: line.queried,
        aliasesAttempted: line.aliasesAttempted,
        searchHitCount: line.searchHitCount,
        bestMatchScore: line.bestMatchScore,
        matched: true,
        episodeFound: true,
        discoveryElapsed: line.discoveryElapsed,
        expiresAt: line.expiresAt,
        message: '本集媒体已解析，等待本机清单和首段验证',
      );
      final remaining = timeout - watch.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('Chapter resolution budget exhausted.');
      }
      final verified = await runZoned(
        () => verifyPlaybackLine(
          line: candidate,
          enrichMetadata: enrichMetadata,
          forceRefresh: forceRefresh,
          cancellationToken: child,
        ),
        zoneValues: {
          _rulePlaybackResolveContextKey: RulePageRequestScope(
            child,
            rule: rule,
          ),
        },
      ).timeout(remaining);
      if (cancellationToken?.isCancelled == true) return line;
      if (child.isCancelled) {
        throw TimeoutException('Chapter verification budget exhausted.');
      }
      return verified;
    } catch (error) {
      if (cancellationToken?.isCancelled == true) return line;
      return _copyPlaybackLineWithProbe(
        line,
        _PlayableProbeResult(
          false,
          _friendlyError(error),
          errorCategory: _probeFailureCategory(error),
        ),
      );
    } finally {
      watch.stop();
      timer.cancel();
      unlink?.call();
      child.cancel();
      if (injected == null) client.close();
    }
  }

  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancelled ?? false) return const [];
    final resolveContext = RulePageRequestScope(cancellationToken, rule: rule);
    return runZoned(() async {
      if (rule.requiresManualVerification || rule.unsupportedReason != null) {
        if (rule.engine.toLowerCase() == 'android-csp') return const [];
        return [
          _unavailableLine(
            rule,
            subject,
            episode,
            rule.unsupportedReason ?? '这个来源要先在网页里手动过验证。',
          ),
        ];
      }

      final isDrpy = rule.engine.toLowerCase() == 'drpy-js';
      final injectedClient = isDrpy
          ? _drpyPublicClient ?? _rulePublicClient ?? _client
          : _rulePublicClient ?? _client;
      final ownedClient = injectedClient == null;
      final client =
          injectedClient ??
          (isDrpy
              ? _drpyRuntime.createPublicHttpClient()
              : createUntrustedSourceHttpClient());
      final started = resolveContext.lookupTimer;
      try {
        final engine = rule.engine.toLowerCase();
        if (engine == 'tvbox-json-api' || engine == 'tvbox-xml-api') {
          return await _resolveTvBoxApi(
            client,
            rule,
            subject,
            episode,
            started,
            xml: engine == 'tvbox-xml-api',
            verifyPlayable: verifyPlayable,
          );
        }
        final resolve = switch (engine) {
          'native' => _resolveKazumi,
          'xbpq' => _resolveXbpq,
          'drpy-js' => _resolveDrpy,
          'android-csp' => _resolveAndroidCsp,
          'animeko-web-selector' => _resolveAnimekoWebSelector,
          'aikanbot-api' => _resolveAikanbotApi,
          'sorani-api' => _resolveSoraniApi,
          'xgcartoon-api' => _resolveXgCartoonApi,
          _ => null,
        };
        if (resolve == null) {
          return [_unavailableLine(rule, subject, episode, '这类来源暂时不支持。')];
        }
        return await resolve(
          client,
          rule,
          subject,
          playbackChapterTarget(subject, episode),
          verifyPlayable: verifyPlayable,
        );
      } catch (error) {
        if (cancellationToken?.isCancelled ?? false) return const [];
        return [
          _unavailableLine(rule, subject, episode, _friendlyError(error)),
        ];
      } finally {
        started.stop();
        if (ownedClient) client.close();
      }
    }, zoneValues: {_rulePlaybackResolveContextKey: resolveContext});
  }

  Future<String> _get(
    http.Client client,
    Uri url,
    Map<String, String> headers,
  ) => _pages.get(
    client,
    url,
    headers,
    scope: _activeRulePlaybackResolveContext,
  );

  Future<String> _post(
    http.Client client,
    Uri url,
    String body,
    Map<String, String> headers,
  ) => _pages.post(
    client,
    url,
    body,
    headers,
    scope: _activeRulePlaybackResolveContext,
  );

  RulePermissionManifest _effectiveScopeManifest(RulePlugin rule) {
    final manifest = rule.effectiveManifest;
    final extraDomains =
        _activeRulePlaybackResolveContext?.verifiedRedirectDomains;
    if (extraDomains == null || extraDomains.isEmpty) return manifest;
    return manifest.copyWith(
      pageDomains: [...manifest.pageDomains, ...extraDomains],
    );
  }

  void _ensureSandboxedRuleUri(Uri uri, RuleUrlPurpose purpose) {
    final scope = _activeRulePlaybackResolveContext;
    final rule = scope?.rule;
    if (rule == null) return;
    if (!RuleUrlPolicy(rule.effectiveManifest).allows(
      uri,
      purpose,
      extraAllowedPageDomains: scope?.verifiedRedirectDomains ?? const [],
    )) {
      throw StateError('这个来源想访问未授权的网站，已拦下。');
    }
  }

  void _throwIfLookupCancelled([Uri? uri]) {
    if (_activeRulePlaybackResolveContext?.cancellationToken?.isCancelled ??
        false) {
      throw http.RequestAbortedException(uri);
    }
  }

  PlaybackLine _availableLine(
    RulePlugin rule,
    AnimeEpisode episode, {
    required String url,
    required String title,
    required _PlayableProbeResult probe,
    required String referer,
    String? quality,
    Map<String, String>? headers,
    bool publicHttpOnly = false,
    String? routeKey,
  }) {
    final normalizedUrl = _normalizePlayableUrl(url, referer);
    final lineHeaders = headers ?? _headers(rule: rule, referer: referer);
    final episodeKey = episode.identityKey();
    // A complete response can still contain a truncated episode. Compare
    // here, outside the URL probe cache, before the candidate wins a race.
    final incomplete = incompleteCatalogEpisode(
      episode.catalogRuntime,
      probe.vodSeconds,
    );
    final detectedQuality = _probeResolutionLabel(
      probe.videoWidth,
      probe.videoHeight,
    );
    final line = PlaybackLine(
      id: stablePlaybackLineKey(
        providerId: routeKey == null ? rule.id : '${rule.id}|route:$routeKey',
        episodeKey: episodeKey,
        uri: normalizedUrl,
        headers: lineHeaders,
      ),
      episodeId: episode.id,
      providerId: rule.id,
      providerName: rule.name,
      title: title,
      quality:
          detectedQuality ??
          (probe.adaptive && probe.format == 'HLS' ? '分辨率未知' : quality) ??
          _resolutionLabelForUrl(normalizedUrl) ??
          (rule.tags.contains('4K') ? '4K/HD' : '分辨率未知'),
      format: probe.format ?? _formatForUrl(normalizedUrl, rule.engine),
      url: incomplete ? null : normalizedUrl,
      catalogRuntime: episode.catalogRuntime,
      headers: lineHeaders,
      latency: probe.latency,
      sizeLabel: _probeSizeLabel(probe),
      sizeBytes: probe.sizeBytes,
      sizeEstimated: probe.sizeEstimated,
      videoWidth: probe.videoWidth,
      videoHeight: probe.videoHeight,
      bitrate: probe.bitrate,
      codecs: probe.codecs,
      isLive: probe.isLive,
      adaptive: probe.adaptive,
      publicHttpOnly: publicHttpOnly,
      clientVerified: !incomplete && probe.available,
      reviewedHls: probe.reviewedHls,
      captionEvidence: probe.captionEvidence,
      adFallback: rule.adFallback,
      vodSeconds: probe.vodSeconds,
      startupProfile: probe.startupProfile,
      queryLocation: 'local',
      queried: true,
      available: !incomplete,
      sourceErrorCategory: incomplete ? 'incomplete_episode' : '',
      message: incomplete ? incompleteEpisodeMessage : '可以播放。',
    );
    return _rememberVariant(line, probe);
  }

  PlaybackLine _deadLine(
    RulePlugin rule,
    AnimeEpisode episode, {
    required String url,
    required String title,
    required Duration? latency,
    required String message,
    required Map<String, String> headers,
    String? routeKey,
    String errorCategory = '',
    bool requiresClientProbe = false,
  }) {
    final normalizedUrl = _normalizePlayableUrl(url, headers['Referer'] ?? '');
    final episodeKey = episode.identityKey();
    final terminal = _isTerminalProbeFailure(errorCategory);
    return PlaybackLine(
      // Keep the same logical id as the optimistic quick result so a failed
      // verified probe replaces it instead of leaving a stale playable row.
      id: stablePlaybackLineKey(
        providerId: routeKey == null ? rule.id : '${rule.id}|route:$routeKey',
        episodeKey: episodeKey,
        uri: normalizedUrl,
        headers: headers,
      ),
      episodeId: episode.id,
      providerId: rule.id,
      providerName: rule.name,
      title: title,
      quality: rule.tags.contains('4K') ? '4K/HD' : 'HD',
      format: _formatForUrl(normalizedUrl, rule.engine),
      url: terminal ? null : normalizedUrl,
      headers: headers,
      latency: latency,
      requiresClientProbe: !terminal && requiresClientProbe,
      adFallback: rule.adFallback,
      sourceErrorCategory: errorCategory,
      queryLocation: 'local',
      queried: true,
      available: false,
      message: message,
    );
  }

  PlaybackLine _unavailableLine(
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode,
    String message,
  ) {
    return PlaybackLine(
      id: 'rule:${rule.id}:${episode.id}:unavailable',
      episodeId: episode.id,
      providerId: rule.id,
      providerName: rule.name,
      title: rule.contentType == RuleContentType.movie
          ? '${subject.title} · 正片'
          : '${subject.title} · 第${episode.number}集',
      quality: rule.tags.contains('4K') ? '4K/HD' : 'HD',
      format: rule.engine,
      queryLocation: 'local',
      queried: true,
      available: false,
      message: message,
    );
  }

  Map<String, String> _headers({
    required RulePlugin rule,
    String? referer,
    String userAgent = '',
  }) {
    final headers = <String, String>{
      'User-Agent': _desktopUserAgent,
      'Accept':
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    };
    final manifest = rule.effectiveManifest;
    for (final entry in filterRuleRequestHeaders(
      rule.requestHeaders,
      manifest,
    ).entries) {
      final name = entry.key.trim();
      final value = entry.value.trim();
      if (name.isNotEmpty && value.isNotEmpty) headers[name] = value;
    }
    if (manifest.customUserAgent && userAgent.trim().isNotEmpty) {
      headers['User-Agent'] = userAgent.trim();
    }
    final refererValue = referer?.trim();
    if (manifest.customReferer &&
        refererValue != null &&
        refererValue.isNotEmpty) {
      headers['Referer'] = refererValue;
    } else if (manifest.customReferer &&
        !headers.containsKey('Referer') &&
        rule.baseUrl.trim().isNotEmpty) {
      headers['Referer'] = rule.baseUrl;
    }
    return headers;
  }
}

bool _isTerminalProbeFailure(String category) => const {
  'short_clip',
  'incomplete_episode',
  'http_404',
  'http_410',
  'policy',
  'invalid_media',
  'manifest_invalid',
}.contains(category.trim().toLowerCase());

PlaybackLine _copyPlaybackLineWithProbe(
  PlaybackLine line,
  _PlayableProbeResult probe,
) {
  if (probe.available &&
      !line.isLive &&
      !probe.isLive &&
      incompleteCatalogEpisode(line.catalogRuntime, probe.vodSeconds)) {
    probe = _PlayableProbeResult(
      false,
      incompleteEpisodeMessage,
      errorCategory: 'incomplete_episode',
      latency: probe.latency,
      format: probe.format,
    );
  }
  final detectedFormat = probe.format?.trim() ?? '';
  final terminalFailure =
      !probe.available && _isTerminalProbeFailure(probe.errorCategory);
  final retryableProbeFailure =
      !probe.available &&
      !terminalFailure &&
      line.clientResolver == null &&
      (line.url?.trim().isNotEmpty ?? false);
  final selected = probe.available && probe.adaptive && detectedFormat == 'HLS';
  return line.withEvidence(
    outcome: probe.available
        ? ClientProbeOutcome.passed
        : terminalFailure
        ? ClientProbeOutcome.rejected
        : retryableProbeFailure
        ? ClientProbeOutcome.retryable
        : ClientProbeOutcome.unavailable,
    quality: selected
        ? _probeResolutionLabel(probe.videoWidth, probe.videoHeight) ?? '分辨率未知'
        : null,
    format: detectedFormat.isEmpty ? null : detectedFormat,
    latency: probe.latency,
    replaceRendition: selected,
    sizeLabel: selected ? _probeSizeLabel(probe) : null,
    sizeBytes: probe.sizeBytes,
    sizeEstimated: selected || probe.sizeBytes != null
        ? probe.sizeEstimated
        : null,
    videoWidth: probe.videoWidth,
    videoHeight: probe.videoHeight,
    bitrate: probe.bitrate,
    codecs: probe.codecs,
    isLive: probe.available && probe.isLive,
    adaptive: probe.available && probe.adaptive,
    captionEvidence: probe.captionEvidence,
    reviewedHls: probe.reviewedHls,
    vodSeconds: probe.vodSeconds,
    startupProfile:
        probe.available &&
            probe.startupProfile != PlaybackStartupProfile.unknown
        ? probe.startupProfile
        : null,
    sourceErrorCategory: probe.available
        ? null
        : (probe.errorCategory.isEmpty
              ? 'media_unreachable'
              : probe.errorCategory),
    diagnosticStatus:
        terminalFailure || (line.clientResolver != null && !probe.available)
        ? PlaybackDiscoveryStatus.routeUnavailable
        : retryableProbeFailure
        ? PlaybackDiscoveryStatus.clientProbeRequired
        : const {'local', 'hybrid'}.contains(line.queryLocation) &&
              line.diagnosticStatus ==
                  PlaybackDiscoveryStatus.clientProbeRequired
        ? PlaybackDiscoveryStatus.matched
        : line.diagnosticStatus,

    message: probe.available
        ? (const {'local', 'hybrid'}.contains(line.queryLocation)
              ? '本机媒体探测通过；实际播放以播放器为准'
              : line.message)
        : probe.message,
  );
}

String _friendlyError(Object error) {
  if (error is NetworkSecurityException) return '网络策略不允许访问这条线路。';
  if (error is StateError) return error.message;
  final text = error.toString();
  if (text.contains('TimeoutException')) return '解析超时，当前来源响应太慢。';
  if (text.contains('HTTP')) return '这个来源请求失败了。';
  if (text.contains('SocketException')) return '网络不可用，或这个来源连不上。';
  return '这个来源暂时用不了。';
}
