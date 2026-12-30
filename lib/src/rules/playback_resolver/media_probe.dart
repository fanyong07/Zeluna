part of '../rule_playback_resolver.dart';

// Bounded media probes, redirect handling, and probe caching.

const _playableProbeTimeout = Duration(seconds: 8);
const _playlistMetadataTimeout = Duration(seconds: 6);
const _metadataEnrichmentBudget = Duration(seconds: 2);
const _probeChunkIdleTimeout = Duration(milliseconds: 1200);
const _initialProbeRangeEnd = 2048;
int _probeEnd(HlsByteRange range) =>
    range.start + (range.length - 1).clamp(0, _initialProbeRangeEnd);
const _maxBinaryProbeSampleBytes = 64 * 1024;
const _maxManifestProbeSampleBytes = 512 * 1024;
const _minimumBinaryProbeBytes = 4 * 1024;
const _maxDrpyMediaRedirects = 3;
const _maxRuleRedirects = 5;
const _maxConcurrentPlayableProbes = 10;
const _maxConcurrentMetadataProbes = 8;
const _availableProbeCacheTtl = Duration(minutes: 2);
const _failedProbeCacheTtl = Duration(seconds: 20);
const _maxProbeCacheEntries = 256;

// A monotonic timeline lets each probe time its own validated child resource
// across redirects, retries, and concurrent requests. Only durations leave it.
final _mediaProbeClock = Stopwatch()..start();

/// Enrichment and mandatory verification belong to one request. Carry a
/// complete child manifest forward and the verified segment size back. These
/// are never shared between opens, clients, credentials or cancellation scopes.
final class _HlsProbeSamples {
  final _started = DateTime.now();
  _PlayableProbeResponse? root;
  ({Uri uri, _PlayableProbeResponse sample})? variant;
  ({Uri uri, int? bytes, bool direct})? segment;
  Duration? firstMediaAt;
  bool largeOpening = false;
  bool deferredFirst = false;
  ({String host, String prefix})? opening;
  RouteAdRisk captionEvidence = RouteAdRisk.unknown;
  _ProbeMediaMetadata? selected;
  Set<int> rejectedLines = const {};
  (int, int)? preferred;
  VerifiedVodRoot? _fallback;
  bool pendingPanelSample = false;

  _VodIdentity? selectionFor(
    int generation,
    Uri source,
    Map<String, String> headers,
    _PlayableProbeResponse master,
  ) {
    final child = variant?.sample;
    if (rejectedLines.isEmpty && preferred == null ||
        kIsWeb ||
        !master.sampleComplete ||
        master.redirected ||
        child == null ||
        !child.sampleComplete ||
        child.redirected) {
      return null;
    }
    final identity = VerifiedVodRoot.forSelection(
      source,
      effectiveMediaRequestHeaders(headers),
      master.sample,
      rejectedLines,
      preferred: preferred,
      validFor: rejectedLines.isEmpty
          ? _availableProbeCacheTtl
          : _failedProbeCacheTtl,
    );
    _fallback = identity;
    return identity == null
        ? null
        : (generation: generation, identity: identity);
  }

  VerifiedVodManifests? forOpen(
    PlaybackLine line,
    Map<String, String> headers,
  ) {
    final first = root;
    final child = variant;
    if (first == null ||
        !line.available ||
        !line.clientVerified ||
        line.isLive ||
        line.publicHttpOnly &&
            (line.sourceInventoryId.isEmpty || _fallback != null) ||
        line.url == null ||
        child != null &&
            (!child.sample.sampleComplete || child.sample.redirected)) {
      return null;
    }
    return VerifiedVodManifests.fromProbe(
      root: Uri.parse(line.url!),
      headers: headers,
      publicHttpOnly: line.publicHttpOnly,
      started: _started,
      response: first.response,
      bytes: first.sample,
      verifiedSegment:
          line.publicHttpOnly &&
              defaultTargetPlatform == TargetPlatform.android &&
              segment?.direct != true
          ? null
          : segment?.uri,
      fallback: _fallback,
      child: child == null
          ? null
          : (
              uri: child.uri,
              response: child.sample.response,
              bytes: child.sample.sample,
            ),
    );
  }
}

