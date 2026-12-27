part of '../rule_playback_resolver.dart';

// Site-specific Aikanbot and Sorani search and playback APIs.

extension _AnimeSiteApiResolution on RulePlaybackResolver {
  /// Aikanbot exposes its HLS inventory through a documented page-side JSON
  /// request.  Calling that endpoint avoids loading its ad-funded player while
  /// keeping the same search and episode selection users see in the browser.
  Future<List<PlaybackLine>> _resolveAikanbotApi(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final page = await _findAikanbotDetail(
      client,
      rule,
      _TitleQuery(subject, episode.seasonNumber),
    );
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目。')];
    }
    final detailHtml = await _get(
      client,
      page.url,
      _headers(rule: rule, referer: rule.baseUrl),
    );
    final root = _documentRoot(detailHtml);
    final videoId =
        root.querySelector('#current_id')?.attributes['value'] ?? '';
    final encryptedToken =
        root.querySelector('#e_token')?.attributes['value'] ?? '';
    final mediaType = root.querySelector('#mtype')?.attributes['value'] ?? '';
    final token = _aikanbotToken(videoId, encryptedToken);
    if (videoId.isEmpty || mediaType.isEmpty || token.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '播放清单参数无效。')];
    }
    final inventoryUrl = page.url.replace(
      path: '/api/getResN',
      queryParameters: {'videoId': videoId, 'mtype': mediaType, 'token': token},
    );
    final decoded = jsonDecode(
      await _get(
        client,
        inventoryUrl,
        _headers(rule: rule, referer: page.url.toString()),
      ),
    );
    if (decoded is! Map || decoded['state'] != 1) {
      return [_unavailableLine(rule, subject, episode, '播放清单暂时不可用。')];
    }
    final data = decoded['data'];
    final rawLines = data is Map && data['list'] is List
        ? (data['list'] as List)
        : const <Object?>[];
    final candidates = <String>[];
    for (final rawLine in rawLines) {
      if (rawLine is! Map) continue;
      final url = _aikanbotEpisodeUrl(rawLine['resData'], episode, page: page);
      if (url != null) candidates.add(url);
      // The quick collector already bounds its first wave. Keep the complete
      // inventory here so expanded lookup can visit every upstream group.
    }
    if (candidates.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '没有找到当前集的 HLS 线路。')];
    }
    final headers = _headers(rule: rule, referer: page.url.toString());
    final lines = await _collectPlaybackCandidates(
      [
        for (var index = 0; index < candidates.length; index++)
          () async {
            final url = candidates[index];
            final title = '${episode.displayTitle} · 线路 ${index + 1}';
            try {
              final probe = await _playableCandidateStatus(
                client,
                url,
                headers,
                verifyPlayable: verifyPlayable,
              );
              return _lineFromProbe(
                rule,
                episode,
                probe,
                url: url,
                title: title,
                referer: page.url.toString(),
                headers: headers,
                routeKey: '$index',
              );
            } catch (error) {
              if (_activeRulePlaybackResolveContext
                      ?.cancellationToken
                      ?.isCancelled ==
                  true) {
                return null;
              }
              return _deadLine(
                rule,
                episode,
                url: url,
                title: title,
                latency: null,
                message: _friendlyError(error),
                headers: headers,
                routeKey: '$index',
              );
            }
          },
      ],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout,
      pendingCandidate: (index) => _deadLine(
        rule,
        episode,
        url: candidates[index],
        title: '${episode.displayTitle} · 线路 ${index + 1}',
        latency: null,
        message: '线路验证未完成，仍保留在完整列表中，可重新查找。',
        headers: headers,
        routeKey: '$index',
      ),
    );
    return lines.isEmpty
        ? [_unavailableLine(rule, subject, episode, '播放线路验证失败。')]
        : lines;
  }

  Future<_ChapterPage?> _findAikanbotDetail(
    http.Client client,
    RulePlugin rule,
    _TitleQuery query,
  ) async {
    for (final keyword in _searchKeywords(query.subject)) {
      final searchUrl = Uri.parse(
        '${rule.baseUrl.replaceFirst(RegExp(r'/+$'), '')}/search',
      ).replace(queryParameters: {'q': keyword});
      final root = _documentRoot(
        await _get(
          client,
          searchUrl,
          _headers(rule: rule, referer: rule.baseUrl),
        ),
      );
      final best = _rankBestHit(
        root.querySelectorAll('a.title-text'),
        query,
        0,
        base: rule.baseUrl,
        titleOf: (node) => _cleanText(node.text),
        linkOf: (node) => node.attributes['href'] ?? '',
      );
      if (best != null) return best.value;
    }
    return null;
  }

  /// 青空次元的网页播放器会在播放时向其公开播放清单接口请求一个
  /// 短时 HLS 地址。这里复用同一套搜索、详情和清单流程，而不保存
  /// 会过期的媒体 URL。
  Future<List<PlaybackLine>> _resolveSoraniApi(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final page = await _findSoraniDetail(
      client,
      rule,
      _TitleQuery(subject, episode.seasonNumber),
    );
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目。')];
    }

    final apiHeaders = _soraniHeaders(rule);
    final decoded = jsonDecode(await _get(client, page.url, apiHeaders));
    final detail = _soraniData(decoded);
    final episodes = detail?['episodes'];
    if (episodes is! List) {
      return [_unavailableLine(rule, subject, episode, '详情页没有返回剧集列表。')];
    }
    final selected = _pickSoraniEpisode(episodes, episode, page: page);
    final episodeId = _soraniInt(selected?['episodeId']);
    if (episodeId == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前集。')];
    }
    if (selected?['isVip'] == true) {
      return [_unavailableLine(rule, subject, episode, '这一集要站点会员才能看。')];
    }

    final lineCode = rule.rawConfig['lineCode']?.toString().trim();
    final apiRoot = Uri.parse(rule.baseUrl.replaceFirst(RegExp(r'/+$'), ''));
    final playUrl = apiRoot.replace(
      path: '${apiRoot.path}/api/video/episode/$episodeId/play',
      queryParameters: {
        'lineCode': lineCode == null || lineCode.isEmpty
            ? 'anime_jp_m3u8'
            : lineCode,
      },
    );
    final playDecoded = jsonDecode(await _get(client, playUrl, apiHeaders));
    final playback = _soraniData(playDecoded);
    final mediaUrl = playback?['playUrl']?.toString().trim() ?? '';
    if (playback?['canPlay'] != true || !_looksPlayable(mediaUrl)) {
      return [_unavailableLine(rule, subject, episode, '播放清单暂时不可用。')];
    }

    final probe = await _playableCandidateStatus(
      client,
      mediaUrl,
      apiHeaders,
      verifyPlayable: verifyPlayable,
    );
    final title = '${episode.displayTitle} · 青空线路';
    return [
      _lineFromProbe(
        rule,
        episode,
        probe,
        url: mediaUrl,
        title: title,
        referer: apiHeaders['Referer'] ?? rule.baseUrl,
        headers: apiHeaders,
      ),
    ];
  }

  Future<_ChapterPage?> _findSoraniDetail(
    http.Client client,
    RulePlugin rule,
    _TitleQuery query,
  ) async {
    final root = Uri.parse(rule.baseUrl.replaceFirst(RegExp(r'/+$'), ''));
    for (final keyword in _searchKeywords(query.subject)) {
      final searchUrl = root.replace(
        path: '${root.path}/api/video',
        queryParameters: {
          'page': '1',
          'size': '20',
          'keyword': keyword,
          'enabled': 'true',
          'sortMode': 'latest',
          'sortDesc': 'true',
        },
      );
      final decoded = jsonDecode(
        await _get(client, searchUrl, _soraniHeaders(rule)),
      );
      final data = _soraniData(decoded);
      final records = data?['records'];
      if (records is! List) continue;
      final best = _rankBestHit(
        records.whereType<Map>(),
        query,
        0,
        titleOf: (record) {
          final title = record['title']?.toString().trim() ?? '';
          final alias = record['alias']?.toString().trim() ?? '';
          if (title.isEmpty) return alias;
          if (alias.isEmpty) return title;
          // A repeated bare alias must not hide the primary title's part.
          if (query.type == SubjectContentType.anime &&
              query._split.isNotEmpty) {
            final part = animeBroadcastPart(title);
            if (part != null &&
                part.title == alias &&
                query._split.contains(part)) {
              return title;
            }
          }
          return '$title / $alias';
        },
        linkOf: (record) {
          final id = _soraniInt(record['id']);
          return id == null
              ? ''
              : root.replace(path: '${root.path}/api/video/$id').toString();
        },
      );
      if (best != null) return best.value;
    }
    return null;
  }

  Map<String, dynamic>? _soraniData(Object? decoded) {
    if (decoded is! Map) return null;
    final data = decoded['data'];
    return data is Map ? data.cast<String, dynamic>() : null;
  }

  Map<dynamic, dynamic>? _pickSoraniEpisode(
    List<dynamic> episodes,
    AnimeEpisode episode, {
    required _ChapterPage page,
  }) {
    final entries = episodes.whereType<Map>().toList(growable: false);
    final ordered = entries.any((row) => row['episodeOrder'] != null);
    // A provider order is authoritative. Fractional specials and missing
    // slots must not turn into an ordinary episode by rounding or indexing.
    final season = page.movie ? null : episode.seasonNumber;
    return matchingEpisodes(
      entries,
      episode,
      (row) {
        final name = (row['episodeName'] ?? row['title'] ?? '').toString();
        if (!ordered) return name;
        if (season != null) {
          final named = seasonNumberInLabel(name);
          if (named != null && named != season) return '';
        }
        return _soraniInt(row['episodeOrder'])?.toString() ?? '';
      },
      ordered: !ordered && entries.length == episodes.length,
      movie: page.movie && !ordered,
      broadcast: page.broadcast,
    ).singleOrNull;
  }

  int? _soraniInt(Object? value) {
    final n = value is num ? value : num.tryParse(value?.toString() ?? '');
    return n != null && n.isFinite && n > 0 && n == n.truncate()
        ? n.toInt()
        : null;
  }

  Map<String, String> _soraniHeaders(RulePlugin rule) {
    final rawOrigin = rule.searchUrl.trim().isNotEmpty
        ? rule.searchUrl.trim()
        : rule.baseUrl.trim();
    final parsed = Uri.tryParse(rawOrigin);
    final origin = parsed != null && parsed.hasScheme && parsed.host.isNotEmpty
        ? '${parsed.scheme}://${parsed.authority}'
        : '';
    return {
      ..._headers(rule: rule, referer: origin.isEmpty ? '' : '$origin/'),
      if (origin.isNotEmpty) 'Origin': origin,
      'Accept': 'application/json, text/plain, */*',
    };
  }

  /// Resolves declarative public HTML/JSON catalog endpoints that map a
  /// chapter ID to an HLS playlist without WebView execution or credentials.
  Future<List<PlaybackLine>> _resolveXgCartoonApi(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final baseRoot = rule.baseUrl.trim().replaceFirst(RegExp(r'/+$'), '');
    final videoBase = (rule.rawConfig['videoBaseUrl']?.toString() ?? '')
        .trim()
        .replaceFirst(RegExp(r'/+$'), '');
    final mediaBase = (rule.rawConfig['mediaBaseUrl']?.toString() ?? '')
        .trim()
        .replaceFirst(RegExp(r'/+$'), '');
    final expectedPlayerHost = (rule.rawConfig['playerHost']?.toString() ?? '')
        .trim()
        .toLowerCase();
    if (baseRoot.isEmpty || videoBase.isEmpty || mediaBase.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '站点接口配置不完整。')];
    }

    final page = await _findXgCartoonDetail(
      client,
      rule,
      baseRoot,
      _TitleQuery(subject, episode.seasonNumber),
    );
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目。')];
    }

    final detailHtml = await _get(
      client,
      page.url,
      _headers(rule: rule, referer: '$baseRoot/'),
    );
    final root = _documentRoot(detailHtml);
    final chapterAnchors = root.querySelectorAll(
      '.detail-right__volumes a.goto-chapter[href]',
    );
    final anchors = chapterAnchors.isNotEmpty
        ? chapterAnchors
        : root.querySelectorAll('a.goto-chapter[href]');
    final chapters = <({String label, String chapterId})>[];
    final seenChapterIds = <String>{};
    for (final anchor in anchors) {
      final href = anchor.attributes['href']?.trim() ?? '';
      if (href.isEmpty) continue;
      final chapterUri = Uri.tryParse(href);
      final chapterId = chapterUri?.queryParameters['chapter_id']?.trim() ?? '';
      if (chapterId.isEmpty ||
          !RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(chapterId) ||
          !seenChapterIds.add(chapterId)) {
        continue;
      }
      final label = _cleanText(
        anchor.text.trim().isNotEmpty
            ? anchor.text
            : (anchor.attributes['title'] ?? ''),
      );
      chapters.add((label: label, chapterId: chapterId));
    }
    if (chapters.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '详情页未找到分集列表。')];
    }

    final matched = matchingEpisodes(
      chapters,
      episode,
      (item) => item.label,
      movie: page.movie,
      broadcast: page.broadcast,
    );
    if (matched.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '没有找到当前集。')];
    }

    final videoOriginUri = Uri.tryParse(videoBase);
    final videoOrigin =
        videoOriginUri != null &&
            videoOriginUri.hasScheme &&
            videoOriginUri.host.isNotEmpty
        ? '${videoOriginUri.scheme}://${videoOriginUri.authority}'
        : videoBase;

    final lines = await _collectPlaybackCandidates(
      [
        for (var index = 0; index < matched.length && index < 3; index++)
          () async {
            final chapter = matched[index];
            final pframeEndpoint =
                Uri.parse('$videoBase/user/amp/content_pframe_url').replace(
                  queryParameters: {
                    'chapter_id': chapter.chapterId,
                    'level': 'middle',
                    'expires': '3600',
                  },
                );
            final rawBody = await _get(client, pframeEndpoint, {
              ..._headers(rule: rule, referer: '$videoBase/'),
              'Accept': 'application/json, text/plain, */*',
            });
            final decoded = jsonDecode(rawBody);
            if (decoded is! Map || decoded['result'] != true) return null;
            final data = decoded['data'];
            String? rawPframe;
            if (data is String) {
              rawPframe = data.trim();
            } else if (data is Map) {
              for (final key in const [
                'url',
                'player_url',
                'pframe_url',
                'video_url',
              ]) {
                final value = data[key]?.toString().trim() ?? '';
                if (value.isNotEmpty) {
                  rawPframe = value;
                  break;
                }
              }
            }
            if (rawPframe == null || rawPframe.isEmpty) return null;
            final normalizedPframe = rawPframe.replaceAll('&amp;', '&').trim();
            final pframeUri = Uri.tryParse(
              normalizedPframe.startsWith('//')
                  ? 'https:$normalizedPframe'
                  : normalizedPframe,
            );
            if (pframeUri == null ||
                pframeUri.scheme.toLowerCase() != 'https') {
              return null;
            }
            if (expectedPlayerHost.isNotEmpty &&
                pframeUri.host.toLowerCase() != expectedPlayerHost) {
              return null;
            }
            final vid = pframeUri.queryParameters['vid']?.trim() ?? '';
            if (vid.isEmpty || !RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(vid)) {
              return null;
            }
            final mediaUrl = '$mediaBase/$vid/playlist.m3u8';
            final mediaHeaders = <String, String>{
              ..._headers(rule: rule, referer: '$videoOrigin/'),
              if (rule.effectiveManifest.customOrigin) 'Origin': videoOrigin,
            };
            final probe = await _playableCandidateStatus(
              client,
              mediaUrl,
              mediaHeaders,
              verifyPlayable: verifyPlayable,
            );
            final title = chapter.label.isEmpty
                ? episode.displayTitle
                : '${episode.displayTitle} · ${chapter.label}';
            return _lineFromProbe(
              rule,
              episode,
              probe,
              url: mediaUrl,
              title: title,
              referer: '$videoOrigin/',
              headers: mediaHeaders,
              routeKey: chapter.chapterId,
              requiresClientProbe: true,
            );
          },
      ],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout,
    );
    return lines.isEmpty
        ? [_unavailableLine(rule, subject, episode, '播放线路验证失败。')]
        : lines;
  }

  Future<_ChapterPage?> _findXgCartoonDetail(
    http.Client client,
    RulePlugin rule,
    String baseRoot,
    _TitleQuery query,
  ) async {
    for (final keyword in _searchKeywords(query.subject)) {
      final searchUrl = Uri.parse(
        '$baseRoot/search',
      ).replace(queryParameters: {'q': keyword});
      final root = _documentRoot(
        await _get(
          client,
          searchUrl,
          _headers(rule: rule, referer: '$baseRoot/'),
        ),
      );
      final best = _rankBestHit(
        root.querySelectorAll('.topic-list-box'),
        query,
        0,
        base: '$baseRoot/',
        titleOf: (box) {
          final title = box.querySelector('.topic-list-item__info .h3')?.text;
          final fallback = title == null || title.trim().isEmpty;
          return _cleanText(
            fallback
                ? box.querySelector('a[href*="/detail/"]')?.text ?? ''
                : title,
          );
        },
        linkOf: (box) =>
            box
                .querySelector('a[href*="/detail/"]')
                ?.attributes['href']
                ?.trim() ??
            '',
      );
      if (best != null) return best.value;
    }
    return null;
  }
}

