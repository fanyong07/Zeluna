part of '../rule_playback_resolver.dart';

// Runtime-backed TVBox engines: drpy and Android CSP.

extension _ScriptSourceResolution on _RuleLookup {
  Future<List<PlaybackLine>> _resolveDrpy() async {
    final raw = rule.rawConfig;
    final inlineSource = raw['inlineSource']?.toString() ?? '';
    final extUrl = raw['extUrl']?.toString() ?? '';
    final runtimeResult = await resolver._drpyRuntime.resolve(
      DrpyRuntimeRequest(
        ruleId: rule.id,
        keyword: subject.title,
        episodeNumber: episode.number,
        episodeTitle: episode.title,
        seasonNumber: episode.seasonNumber,
        seasonEpisodeNumber: episode.seasonEpisodeNumber,
        singleFeature:
            subject.totalEpisodes == 1 ||
            subjectContentTypeOf(subject) == SubjectContentType.movie,
        ruleSource: inlineSource,
        ruleUrl: extUrl,
        requestHeaders: filterRuleRequestHeaders(
          rule.requestHeaders,
          rule.effectiveManifest,
        ),
        credentialOrigin: rule.baseUrl,
      ),
      client: client,
      cancellationToken: cancellationToken,
    );
    if (cancelled || runtimeResult.error != null) return const [];
    if (runtimeResult.candidates.isEmpty) {
      return switch (runtimeResult.catalogueMiss) {
        DrpyCatalogueMiss.search => _unavailable(
          '没有匹配到当前条目。',
          diagnosticStatus: PlaybackDiscoveryStatus.searchMiss,
        ),
        DrpyCatalogueMiss.episode => _missingEpisode(),
        null => const [],
      };
    }

    final lines = <PlaybackLine>[];
    for (final candidate in runtimeResult.candidates) {
      if (candidate.requiresSniffing) continue;
      if (cancelled) {
        return const [];
      }
      final referer = _referer(candidate.headers) ?? '';
      final playableUrl = _normalizePlayableUrl(candidate.url, referer);
      final target = Uri.tryParse(playableUrl);
      if (target == null ||
          !const {'http', 'https'}.contains(target.scheme.toLowerCase()) ||
          target.host.isEmpty) {
        continue;
      }
      try {
        await resolver._drpyRuntime.ensurePublicUri(target);
      } catch (_) {
        continue;
      }
      final baseHeaders = _headers(referer: referer);
      final credentialOrigin = Uri.tryParse(rule.baseUrl.trim());
      final headers = credentialOrigin == null
          ? withoutRuleCredentials(baseHeaders)
          : ruleChildHeaders(credentialOrigin, target, baseHeaders);
      headers.addAll(_scriptHeaders(candidate.headers));
      final probe = await _playableCandidateStatus(playableUrl, headers);
      if (!probe.available) continue;
      lines.add(
        _lineFromProbe(
          probe,
          url: playableUrl,
          title: _scriptTitle(episode.displayTitle, candidate.lineName),
          referer: referer,
          headers: headers,
        ),
      );
    }
    return lines;
  }

  Future<List<PlaybackLine>> _resolveAndroidCsp() async {
    if (!resolver._cspBridge.isSupported) return const [];
    final raw = rule.rawConfig;
    final spiderMd5 = androidCspSpiderMd5(raw);
    final api = androidCspApi(raw);
    if (spiderMd5 == null ||
        api.isEmpty ||
        !isAuditedAndroidCspConfig(raw, fallbackApi: api)) {
      return const [];
    }

    try {
      final capabilities = await _cspCapabilities();
      final package = capabilities.packageForMd5(spiderMd5);
      if (cancelled || package == null || !package.allowsApi(api)) {
        return const [];
      }
      await _prepareCspPackage(spiderMd5);
      if (cancelled) {
        return const [];
      }

      final rawSiteKey = androidCspSiteKey(raw, rule.id);
      final siteKey = rawSiteKey.length <= 150
          ? rawSiteKey
          : '${rawSiteKey.substring(0, 120)}:${stableDigest(rule.id).substring(0, 24)}';
      final site = AndroidCspSite(
        spiderMd5: spiderMd5,
        siteKey: siteKey,
        api: api,
        ext: androidCspEncodedExt(raw),
      );
      await resolver._cspBridge.initialize(site);

      _RankedResult<Map<String, dynamic>>? bestMatch;
      for (final (preference, keyword) in _searchKeywords(subject).indexed) {
        if (cancelled) {
          return const [];
        }
        try {
          final decoded = jsonDecode(
            await resolver._cspBridge.searchContent(
              site: site,
              keyword: keyword,
              quick: false,
              page: '1',
            ),
          );
          final ranked = _rankBestTvBoxItem(
            _tvBoxItems(decoded),
            subject,
            episode,
            preference,
          );
          if (ranked != null &&
              (bestMatch == null || ranked.score > bestMatch.score)) {
            bestMatch = ranked;
          }
        } catch (_) {
          // Try the next title with its original preference.
        }
      }
      var item = bestMatch?.value;
      if (cancelled || item == null) return const [];

      if (_tvBoxPlayUrl(item).isEmpty) {
        final vodId = item['vod_id']?.toString().trim() ?? '';
        if (vodId.isEmpty) return const [];
        final details = _tvBoxItems(
          jsonDecode(
            await resolver._cspBridge.detailContent(site: site, ids: [vodId]),
          ),
        );
        if (details.isEmpty) return const [];
        item = _matchTvBoxDetail(item, details, subject, episode);
        if (item == null) return const [];
      }

      final groups = _tvBoxPlayGroups(item);
      if (cancelled || groups.isEmpty) return const [];
      final flags = androidCspVipFlags(raw);
      final movie = subjectContentTypeOf(subject) == SubjectContentType.movie;
      return _collectPlaybackCandidates(
        groups.length,
        (index) =>
            _resolveAndroidCspLine(site, groups[index], flags, movie: movie),
      );
    } catch (_) {
      // CSP failures are remembered by the rule-health layer, but are not
      // emitted as dozens of dead playback rows. The imported rule remains.
      return const [];
    }
  }