extension _MediaProbe on _MediaRequest {
  Future<_PlayableProbeResult> _probePlayableUrl(
    String url,
    Map<String, String> headers, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    bool catalog = false,
    bool live = false,
    _HlsProbeSamples? handoff,
    String? rendition,
  }) async {
    final target = Uri.tryParse(url);
    if (target == null || !target.hasScheme) {
      return const _PlayableProbeResult(false, '视频地址格式不正确。');
    }
    _throwIfLookupCancelled(target);
    _ensureSandboxedRuleUri(target, RuleUrlPurpose.media);
    if (catalogShortClip(target, live: live)) {
      return const _PlayableProbeResult(
        false,
        catalogShortClipMessage,
        errorCategory: 'short_clip',
      );
    }
    final requestUri = ruleRequestUri(target);
    // A known playlist needs its bounded manifest, not a 2 KB binary sniff
    // followed by the same request again. Opaque URLs retain the fallback path.
    final path = target.path.toLowerCase();
    final requestManifest = path.endsWith('.m3u8') || path.endsWith('.mpd');
    final sourceHeaders = _videoProbeHeaders(headers);
    final requestHeaders = ruleRequestHeaders(
      target,
      requestManifest ? _manifestProbeHeaders(sourceHeaders) : sourceHeaders,
    );
    final token = cancellationToken;
    final budget = token?.probeBudget;
    final epoch = budget?.generation;
    final measuring = token?.measureAnimeSize == true;
    final refresh = forceRefresh || token?.refreshAnimeMeasurement == true;
    final cacheScope = token?.probeCacheScope;
    final session = cacheScope == null ? '' : '_$cacheScope:${rendition ?? ''}';
    final requestKey = ruleRequestCacheKey(
      'PROBE${catalog ? '_CATALOG' : ''}${live ? '_LIVE' : ''}'
      '${publicHttpOnly ? '_DRPY_PUBLIC' : ''}$session'
      '${measuring ? '_MEASURE' : ''}',
      requestUri,
      requestHeaders,
    );
    final key = (requestKey, enrichMetadata);
    if (!refresh) {
      final cached = resolver._probeCache[key];
      if (cached != null) {
        if (DateTime.now().isBefore(cached.expiresAt)) return cached.value;
        resolver._probeCache.remove(key);
      }
    }

    // Joining requires the same mode, refresh policy and cancellation owner.
    final pending = resolver._probeRequests.putIfAbsent(
      requestKey,
      _PendingProbes.new,
    );
    final scope = (this, enrichMetadata, refresh);
    final existing = pending.active[scope];
    if (existing != null && existing.id >= pending.published) {
      return existing.work;
    }
    final id = ++pending.issued;
    final cacheGeneration = resolver._cacheGeneration;
    final limiter = forceRefresh
        ? resolver._foregroundProbeLimiter
        : resolver._playableProbeLimiter;
    final observeCaption = LocalRouteRanker.instance.captionObserver(
      target,
      headers: headers,
      publicHttpOnly: publicHttpOnly,
    );
    Future<_PlayableProbeResult> perform() => _performPlayableProbe(
      generation: cacheGeneration,
      sourceUri: target,
      requestUri: requestUri,
      requestManifest: requestManifest,
      headers: requestHeaders,
      mediaHeaders: headers,
      sourceHeaders: sourceHeaders,
      enrichMetadata: enrichMetadata,
      catalog: catalog,
      live: live,
      handoff: handoff,
    );
    Future<_PlayableProbeResult> submit() {
      // The episode budget already bound these requests (including panel
      // measurements). Do not queue them again behind unrelated lookups.
      if (budget != null && !forceRefresh) return perform();
      return limiter.run(perform, cancellationToken: token);
    }

    Future<_PlayableProbeResult> dispatch() async {
      if (budget == null || token == null || token.probeReserved) {
        return submit();
      }
      final checked = await budget.run(
        target.host,
        token,
        submit,
        foreground: forceRefresh || !measuring,
      );
      if (checked == null) throw http.RequestAbortedException(target);
      return checked;
    }

    final request = dispatch();
    pending.active[scope] = (id: id, work: request);
    try {
      final result = await request;
      _throwIfLookupCancelled(requestUri);
      if (budget?.disposed == true || epoch != budget?.generation) {
        throw http.RequestAbortedException(target);
      }
      if (cacheGeneration == resolver._cacheGeneration &&
          id > pending.published) {
        pending.published = id;
        // Opposite modes never share successes or refresh each other's TTL.
        final other = (requestKey, !enrichMetadata);
        final previous = resolver._probeCache[other];
        if (previous != null &&
            (!DateTime.now().isBefore(previous.expiresAt) ||
                result.conflicts(previous.value))) {
          resolver._probeCache.remove(other);
        }
        // When budgets select different renditions, a clean segment from one
        // cannot revoke a stronger, still-current observation from the other.
        final peer = resolver._probeCache[other]?.value.captionEvidence;
        if (result.available &&
            result.inspectedSegment &&
            !live &&
            !result.isLive &&
            (peer == null || peer.index <= result.captionEvidence.index)) {
          observeCaption(result.captionEvidence);
        }
        final ttl = result.available && !result.usedFallback
            ? _availableProbeCacheTtl
            : _failedProbeCacheTtl;
        resolver._probeCache.remove(key);
        if (budget == null || result.available) {
          resolver._probeCache[key] = (
            value: result,
            expiresAt: DateTime.now().add(ttl),
          );
        }
        if (resolver._probeCache.length > _maxProbeCacheEntries) {
          resolver._probeCache.remove(resolver._probeCache.keys.first);
        }
      }
      return result;
    } finally {
      if (pending.active[scope]?.id == id) pending.active.remove(scope);
      if (pending.active.isEmpty &&
          identical(resolver._probeRequests[requestKey], pending)) {
        resolver._probeRequests.remove(requestKey);
      }
    }
  }

  Future<_PlayableProbeResult> _performPlayableProbe({
    required int generation,
    required Uri sourceUri,
    required Uri requestUri,
    required bool requestManifest,
    required Map<String, String> headers,
    required Map<String, String> mediaHeaders,
    required Map<String, String> sourceHeaders,
    required bool enrichMetadata,
    required bool catalog,
    required bool live,
    required _HlsProbeSamples? handoff,
  }) async {
    final startedAt = _mediaProbeClock.elapsed;
    Duration? verifiedAfter;
    Duration totalLatency() =>
        verifiedAfter ??= _mediaProbeClock.elapsed - startedAt;

    try {
      var sample = await _sendPlayableProbe(
        requestUri,
        headers,
        manifest: requestManifest,
        timeout: _playableProbeTimeout,
      );
      final responseTime = sample.responseAt - startedAt;
      var response = sample.response;
      if (response.statusCode >= 200 && response.statusCode < 300) {
        // Only expand a sniff. An incomplete bounded playlist is still a
        // prefix, even if the server capped the requested range or ignored it.
        if (!requestManifest &&
            !sample.sampleComplete &&
            sample.sample.length < _maxManifestProbeSampleBytes &&
            (_isManifestResponse(requestUri, response) ||
                sample.startsWithManifest)) {
          try {
            final expandedSample = await _sendPlayableProbe(
              ruleRequestUri(sourceUri),
              ruleRequestHeaders(
                sourceUri,
                _manifestProbeHeaders(sourceHeaders),
              ),
              manifest: true,
              timeout: _playlistMetadataTimeout,
            );
            if (expandedSample.response.statusCode >= 200 &&
                expandedSample.response.statusCode < 300) {
              sample = expandedSample;
              response = expandedSample.response;
            }
          } catch (_) {
            // The bounded initial sample is still validated below. If it does
            // not contain a complete manifest, the line will be rejected.
          }
        }
        final validation = _validatePlayableSample(sourceUri, sample);
        if (!validation.available) {
          return _PlayableProbeResult(
            false,
            validation.message,
            errorCategory: 'invalid_media',
            latency: totalLatency(),
          );
        }
        final detectedFormat = _detectedMediaFormat(
          sourceUri,
          response.headers['content-type'],
          sample.text,
        );
        // Expand relative HLS entries from the playlist that actually
        // answered, using only headers that survived every redirect.
        final moved = detectedFormat == 'HLS' ? sample.playlistHop : null;
        final playlistUri = moved?.uri ?? sourceUri;
        final samples = handoff ?? _HlsProbeSamples();
        _ProbeMediaMetadata metadata;
        try {
          metadata = _mediaMetadataFromSample(playlistUri, sample);
        } catch (_) {
          if (detectedFormat == 'HLS' || detectedFormat == 'DASH') {
            return _PlayableProbeResult(
              false,
              '媒体清单格式无效，无法确认真实播放分片。',
              errorCategory: 'manifest_invalid',
              latency: totalLatency(),
            );
          }
          // Container metadata is optional for a signature-confirmed file.
          metadata = const _ProbeMediaMetadata();
        }
        if (catalogShortClip(
          sourceUri,
          format: metadata.format ?? detectedFormat ?? '',
          bytes: metadata.sizeBytes,
          estimated: metadata.sizeEstimated,
          seconds: metadata.durationSeconds,
          live: live || metadata.isLive,
          catalog: catalog,
        )) {
          return const _PlayableProbeResult(
            false,
            catalogShortClipMessage,
            errorCategory: 'short_clip',
          );
        }
        ReviewedHls? reviewedHls;
        if (metadata.format == 'HLS') {
          final hlsFailure = await _verifyHlsMediaReachability(
            sourceUri: playlistUri,
            sourceHeaders: moved?.headers ?? sourceHeaders,
            metadata: metadata,
            samples: samples,
            enrichMetadata: enrichMetadata,
          );
          if (hlsFailure != null) {
            return _PlayableProbeResult(
              false,
              hlsFailure,
              errorCategory: 'hls_segment_failed',
              latency: totalLatency(),
            );
          }
          final variants = metadata.variants;
          final single = variants.length <= 1;
          metadata = samples.selected ?? metadata;
          final playlist = samples.variant?.sample ?? sample;
          if (!live &&
              !metadata.isLive &&
              sample.sampleComplete &&
              playlist.sampleComplete &&
              samples.segment != null) {
            if (ReviewedHls.needsCheck(metadata.durationSeconds) &&
                samples.opening != null) {
              reviewedHls = ReviewedHls.inspect(
                playlist.lines,
                samples.opening!.prefix,
              );
            }
            if (samples.captionEvidence != RouteAdRisk.recurringOverlay) {
              samples.captionEvidence = samples.captionEvidence.merge(
                RouteAdRisk.observedPlaylist(
                  metadata.durationSeconds,
                  playlist.lines,
                  opening: samples.opening,
                ),
              );
            }
          }
          if (samples.largeOpening && single) {
            metadata = metadata.copyWith(
              startupProfile: PlaybackStartupProfile.hlsLargeOpening,
            );
          }
          if (handoff != null &&
              !metadata.isLive &&
              sample.sampleComplete &&
              !sample.redirected &&
              samples.segment != null) {
            handoff.root = sample;
          }
          if (enrichMetadata && cancellationToken?.measureAnimeSize == true) {
            // Sampling is optional. Neither its wait nor a failed midpoint is
            // evidence about the time to the first playable media block.
            totalLatency();
            final bytes = live || metadata.isLive
                ? null
                : await _AnimeHlsSize(this)._estimateAnimeHlsSize(
                    root: sample,
                    rootUri: playlistUri,
                    rootHeaders: moved?.headers ?? sourceHeaders,
                    samples: samples,
                    variants: variants,
                  );
            metadata = metadata.copyWith(
              replaceSize: true,
              sizeBytes: bytes,
              sizeEstimated: bytes != null,
            );
          } else if (enrichMetadata &&
              !metadata.adaptive &&
              !metadata.isLive &&
              metadata.sizeBytes == null) {
            metadata = _estimateHlsSizeFromSegment(metadata, samples);
          }
        }
        if (metadata.format == 'DASH') {
          final dashFailure = await _verifyDashMediaReachability(
            sourceUri: sourceUri,
            sourceHeaders: sourceHeaders,
            metadata: metadata,
            onMedia: (at) => samples.firstMediaAt ??= at,
          );
          if (dashFailure != null) {
            return _PlayableProbeResult(
              false,
              dashFailure,
              errorCategory: 'dash_segment_failed',
              latency: totalLatency(),
            );
          }
        }
        final mediaAt = switch (metadata.format) {
          'HLS' || 'DASH' => samples.firstMediaAt,
          _ => sample.firstChunkAt,
        };
        return _PlayableProbeResult(
          true,
          '',
          latency: totalLatency(),
          responseTime: responseTime,
          firstChunkTime: mediaAt == null ? null : mediaAt - startedAt,
          format: metadata.format,
          startupProfile: metadata.startupProfile,
          // An MP4 movie header gives the whole presentation length even
          // when only a small byte range was requested. HLS needs a complete
          // media playlist. Compare with each episode outside the URL cache.
          vodSeconds: live || metadata.isLive
              ? null
              : switch (metadata.format) {
                  'MP4' => metadata.durationSeconds,
                  'HLS'
                      when sample.sampleComplete &&
                          samples.variant?.sample.sampleComplete != false =>
                    metadata.durationSeconds,
                  _ => null,
                },
          usedFallback: samples.rejectedLines.isNotEmpty,
          deferredFirst: samples.deferredFirst,
          pendingPanelSample: samples.pendingPanelSample,
          variantIdentity: live || metadata.isLive
              ? null
              : samples.selectionFor(
                  generation,
                  sourceUri,
                  mediaHeaders,
                  sample,
                ),
          inspectedSegment: samples.segment != null,
          reviewedHls: reviewedHls,
          captionEvidence: samples.captionEvidence.merge(
            LocalRouteRanker.captionRisk(
              response.request?.url,
              seconds: metadata.isLive || live
                  ? null
                  : metadata.durationSeconds,
            ),
          ),
          sizeBytes: metadata.sizeBytes,
          sizeEstimated: metadata.sizeEstimated,
          videoWidth: metadata.videoWidth,
          videoHeight: metadata.videoHeight,
          bitrate: metadata.bitrate,
          codecs: metadata.codecs,
          isLive: metadata.isLive,
          adaptive: metadata.adaptive,
        );
      }
      if (response.statusCode == 403) {
        return _PlayableProbeResult(
          false,
          '视频服务器拒绝了访问，可能限制了地区或来源。',
          errorCategory: 'http_403',
          latency: totalLatency(),
        );
      }
      if (response.statusCode == 404) {
        return _PlayableProbeResult(
          false,
          '视频 CDN 返回 404，这条播放地址已经失效。',
          errorCategory: 'http_404',
          latency: totalLatency(),
        );
      }
      return _PlayableProbeResult(
        false,
        '视频 CDN 返回 HTTP ${response.statusCode}。',
        errorCategory: 'http_${response.statusCode}',
        latency: totalLatency(),
      );
    } on TimeoutException {
      return _PlayableProbeResult(
        false,
        '视频 CDN 连接超时。',
        errorCategory: 'timeout',
        latency: totalLatency(),
      );
    } catch (error) {
      return _PlayableProbeResult(
        false,
        '视频 CDN 无法访问：${_shortError(error)}',
        errorCategory: _probeFailureCategory(error),
        latency: totalLatency(),
      );
    }
  }

  // A media URL without an extension or MIME type can still return a
  // playlist. Recognize it before treating a short range as a full response.
  Future<String?> _verifyHlsMediaReachability({
    required Uri sourceUri,
    required Map<String, String> sourceHeaders,
    required _ProbeMediaMetadata metadata,
    required _HlsProbeSamples samples,
    required bool enrichMetadata,
  }) async {
    final variants = metadata.variants;
    if (variants.isEmpty) {
      return _verifyHlsSegments(
        credentialSourceUri: sourceUri,
        sourceHeaders: sourceHeaders,
        metadata: metadata,
        samples: samples,
      );
    }

    // Several audio or subtitle groups can point to one video URL. They
    // share a reachability check and consume one slot, not the whole budget.
    final seen = <Uri>{};
    final attempts = variants.where((v) => seen.add(v.uri)).take(3).toList();
    String? lastFailure;
    for (var index = 0; index < attempts.length; index++) {
      _throwIfLookupCancelled(sourceUri);
      final variant = attempts[index];
      try {
        final variantHeaders = _probeChildHeaders(
          sourceUri,
          variant.uri,
          sourceHeaders,
        );
        Future<_PlayableProbeResponse> fetch(Duration timeout) =>
            _sendPlayableProbe(
              ruleRequestUri(variant.uri),
              ruleRequestHeaders(
                variant.uri,
                _manifestProbeHeaders(variantHeaders),
              ),
              manifest: true,
              timeout: timeout,
            );
        // Keep the original mandatory retry on an optional timeout, but
        // only after other choices fail. Never retry a definitive HTTP 404.
        final estimate =
            enrichMetadata && (index == 0 || variant != attempts.first);
        _PlayableProbeResponse? early;
        if (enrichMetadata && index == 0) {
          try {
            early = await resolver._metadataProbeLimiter.runIfAvailable(
              () => fetch(_metadataEnrichmentBudget),
            );
          } on TimeoutException {
            samples.deferredFirst = true;
            attempts.add(variant);
            rethrow;
          }
        }
        final variantSample = early ?? await fetch(_playlistMetadataTimeout);
        if (!variantSample.ok ||
            !_validatePlayableSample(variant.uri, variantSample).available) {
          lastFailure = 'HLS 子清单已经失效。';
          continue;
        }
        final moved = variantSample.playlistHop;
        final playlistUri = moved?.uri ?? variant.uri;
        final mediaMetadata = _mediaMetadataFromSample(
          playlistUri,
          variantSample,
        );
        final failure = await _verifyHlsSegments(
          credentialSourceUri: playlistUri,
          sourceHeaders: moved?.headers ?? variantHeaders,
          metadata: mediaMetadata,
          samples: samples,
        );
        if (failure == null) {
          if (variant == attempts.first) samples.deferredFirst = false;
          samples.variant = (uri: variant.uri, sample: variantSample);
          samples.selected = mediaMetadata.forRendition(
            variant,
            estimate: estimate,
          );
          final rejected = index == 0
              ? const <Uri>{}
              : {
                  for (final tried in attempts.take(index))
                    if (tried.uri != variant.uri) tried.uri,
                };
          if (variants.any(
            (other) =>
                !rejected.contains(other.uri) &&
                other.uri != variant.uri &&
                other.winsPeakOver(variant),
          )) {
            samples.preferred = variant.lines;
          }
          if (rejected.isNotEmpty) {
            samples.rejectedLines = {
              for (final failed in variants)
                if (rejected.contains(failed.uri)) ...[
                  failed.lines.$1,
                  failed.lines.$2,
                ],
            };
          }
          return null;
        }
        lastFailure = failure;
      } on TimeoutException {
        lastFailure = 'HLS 子清单或媒体分片验证超时。';
      } catch (_) {
        lastFailure = 'HLS 子清单无法解析或访问。';
      }
    }
    return lastFailure ?? 'HLS 主清单内没有可播放的子清单。';
  }

  Future<String?> _verifyHlsSegments({
    required Uri credentialSourceUri,
    required Map<String, String> sourceHeaders,
    required _ProbeMediaMetadata metadata,
    required _HlsProbeSamples samples,
  }) async {
    final candidates = metadata.segmentCandidates;
    if (candidates.isEmpty) {
      return 'HLS 清单没有返回可验证的媒体分片。';
    }
    var timedOut = false;
    Future<_PlayableProbeResponse> read(Uri uri, [HlsByteRange? range]) =>
        _probeChildResource(
          credentialSourceUri,
          uri,
          sourceHeaders,
          range: range,
        );
    Map<Uri, bool>? keys;
    Map<_HlsProbeResource, bool>? initializers;
    // VOD starts with the first segment. A working later segment cannot make
    // its missing opening segment/key playable; the decoder still opens it.
    // Live windows may expire while checked, so retain their recent fallback.
    for (final candidate in candidates.take(metadata.isLive ? 3 : 1)) {
      try {
        if (candidate.usesAes128) {
          final key = candidate.keyUri;
          if (key == null) continue;
          keys ??= {};
          if (!keys.containsKey(key)) {
            final sample = await read(key);
            keys[key] = sample.ok && sample.sample.length == 16;
          }
          if (keys[key] != true) continue;
        }
        final segmentUri = candidate.uri;
        _PlayableProbeResponse? shared;
        final init = candidate.initialization;
        if (init != null &&
            (init.uri != segmentUri || init.range != candidate.range)) {
          initializers ??= {};
          if (!initializers.containsKey(init)) {
            final first = await read(init.uri, init.range);
            initializers[init] = first
                .part(init.range)
                .isMedia(init.uri, encrypted: candidate.usesAes128);
            // One bounded response may already include both independent
            // byte windows when the origin ignores a range request.
            final range = candidate.range;
            if (init.uri == segmentUri &&
                range != null &&
                first.response.statusCode == 200 &&
                first.sample.length > _probeEnd(range)) {
              shared = first;
            }
          }
          if (initializers[init] != true) continue;
        }
        final segmentSample =
            (shared ?? await read(segmentUri, candidate.range)).part(
              candidate.range,
            );
        if (segmentSample.isMedia(
          segmentUri,
          encrypted: candidate.usesAes128,
        )) {
          samples.firstMediaAt = segmentSample.firstChunkAt;
          final bytes = cancellationToken?.measureAnimeSize == true
              ? _hlsFragmentBytes(segmentSample)
              : _responseTotalBytes(segmentSample.response);
          samples.segment = (
            uri: segmentUri,
            bytes: bytes,
            direct:
                !segmentSample.redirected &&
                segmentSample.response.request?.url == segmentUri,
          );
          final secondsForRisk = metadata.isLive
              ? null
              : metadata.durationSeconds;
          samples.captionEvidence =
              LocalRouteRanker.captionRisk(
                segmentUri,
                seconds: secondsForRisk,
              ).merge(
                LocalRouteRanker.captionRisk(
                  segmentSample.response.request?.url,
                  seconds: secondsForRisk,
                ),
              );
          final range = segmentSample.response.headers['content-range'];
          final length = segmentSample.sample.length;
          if (!candidate.usesAes128 &&
              candidate.range == null &&
              (RouteAdRisk.canCheckOpening(secondsForRisk, length, range) ||
                  (ReviewedHls.needsCheck(secondsForRisk) &&
                      (segmentSample.response.statusCode == 200 ||
                          range != null) &&
                      ReviewedHls.coversOpening(length, range)))) {
            samples.opening = (
              host: stableDigest(segmentUri.host),
              prefix: sha256
                  .convert(segmentSample.sample.sublist(0, 2048))
                  .toString(),
            );
          }
          // Give lighter alternatives a brief chance on unusually demanding
          // starts. Use the already verified segment, never the entire object
          // behind a byte range or a short live window. Do not extrapolate
          // this burst into a claimed bitrate for the entire programme.
          final seconds = candidate.duration;
          samples.largeOpening =
              !metadata.isLive &&
              bytes != null &&
              bytes >= 3 * 1024 * 1024 &&
              seconds != null &&
              seconds.isFinite &&
              seconds > 0 &&
              bytes * 8 / seconds >= 8000000;
          return null;
        }
      } on TimeoutException {
        timedOut = true;
      } catch (_) {
        // Try another recent/alternate segment before rejecting the line.
      }
    }
    return timedOut ? 'HLS 媒体分片验证超时。' : 'HLS 清单存在，但媒体分片无法读取。';
  }

  Future<_PlayableProbeResponse> _probeChildResource(
    Uri source,
    Uri uri,
    Map<String, String> headers, {
    HlsByteRange? range,
    Duration? sizeBudget,
  }) {
    final child = _videoProbeHeaders(_probeChildHeaders(source, uri, headers));
    if (range != null) {
      child['Range'] = 'bytes=${range.start}-${_probeEnd(range)}';
    }
    final target = ruleRequestUri(uri);
    final requestHeaders = ruleRequestHeaders(uri, child);
    // The optional size sample must never retry without Range or consume a
    // full binary probe when an origin ignores the requested prefix.
    if (sizeBudget != null) {
      return _sendPlayableProbeOnce(
        target,
        requestHeaders,
        timeout: sizeBudget,
        manifest: false,
        sizeOnly: true,
      );
    }
    return _sendPlayableProbe(
      target,
      requestHeaders,
      timeout: _playlistMetadataTimeout,
    );
  }

  Future<String?> _verifyDashMediaReachability({
    required Uri sourceUri,
    required Map<String, String> sourceHeaders,
    required _ProbeMediaMetadata metadata,
    required void Function(Duration?) onMedia,
  }) async {
    if (metadata.dashResources.isEmpty) {
      return 'DASH 清单没有可验证的初始化或媒体分片。';
    }
    for (final resource in metadata.dashResources.take(3)) {
      try {
        final sample = await _probeChildResource(
          sourceUri,
          resource.uri,
          sourceHeaders,
        );
        if (!sample.isMedia(resource.uri)) {
          return 'DASH ${resource.label}无法读取。';
        }
        if (!resource.isInitialization) onMedia(sample.firstChunkAt);
      } on TimeoutException {
        return 'DASH ${resource.label}验证超时。';
      } catch (_) {
        return 'DASH ${resource.label}无法访问。';
      }
    }
    return null;
  }

  _ProbeMediaMetadata _estimateHlsSizeFromSegment(
    _ProbeMediaMetadata metadata,
    _HlsProbeSamples samples,
  ) {
    final segment = samples.segment;
    final candidate = metadata.segmentCandidates.firstOrNull;
    final segmentDuration = candidate?.duration;
    final totalDuration = metadata.durationSeconds;
    if (segment == null ||
        segment.uri != candidate?.uri ||
        segmentDuration == null ||
        !segmentDuration.isFinite ||
        segmentDuration <= 0 ||
        totalDuration == null ||
        !totalDuration.isFinite ||
        totalDuration <= 0) {
      return metadata;
    }
    final segmentBytes = segment.bytes;
    if (segmentBytes == null || segmentBytes <= 0) return metadata;
    final estimate = segmentBytes * totalDuration / segmentDuration;
    if (!estimate.isFinite || estimate <= 0) return metadata;
    return metadata.copyWith(sizeBytes: estimate.round(), sizeEstimated: true);
  }

  Future<_PlayableProbeResponse> _sendPlayableProbe(
    Uri requestUri,
    Map<String, String> headers, {
    required Duration timeout,
    bool manifest = false,
  }) async {
    final stopwatch = Stopwatch()..start();
    final first = await _sendPlayableProbeOnce(
      requestUri,
      headers,
      timeout: timeout,
      manifest: manifest,
    );
    const rangeRejectedStatuses = <int>{400, 405, 416};
    // An unbounded retry cannot establish a nonzero fragment offset.
    final prefix = headers.entries.any(
      (e) => e.key.toLowerCase() == 'range' && e.value.startsWith('bytes=0-'),
    );
    if (!prefix || !rangeRejectedStatuses.contains(first.response.statusCode)) {
      return first;
    }
    final remaining = timeout - stopwatch.elapsed;
    if (remaining <= Duration.zero) return first;
    return _sendPlayableProbeOnce(
      requestUri,
      withoutRuleHeader(headers, 'range'),
      timeout: remaining,
      manifest: manifest,
    );
  }

  Future<_PlayableProbeResponse> _sendPlayableProbeOnce(
    Uri requestUri,
    Map<String, String> headers, {
    required Duration timeout,
    required bool manifest,
    bool sizeOnly = false,
  }) async {
    final sandboxedRule = rule != null;
    final abortTrigger = Completer<void>();
    void abort() {
      if (!abortTrigger.isCompleted) abortTrigger.complete();
    }

    final unregisterCancellation = cancellationToken?.register(abort);
    final operation = () async {
      var currentUri = requestUri;
      var currentHeaders = headers;
      var redirected = false;
      late http.StreamedResponse response;
      for (var redirect = 0; ; redirect++) {
        // Check each hop here, immediately before dispatch. A redirect only
        // prepares the next URI and strips cross-origin headers below.
        _throwIfLookupCancelled(currentUri);
        if (sandboxedRule) {
          _ensureSandboxedRuleUri(currentUri, RuleUrlPurpose.media);
        }
        if (publicHttpOnly) {
          await resolver._drpyRuntime.ensurePublicUri(
            ruleProxyUpstreamUri(currentUri) ?? currentUri,
          );
        }
        if (abortTrigger.isCompleted) {
          throw http.RequestAbortedException(currentUri);
        }
        final request =
            http.AbortableRequest(
                'GET',
                currentUri,
                abortTrigger: abortTrigger.future,
              )
              ..followRedirects = false
              ..maxRedirects = 0
              ..headers.addAll(currentHeaders);
        response = await client.send(request);
        final location = response.headers['location'];
        if (!isRuleHttpRedirect(response.statusCode) ||
            location == null ||
            location.trim().isEmpty) {
          break;
        }
        // Release this hop before URI parsing or policy validation can throw.
        // The client is shared; only this response belongs to the probe.
        final subscription = response.stream.listen(null);
        await subscription.cancel();
        final redirectLimit = publicHttpOnly
            ? _maxDrpyMediaRedirects
            : _maxRuleRedirects;
        if (redirect >= redirectLimit) {
          throw const HttpException('media redirect limit reached.');
        }
        final nextUri = currentUri.resolve(location.trim());
        redirected = true;
        currentHeaders = _probeChildHeaders(
          currentUri,
          nextUri,
          currentHeaders,
        );
        currentUri = nextUri;
      }
      final responseAt = _mediaProbeClock.elapsed;
      if (response.statusCode < 200 || response.statusCode >= 400) {
        final subscription = response.stream.listen(null);
        await subscription.cancel();
        return _PlayableProbeResponse(response, responseAt: responseAt);
      }
      final stream = StreamIterator<List<int>>(response.stream);
      final sample = <int>[];
      Duration? firstChunkAt;
      var firstChunkLength = 0;
      // A declared child is still a playlist when a CDN omits both the
      // extension and MIME type. Keep the usual bounded playlist allowance.
      final manifestResponse =
          manifest || _isManifestResponse(requestUri, response);
      final sampleLimit = sizeOnly
          ? _initialProbeRangeEnd + 1
          : manifestResponse
          ? _maxManifestProbeSampleBytes
          : _maxBinaryProbeSampleBytes;
      final contentLength = int.tryParse(
        response.headers['content-length'] ?? '',
      );
      final targetBytes = contentLength == null || contentLength <= 0
          ? null
          : contentLength.clamp(1, sampleLimit);
      final readUnknownLength = targetBytes == null;
      var sampleComplete = false;
      try {
        // 清单读取到 EOF/上限；未知长度的二进制累计到最小嗅探量，
        // 既允许容器签名跨 chunk，也避免 Range 被忽略后持续下载。
        var firstChunk = true;
        while (sample.length < sampleLimit) {
          var idleTimedOut = false;
          final hasNext = firstChunk || !readUnknownLength
              ? await stream.moveNext()
              : await stream.moveNext().timeout(
                  _probeChunkIdleTimeout,
                  onTimeout: () {
                    idleTimedOut = true;
                    return false;
                  },
                );
          if (!hasNext) {
            final totalBytes = _responseTotalBytes(response);
            sampleComplete =
                !idleTimedOut &&
                (totalBytes == null || totalBytes <= sample.length);
            break;
          }
          final chunk = stream.current;
          if (firstChunkAt == null && chunk.isNotEmpty) {
            firstChunkAt = _mediaProbeClock.elapsed;
            firstChunkLength = chunk.length;
          }
          final remaining = sampleLimit - sample.length;
          sample.addAll(
            chunk.length <= remaining ? chunk : chunk.take(remaining),
          );
          firstChunk = false;
          if (targetBytes != null && sample.length >= targetBytes) {
            final totalBytes = _responseTotalBytes(response);
            sampleComplete = totalBytes != null && totalBytes <= sample.length;
            break;
          }
          if (targetBytes == null &&
              !manifestResponse &&
              sample.length >= _minimumBinaryProbeBytes) {
            break;
          }
        }
      } finally {
        await stream.cancel();
      }
      return _PlayableProbeResponse(
        response,
        sample: List<int>.unmodifiable(sample),
        responseAt: responseAt,
        firstChunkAt: firstChunkAt,
        firstChunkLength: firstChunkLength,
        sampleComplete: sampleComplete,
        redirect: redirected
            ? (uri: currentUri, headers: currentHeaders)
            : null,
      );
    }();
    try {
      return await operation.timeout(
        timeout,
        onTimeout: () {
          abort();
          throw TimeoutException('Media probe timed out after $timeout.');
        },
      );
    } finally {
      unregisterCancellation?.call();
    }
  }
}