String _aikanbotToken(String videoId, String encryptedToken) {
  if (videoId.length < 4 || encryptedToken.isEmpty) return '';
  var remaining = encryptedToken;
  final chunks = <String>[];
  for (final digit in videoId.substring(videoId.length - 4).codeUnits) {
    if (digit < 48 || digit > 57) return '';
    final offset = (digit - 48) % 3 + 1;
    if (remaining.length < offset + 8) return '';
    chunks.add(remaining.substring(offset, offset + 8));
    remaining = remaining.substring(offset + 8);
  }
  return chunks.join();
}

String? _aikanbotEpisodeUrl(
  Object? raw,
  AnimeEpisode episode, {
  required _ChapterPage page,
}) {
  if (raw is! String || raw.trim().isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return null;
  }
  if (decoded is! List) return null;
  for (final group in decoded) {
    if (group is! Map) continue;
    final entries = group['url']?.toString().split('#') ?? const <String>[];
    final matched = matchingEpisodes(
      entries,
      episode,
      (entry) => entry.split(r'$').first,
      movie: page.movie,
      broadcast: page.broadcast,
    );
    for (final entry in matched) {
      final separator = entry.indexOf(r'$');
      if (separator < 0) continue;
      final url = entry.substring(separator + 1).trim();
      if (_looksPlayable(url)) return url;
    }
  }
  return null;
}