  Future<PlaybackLine?> _resolveAndroidCspLine(
    AndroidCspSite site,
    _TvBoxPlayGroup group,
    List<String> vipFlags, {
    required bool movie,
  }) async {
    final selected = _pickTvBoxEpisode(group.episodes, episode, movie: movie);
    if (selected == null) return null;
    final decoded = jsonDecode(
      await resolver._cspBridge.playerContent(
        site: site,
        flag: group.name,
        id: selected.url,
        vipFlags: vipFlags,
      ),
    );
    if (cancelled || decoded is! Map) return null;
    final result = decoded.cast<String, dynamic>();
    final rawUrl = result['url']?.toString().trim() ?? '';
    if (rawUrl.isEmpty) return null;
    final base = androidCspPinnedBase(site.spiderMd5);
    final playableUrl = _normalizePlayableUrl(rawUrl, base);
    if (!_looksPlayable(playableUrl)) return null;

    final parse = int.tryParse(result['parse']?.toString() ?? '') ?? 0;
    if (parse != 0 && !_isExplicitPlayableUrl(playableUrl)) return null;
    final playerHeaders = _scriptHeaders(result['header'] ?? result['headers']);
    final referer = _referer(playerHeaders) ?? base;
    final headers = _headers(referer: referer)..addAll(playerHeaders);
    final probe = await _playableCandidateStatus(playableUrl, headers);
    if (!probe.available) return null;
    return _lineFromProbe(
      probe,
      url: playableUrl,
      title: _scriptTitle(selected.title, group.name),
      routeKey: '${group.index}:${group.name}',
      referer: referer,
      headers: headers,
    );
  }

  String _scriptTitle(String episode, String name) =>
      '$episode · ${name.trim().isEmpty ? rule.name : name.trim()}';

  Future<AndroidCspCapabilities> _cspCapabilities() =>
      resolver._cspCapabilitiesRequest ??= resolver._cspBridge
          .getCapabilities();

  Future<void> _prepareCspPackage(String spiderMd5) async {
    final existing = resolver._cspPreparationRequests[spiderMd5];
    if (existing != null) return existing;
    late final Future<void> request;
    request = resolver._cspBridge.prepare(spiderMd5).then<void>((prepared) {
      if (prepared.md5 != spiderMd5) {
        throw const AndroidCspException(
          'csp_artifact_hash_mismatch',
          'The prepared CSP package did not match the requested digest.',
        );
      }
    });
    resolver._cspPreparationRequests[spiderMd5] = request;
    try {
      await request;
    } catch (_) {
      if (identical(resolver._cspPreparationRequests[spiderMd5], request)) {
        resolver._cspPreparationRequests.remove(spiderMd5);
      }
      rethrow;
    }
  }

  Map<String, String> _scriptHeaders(Object? value) {
    Object? decoded = value;
    if (decoded is String && decoded.trim().startsWith('{')) {
      try {
        decoded = jsonDecode(decoded);
      } catch (_) {
        return const {};
      }
    }
    if (decoded is! Map) return const {};
    final result = <String, String>{};
    for (final entry in decoded.entries) {
      final name = entry.key.toString().trim();
      final headerValue = entry.value?.toString().trim() ?? '';
      if (name.isNotEmpty && headerValue.isNotEmpty) {
        result[name] = headerValue;
      }
    }
    return result;
  }

  String? _referer(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'referer' &&
          entry.value.trim().isNotEmpty) {
        return entry.value.trim();
      }
    }
    return null;
  }
}