typedef _MediaHop = ({Uri uri, Map<String, String> headers});

class _PlayableProbeResponse {
  _PlayableProbeResponse(
    this.response, {
    this.sample = const [],
    required this.responseAt,
    this.firstChunkAt,
    this.firstChunkLength = 0,
    this.sampleComplete = false,
    this.redirect,
  });

  final http.StreamedResponse response;
  final List<int> sample;
  final Duration responseAt;
  final Duration? firstChunkAt;
  final int firstChunkLength;
  final bool sampleComplete;
  final _MediaHop? redirect;
  bool get redirected => redirect != null;
  // Web requests are translated through a separate media-proxy URI.
  _MediaHop? get playlistHop => kIsWeb ? null : redirect;

  bool get ok => response.statusCode >= 200 && response.statusCode < 300;

  static final _rangeStart = RegExp(
    r'^\s*bytes\s+(\d+)-',
    caseSensitive: false,
  );

  _PlayableProbeResponse part(HlsByteRange? range) {
    // An ordinary HLS resource also asks for its opening bytes. A later
    // transport packet may look valid without proving that opening.
    if (response.statusCode == 206) {
      final header = response.headers['content-range'];
      final start = header == null
          ? 0
          : int.tryParse(_rangeStart.firstMatch(header)?.group(1) ?? '');
      if (start != (range?.start ?? 0)) {
        throw const FormatException('Unexpected HLS range.');
      }
    }
    if (range == null || !ok) return this;

    final end = range.start + range.length;
    final total = _responseTotalBytes(response);
    if (total != null && end > total) {
      throw const FormatException('Truncated HLS range.');
    }
    if (response.statusCode == 206) return this;
    // If the server ignored Range, only bytes already in our bounded sample
    // can prove the requested fragment. An init header is not a video frame.
    if (response.statusCode != 200 || range.start >= sample.length) {
      throw const FormatException('Missing HLS range.');
    }
    return _PlayableProbeResponse(
      response,
      sample: sample.sublist(range.start, end.clamp(0, sample.length)),
      responseAt: responseAt,
      // A later requested range can begin beyond the first chunk of an
      // ignored Range response. Its arrival time is then unknown.
      firstChunkAt: range.start < firstChunkLength ? firstChunkAt : null,
    );
  }

  // A large VOD playlist is validated and parsed from the same lines.
  // Neither this text nor the original bytes enter the result cache.
  late final text = utf8.decode(sample, allowMalformed: true);
  late final lines = hlsLines(text);
  bool get startsWithManifest {
    final prefix = text.trimLeft();
    return prefix.startsWith('#EXTM3U') || prefix.startsWith('<MPD');
  }

  bool isMedia(Uri uri, {bool encrypted = false}) =>
      ok &&
      (_validatePlayableSample(uri, this, requireBinary: true).available ||
          encrypted && _isOpaqueEncryptedHlsSegment(this));
}

int? _responseTotalBytes(http.StreamedResponse response) {
  final contentRange = response.headers['content-range'] ?? '';
  final rangeMatch = RegExp(r'/\s*(\d+)\s*$').firstMatch(contentRange);
  final rangeTotal = int.tryParse(rangeMatch?.group(1) ?? '');
  if (rangeTotal != null && rangeTotal > 0) return rangeTotal;
  if (response.statusCode != 200) return null;
  final contentLength = int.tryParse(response.headers['content-length'] ?? '');
  return contentLength != null && contentLength > 0 ? contentLength : null;
}

class _AsyncLimiter {
  _AsyncLimiter(this.limit) : assert(limit > 0);

  final int limit;
  var _active = 0;
  final _waiters = <Completer<bool>>{};

  Future<T> run<T>(
    Future<T> Function() action, {
    required RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (_active >= limit) {
      final waiter = Completer<bool>();
      _waiters.add(waiter);
      final detach = cancellationToken?.register(() {
        if (_waiters.remove(waiter)) waiter.complete(false);
      });
      final admitted = await waiter.future;
      detach?.call();
      if (!admitted) throw http.RequestAbortedException();
    } else {
      _active++;
    }
    try {
      // Cancellation can race the handoff of a slot. Its new owner must
      // release it even when no HTTP request has been dispatched.
      if (cancellationToken?.isCancelled == true) {
        throw http.RequestAbortedException();
      }
      return await action();
    } finally {
      _release();
    }
  }

  Future<T?> runIfAvailable<T>(Future<T> Function() action) async {
    // Metadata is optional. Skipping enrichment when all slots are busy keeps
    // a confirmed playable line inside the repository's lookup budget.
    if (_active >= limit) return null;
    _active++;
    try {
      return await action();
    } finally {
      _release();
    }
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      // Transfer the active slot directly to the oldest waiter so a newly
      // arriving task cannot overtake it or briefly exceed the limit.
      final next = _waiters.first;
      _waiters.remove(next);
      next.complete(true);
      return;
    }
    _active--;
  }
}

typedef _TimedProbe = ({_PlayableProbeResult value, DateTime expiresAt});

/// Separate checks can finish out of order. Only a newer completed check may
/// supersede a previous result. Cancelled requests never publish.
final class _PendingProbes {
  int issued = 0;
  int published = 0;
  final active =
      <
        (RulePageRequestScope?, bool, bool),
        ({int id, Future<_PlayableProbeResult> work})
      >{};
}

class _PlayableProbeResult {
  const _PlayableProbeResult(
    this.available,
    this.message, {
    this.latency,
    this.responseTime,
    this.firstChunkTime,
    this.errorCategory = '',
    this.format,
    this.startupProfile = PlaybackStartupProfile.unknown,
    this.captionEvidence = RouteAdRisk.unknown,
    this.inspectedSegment = false,
    this.reviewedHls,
    this.vodSeconds,
    this.sizeBytes,
    this.sizeEstimated = false,
    this.videoWidth,
    this.videoHeight,
    this.bitrate,
    this.codecs,
    this.isLive = false,
    this.adaptive = false,
    this.usedFallback = false,
    this.deferredFirst = false,
    this.pendingPanelSample = false,
    this.variantIdentity,
  });

  final String errorCategory;
  final bool available;
  final String message;
  final Duration? latency;
  final Duration? responseTime;
  final Duration? firstChunkTime;
  final String? format;
  final String startupProfile;
  final RouteAdRisk captionEvidence;
  final bool inspectedSegment;
  final ReviewedHls? reviewedHls;
  final double? vodSeconds;
  final int? sizeBytes;
  final bool sizeEstimated;
  final int? videoWidth;
  final int? videoHeight;
  final int? bitrate;
  final String? codecs;
  final bool isLive;
  final bool adaptive;
  final bool usedFallback;
  final bool deferredFirst;
  final bool pendingPanelSample;
  final _VodIdentity? variantIdentity;

  bool conflicts(_PlayableProbeResult other) {
    if (available != other.available ||
        errorCategory != other.errorCategory ||
        format != other.format ||
        isLive != other.isLive ||
        reviewedHls != other.reviewedHls ||
        captionEvidence.index > other.captionEvidence.index) {
      return true;
    }
    // A short optional budget can select a different playable rendition.
    // This alone cannot disprove the slower check, or vice versa.
    if (deferredFirst && !other.usedFallback ||
        other.deferredFirst && !usedFallback) {
      return false;
    }
    return captionEvidence != other.captionEvidence ||
        usedFallback != other.usedFallback ||
        adaptive != other.adaptive ||
        vodSeconds != other.vodSeconds ||
        videoWidth != other.videoWidth ||
        videoHeight != other.videoHeight ||
        bitrate != other.bitrate ||
        codecs != other.codecs;
  }
}

/// User-facing text for a resolver exception.
///
/// Never interpolates the raw exception: `error.toString()` carries Dart's own
/// prefixes ("Bad state:", "SocketException:") and, for the drpy runtime,
/// English internal messages -- all of which used to reach Chinese UI verbatim.
/// StateError messages are written for users, so those pass through directly.
String _probeFailureCategory(Object error) {
  if (error is TimeoutException) return 'timeout';
  if (error is NetworkSecurityException) return 'policy';
  if (error is FormatException) return 'invalid_media';
  // Do not export exception text, which may embed signed URLs/credentials.
  final type = error.runtimeType.toString().toLowerCase();
  if (type.contains('handshake') || type.contains('tls')) return 'tls';
  if (type.contains('security')) return 'policy';
  if (type.contains('socket') || type.contains('client')) return 'connection';
  return 'probe_failed';
}

// Mirror the native transport at redirects and HLS parent/child boundaries.
// Web media uses a separate upstream header envelope.
Map<String, String> _probeChildHeaders(
  Uri from,
  Uri to,
  Map<String, String> headers,
) => ruleChildHeaders(
  from,
  to,
  kIsWeb ? headers : headersForNetworkRedirect(from, to, headers),
);

Map<String, String> _videoProbeHeaders(Map<String, String> headers) {
  final result = withoutRuleHeader(
    withoutRuleHeader(headers, 'accept'),
    'range',
  );
  result['Accept'] = '*/*';
  result['Range'] = 'bytes=0-$_initialProbeRangeEnd';
  return result;
}

Map<String, String> _manifestProbeHeaders(Map<String, String> headers) {
  return withoutRuleHeader(headers, 'range')
    ..['Range'] = 'bytes=0-${_maxManifestProbeSampleBytes - 1}';
}

/// Short user-facing text for a probe failure.
///
/// The old fallback truncated `error.toString()` to 60 characters and shipped
/// it, which put raw exception text -- English drpy messages included -- in the
/// line list.
String _shortError(Object error) {
  if (error is NetworkSecurityException) return '网络策略不允许访问这条线路';
  if (error is StateError) return error.message;
  final text = error.toString();
  if (text.contains('SocketException')) return '网络不可用，或来源连不上';
  if (text.contains('HandshakeException')) return '安全连接建立失败';
  if (text.contains('ClientException')) return '连接被中断';
  if (text.contains('TimeoutException')) return '连接超时';
  return '暂时连不上';
}
