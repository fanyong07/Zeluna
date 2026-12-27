part of '../rule_playback_resolver.dart';

// Kazumi and XBPQ page rules and shared HTML/media URL helpers.

extension _PageSourceResolution on RulePlaybackResolver {
  Future<List<PlaybackLine>> _resolveKazumi(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final config = rule.kazumi;
    if (config == null) {
      return [_unavailableLine(rule, subject, episode, '这个来源的解析设置不全，用不了。')];
    }

    final query = _TitleQuery(subject, episode.seasonNumber);
    final page = await _findDetail(
      _searchKeywords(subject),
      (word, index) =>
          _searchKazumiKeyword(client, rule, config, query, word, index),
    );
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目的详情页。')];
    }

    if (config.chapterMode.toLowerCase() == 'api') {
      return _resolveKazumiApiChapters(
        client,
        rule,
        config,
        episode,
        page,
        verifyPlayable: verifyPlayable,
      );
    }

    final detailHtml = await _get(
      client,
      page.url,
      _headers(rule: rule, referer: rule.baseUrl, userAgent: config.userAgent),
    );
    final detailRoot = _documentRoot(detailHtml);
    final roadNodes = _xpathNodes(detailRoot, config.chapterRoads);
    if (roadNodes.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '详情页没有解析到播放线路。')];
    }
    return _resolvePageLines(
      client,
      rule,
      subject,
      episode,
      page.url,
      roadNodes,
      (road) {
        final node = matchingEpisodes(
          _xpathNodes(road, config.chapterResult),
          episode,
          (node) => node.text ?? '',
          movie: page.movie,
          broadcast: page.broadcast,
        ).firstOrNull;
        return node == null
            ? null
            : _EpisodeLink(title: '', url: _nodeHref(node));
      },
      userAgent: config.userAgent,
      verifyPlayable: verifyPlayable,
      verifyQuickCandidates: !verifyPlayable && roadNodes.length > 1,
    );
  }

  Future<List<PlaybackLine>> _resolveKazumiApiChapters(
    http.Client client,
    RulePlugin rule,
    KazumiParserConfig config,
    AnimeEpisode episode,
    _ChapterPage page, {
    required bool verifyPlayable,
  }) async {
    final source = page.url.toString();
    final api = config.chapterApiConfig;
    final uri = kazumiApiUri(api, {'source': source});
    final decoded = jsonDecode(
      await _get(
        client,
        uri,
        _headers(
          rule: rule,
          referer: rule.baseUrl,
          userAgent: config.userAgent,
        ),
      ),
    );
    final groups = <_TvBoxPlayGroup>[];
    if (api['format'] == 'delimited') {
      final roadSeparator = api['roadSeparator']?.toString() ?? r'$$$';
      final episodeSeparator = api['episodeSeparator']?.toString() ?? '#';
      final fieldSeparator = api['fieldSeparator']?.toString() ?? r'$';
      if ([
        roadSeparator,
        episodeSeparator,
        fieldSeparator,
      ].any((s) => s.isEmpty)) {
        return const [];
      }
      final names = kazumiJsonValue(
        decoded,
        api['roadNamesPath'],
      ).split(roadSeparator);
      final roads = kazumiJsonValue(
        decoded,
        api['roadEpisodesPath'],
      ).split(roadSeparator);
      for (var i = 0; i < roads.length && i < 100; i++) {
        final episodes = <_EpisodeLink>[];
        for (final text in roads[i].split(episodeSeparator).take(2000)) {
          final split = text.indexOf(fieldSeparator);
          if (split < 1) continue;
          episodes.add(
            _EpisodeLink(
              title: text.substring(0, split),
              url: text.substring(split + fieldSeparator.length),
            ),
          );
        }
        groups.add(
          _TvBoxPlayGroup(
            name: i < names.length ? names[i] : '',
            episodes: episodes,
            index: i,
          ),
        );
      }
    } else if (api['format'] == 'nested') {
      for (final road in kazumiJsonNodes(
        decoded,
        api['roadsPath']?.toString() ?? '',
      ).take(100)) {
        final episodes = <_EpisodeLink>[];
        for (final item in kazumiJsonNodes(
          road,
          api['episodesPath']?.toString() ?? '',
        )) {
          final name = kazumiJsonValue(item, api['episodeNamePath']);
          final id = kazumiJsonValue(item, api['episodeUrlPath']);
          if (id.isEmpty) continue;
          final page = api['episodePage'];
          final url = page is Map
              ? kazumiApiTemplate(page['url']?.toString() ?? '', {
                  'source': source,
                  'episodeUrl': id,
                })
              : id;
          if (url.isNotEmpty) {
            episodes.add(_EpisodeLink(title: name, url: url));
          }
        }
        groups.add(
          _TvBoxPlayGroup(
            name: kazumiJsonValue(road, api['roadNamePath']),
            episodes: episodes,
            index: groups.length,
          ),
        );
      }
    }
    return _collectPlaybackCandidates(
      [
        for (final group in groups)
          () async {
            final selected = _pickTvBoxEpisode(
              group.episodes,
              episode,
              movie: page.movie,
              broadcast: page.broadcast,
            );
            if (selected == null) return null;
            final target = Uri.parse(_absoluteUrl(selected.url, rule.baseUrl));
            ResolvedRuleMedia? resolved;
            if (_isExplicitPlayableUrl(target.toString())) {
              if (!RuleUrlPolicy(
                rule.effectiveManifest,
              ).allows(target, RuleUrlPurpose.media)) {
                return null;
              }
              resolved = ResolvedRuleMedia(
                target.toString(),
                Uri.parse(rule.baseUrl),
                _headers(
                  rule: rule,
                  referer: rule.baseUrl,
                  userAgent: config.userAgent,
                ),
              );
            } else {
              final body = await _get(
                client,
                target,
                _headers(
                  rule: rule,
                  referer: rule.baseUrl,
                  userAgent: config.userAgent,
                ),
              );
              resolved = await _resolveRuleMedia(
                client,
                rule,
                body,
                target.toString(),
                userAgent: config.userAgent,
              );
            }
            if (resolved == null) return null;
            final probe = await _playableCandidateStatus(
              client,
              resolved.url,
              resolved.headers,
              verifyPlayable: verifyPlayable,
            );
            if (!probe.available) return null;
            return _availableLine(
              rule,
              episode,
              url: resolved.url,
              title: '${episode.displayTitle} · ${group.name}',
              probe: probe,
              referer: resolved.referer.toString(),
              headers: resolved.headers,
              routeKey: '${group.index}',
            );
          },
      ],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout,
    );
  }

  Future<ResolvedRuleMedia?> _resolveRuleMedia(
    http.Client client,
    RulePlugin rule,
    String body,
    String page, {
    String userAgent = '',
    String? initialCandidate,
  }) =>
      RuleMediaResolver(
        readPage: (uri, headers) => _get(client, uri, headers),
        extract: (value, base) {
          final raw =
              (value == body ? initialCandidate : null) ??
              _extractPlayableUrl(value, base);
          if (raw != null && _looksPlayable(raw)) {
            return _normalizePlayableUrl(raw, base);
          }
          return _isExplicitPlayableUrl(value)
              ? _normalizePlayableUrl(value, base)
              : null;
        },
        headersFor: (referer) => _headers(
          rule: rule,
          referer: referer.toString(),
          userAgent: userAgent,
        ),
        sniffer: _animekoWebViewSniffer,
      ).resolve(
        page: Uri.parse(page),
        body: body,
        manifest: _effectiveScopeManifest(rule),
        allowSniffing: !rule.requiresCaptcha,
        cancellationToken: _activeRulePlaybackResolveContext?.cancellationToken,
        budget: timeout,
      );

  Future<List<PlaybackLine>> _resolvePageLines<T>(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode,
    Uri detailUrl,
    List<T> groups,
    _EpisodeLink? Function(T) select, {
    required bool verifyPlayable,
    bool verifyQuickCandidates = false,
    String userAgent = '',
    String? jumpPlayLink,
  }) async {
    // Keep selection inside the scheduler. A quick winner avoids parsing
    // unneeded groups, and a malformed group cannot discard its siblings.
    Future<PlaybackLine?> resolve(int index) async {
      final link = select(groups[index]);
      if (link == null || link.url.isEmpty) return null;
      final page = _absoluteUrl(link.url, detailUrl.toString());
      final html = await _get(
        client,
        Uri.parse(page),
        _headers(rule: rule, referer: detailUrl.toString()),
      );
      final media = await _resolveRuleMedia(
        client,
        rule,
        html,
        page,
        userAgent: userAgent,
        initialCandidate: jumpPlayLink == null
            ? null
            : _extractByWildcardRule(html, jumpPlayLink),
      );
      if (media == null) return null;
      final probe = await _playableCandidateStatus(
        client,
        media.url,
        media.headers,
        verifyPlayable: verifyPlayable,
        verifyExplicitMedia: verifyQuickCandidates,
      );
      return _lineFromProbe(
        rule,
        episode,
        probe,
        url: media.url,
        title:
            '${link.title.isEmpty ? episode.displayTitle : link.title} · 线路${index + 1}',
        referer: media.referer.toString(),
        headers: media.headers,
        routeKey: '$index',
      );
    }

    final lines = await _collectPlaybackCandidates(
      [for (var i = 0; i < groups.length; i++) () => resolve(i)],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout,
      preferredQuickCandidate: verifyQuickCandidates
          ? _isHlsPlaybackLine
          : null,
    );

    if (lines.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '找到详情页，但当前集没有解析到直链。')];
    }
    return lines;
  }

  Future<_RankedPage?> _searchKazumiKeyword(
    http.Client client,
    RulePlugin rule,
    KazumiParserConfig config,
    _TitleQuery query,
    String keyword,
    int preference,
  ) async {
    if (config.searchMode.toLowerCase() == 'api') {
      final api = config.searchApiConfig;
      final uri = kazumiApiUri(api, {'keyword': keyword});
      final decoded = jsonDecode(
        await _get(
          client,
          uri,
          _headers(
            rule: rule,
            referer: rule.baseUrl,
            userAgent: config.userAgent,
          ),
        ),
      );
      final template = api['sourceTemplate']?.toString().trim() ?? '';
      final chapterApi = config.chapterMode.toLowerCase() == 'api';
      return _rankBestHit(
        kazumiJsonNodes(decoded, api['listPath']?.toString() ?? ''),
        query,
        preference,
        base: chapterApi ? null : rule.baseUrl,
        titleOf: (item) => kazumiJsonValue(item, api['namePath']),
        linkOf: (item) {
          final source = kazumiJsonValue(item, api['sourcePath']);
          if (source.isEmpty || chapterApi || template.isEmpty) return source;
          return kazumiApiTemplate(template, {'source': source});
        },
      );
    }
    final searchUrl = _searchUrl(rule.searchUrl, keyword);
    final searchHtml = await _get(
      client,
      Uri.parse(searchUrl),
      _headers(rule: rule, referer: rule.baseUrl, userAgent: config.userAgent),
    );
    final root = _documentRoot(searchHtml);
    return _rankBestHit(
      _xpathNodes(root, config.searchList),
      query,
      preference,
      base: rule.baseUrl,
      titleOf: (item) => _xpathText(item, config.searchName),
      linkOf: (item) => _xpathHref(item, config.searchResult),
    );
  }

  Future<List<PlaybackLine>> _resolveXbpq(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final config = rule.xbpq;
    if (config == null) {
      return [_unavailableLine(rule, subject, episode, '这个来源的解析设置不全，用不了。')];
    }

    final query = _TitleQuery(subject, episode.seasonNumber);
    final page = await _findDetail(
      _searchKeywords(subject),
      (word, index) =>
          _searchXbpqKeyword(client, rule, config, query, word, index),
    );
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目的详情页。')];
    }

    final detailHtml = await _get(
      client,
      page.url,
      _headers(rule: rule, referer: rule.baseUrl),
    );
    final groups = _segmentsByRule(detailHtml, config.playArray).toList();
    if (groups.isEmpty) groups.add(detailHtml);
    final titleOf = _fieldReader(config.playTitle);
    final linkOf = _fieldReader(config.playLink);
    return _resolvePageLines(
      client,
      rule,
      subject,
      episode,
      page.url,
      groups,
      (group) {
        final rows = _segmentsByRule(group, config.playList).toList();
        final row = matchingEpisodes(
          config.reverseEpisodes ? rows.reversed.toList() : rows,
          episode,
          config.playTitle.isEmpty ? _cleanText : titleOf,
          movie: page.movie,
          broadcast: page.broadcast,
        ).firstOrNull;
        return row == null
            ? null
            : _EpisodeLink(title: _cleanText(titleOf(row)), url: linkOf(row));
      },
      jumpPlayLink: config.jumpPlayLink,
      verifyPlayable: verifyPlayable,
    );
  }

  Future<_RankedPage?> _searchXbpqKeyword(
    http.Client client,
    RulePlugin rule,
    XbpqParserConfig config,
    _TitleQuery query,
    String keyword,
    int preference,
  ) async {
    final searchUri = Uri.parse(_searchUrl(rule.searchUrl, keyword));
    final searchHtml = config.searchPostBody.trim().isEmpty
        ? await _get(
            client,
            searchUri,
            _headers(rule: rule, referer: rule.baseUrl),
          )
        : await _post(
            client,
            searchUri,
            _searchBody(config.searchPostBody, keyword),
            _headers(rule: rule, referer: rule.baseUrl),
          );
    final titleOf = _fieldReader(config.searchTitle);
    return _rankBestHit(
      _segmentsByRule(searchHtml, config.searchArray),
      query,
      preference,
      base: rule.baseUrl,
      titleOf: (segment) => _cleanText(titleOf(segment)),
      linkOf: _fieldReader(config.searchLink),
    );
  }
}

dom.Element _documentRoot(String html) {
  final root = html_parser.parse(html).documentElement;
  if (root == null) throw const FormatException('空 HTML');
  return root;
}

final _simpleDescendant = RegExp(
  r'''^//([a-z][a-z0-9]*)(?:\[@(class|id)=(['"])([A-Za-z0-9_-]+)\3\])?$''',
);

List<dom.Node> _xpathNodes(dom.Node root, String xpath) {
  if (xpath.trim().isEmpty) return const [];
  final simple = _simpleDescendant.firstMatch(xpath);
  if (simple != null) {
    // The generic XPath engine deduplicates every visited node by a linear
    // scan. A single descendant step in a tree cannot visit a node twice.
    // Match each parent's children before descending, as the engine does.
    final tag = simple[1];
    final attribute = simple[2];
    final value = simple[4];
    final pending = [root];
    final result = <dom.Node>[];
    while (pending.isNotEmpty) {
      final children = pending.removeLast().nodes;
      for (final child in children) {
        if (child is dom.Element &&
            child.localName == tag &&
            (attribute == null || child.attributes[attribute] == value)) {
          result.add(child);
        }
      }
      for (var i = children.length - 1; i >= 0; i--) {
        final child = children[i];
        if (child is dom.Element && child.nodes.isNotEmpty) pending.add(child);
      }
    }
    return result;
  }
  try {
    return HtmlXPath.node(
      root,
    ).query(xpath).nodes.map((item) => item.node).toList();
  } catch (_) {
    return const [];
  }
}

String _xpathText(dom.Node root, String xpath) {
  final nodes = _xpathNodes(root, xpath);
  if (nodes.isEmpty) return '';
  return _cleanText(nodes.first.text ?? '');
}

String _xpathHref(dom.Node root, String xpath) {
  final attr = _xpathAttr(root, '$xpath/@href');
  if (attr.isNotEmpty) return attr;
  final nodes = _xpathNodes(root, xpath);
  if (nodes.isEmpty) return '';
  return _nodeHref(nodes.first);
}

String _xpathAttr(dom.Node root, String xpath) {
  if (xpath.trim().isEmpty) return '';
  try {
    final result = HtmlXPath.node(root).query(xpath).attr;
    return result?.trim() ?? '';
  } catch (_) {
    return '';
  }
}

String _nodeHref(dom.Node node) {
  if (node is! dom.Element) return '';
  return (node.attributes['href'] ??
          node.attributes['data-href'] ??
          node.attributes['data-url'] ??
          '')
      .trim();
}

Iterable<String> _segmentsByRule(String source, String rule) sync* {
  final parts = rule.split('&&');
  if (parts.length != 2) return;
  final start = parts.first;
  final end = parts.last;
  if (start.isEmpty || end.isEmpty) return;
  var offset = 0;
  while (offset < source.length) {
    final startIndex = source.indexOf(start, offset);
    if (startIndex < 0) break;
    final endIndex = source.indexOf(end, startIndex + start.length);
    if (endIndex < 0) break;
    yield source.substring(startIndex, endIndex + end.length);
    offset = endIndex + end.length;
  }
}

String Function(String) _fieldReader(String rule) {
  final parts = rule.split('&&');
  if (parts.length != 2) return (_) => '';
  final start = parts.first;
  final end = parts.last;
  return (source) {
    final startIndex = start.isEmpty ? 0 : source.indexOf(start);
    if (startIndex < 0) return '';
    final valueStart = startIndex + start.length;
    final endIndex = end.isEmpty
        ? source.length
        : source.indexOf(end, valueStart);
    if (endIndex < 0) return '';
    return source.substring(valueStart, endIndex).trim();
  };
}

String? _extractByWildcardRule(String source, String rule) {
  if (rule.trim().isEmpty) return null;
  final parts = rule.split('&&');
  if (parts.length != 2) return null;
  final startRule = parts.first;
  final end = parts.last;
  var cursor = 0;
  for (final marker in startRule.split('*')) {
    if (marker.isEmpty) continue;
    final index = source.indexOf(marker, cursor);
    if (index < 0) return null;
    cursor = index + marker.length;
  }
  final endIndex = end.isEmpty ? source.length : source.indexOf(end, cursor);
  if (endIndex < 0) return null;
  final value = _decodePlayerUrl(source.substring(cursor, endIndex));
  return value.isEmpty ? null : value;
}

/// The chapter bridge may inspect the current player, not arbitrary URLs from
/// the page (which often include preroll adverts and next-episode prefetch).
String? _extractCurrentChapterMedia(String body, String baseUrl) {
  String? media(Object? raw) {
    final text = raw?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    final normalized = _normalizePlayableUrl(text, baseUrl);
    return _isExplicitPlayableUrl(normalized) ? normalized : null;
  }

  final text = body.trim();
  if (text.startsWith('https://') || text.startsWith('http://')) {
    if (!RegExp(r'[\s<>]').hasMatch(text)) return media(text);
  }
  final player = RegExp(r'\bplayer_\w+\s*=\s*').firstMatch(text);
  if (player != null) {
    final start = text.indexOf('{', player.end);
    if (start < 0) return null;
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for (var i = start; i < text.length; i++) {
      final char = text[i];
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (char == r'\') {
          escaped = true;
        } else if (char == '"') {
          quoted = false;
        }
      } else if (char == '"') {
        quoted = true;
      } else if (char == '{') {
        depth++;
      } else if (char == '}' && --depth == 0) {
        return media(_playerJsonUrl(text.substring(start, i + 1)));
      }
    }
    return null;
  }
  if (text.startsWith('{')) {
    try {
      final json = jsonDecode(text);
      if (json is Map) {
        return media(_decodePlayerUrl(json['url'], json['encrypt']));
      }
    } on FormatException {
      return null;
    }
  }
  final document = html_parser.parse(body);
  for (final element in document.querySelectorAll(
    'video[src], video source[src]',
  )) {
    final found = media(element.attributes['src']);
    if (found != null) return found;
  }
  return null;
}

String? _extractPlayableUrl(String html, String baseUrl) {
  final baseUri = Uri.tryParse(baseUrl);
  final baseHost = baseUri?.host.toLowerCase() ?? '';
  final normalizedBase = baseUrl.trim().replaceFirst(RegExp(r'#.*$'), '');

  bool looksLikeNonMediaPath(Uri uri) {
    final path = uri.path.toLowerCase();
    return RegExp(
          r'\.(?:html?|php|jsp|aspx?|css|m?js|json|xml|txt|jpe?g|png|gif|webp|svg|ico|bmp|avif|woff2?|ttf|eot|pdf|zip|rar|7z|apk)$',
        ).hasMatch(path) ||
        RegExp(
          r'^/(?:play|vodplay|detail|voddetail|bangumi|subject|anime)/',
        ).hasMatch(path);
  }

  bool acceptsCandidate(
    String raw,
    String normalized, {
    required bool fromPlayerConfig,
  }) {
    if (!_looksPlayable(normalized)) return false;
    if (_isExplicitPlayableUrl(normalized)) return true;
    final candidateUri = Uri.tryParse(normalized);
    if (candidateUri == null) return false;
    if (looksLikeNonMediaPath(candidateUri)) return false;
    final candidateHost = candidateUri.host.toLowerCase();
    if (!fromPlayerConfig) {
      // Generic JSON "url" fields (e.g. canonical JSON-LD links, schema roots,
      // cover images) on the page's own origin or bare domain roots are web
      // metadata rather than media streams.
      if (baseHost.isNotEmpty && candidateHost == baseHost) return false;
      final path = candidateUri.path.trim();
      if ((path.isEmpty || path == '/') && candidateUri.query.isEmpty) {
        return false;
      }
      return true;
    }
    if (baseHost.isNotEmpty && candidateHost == baseHost) {
      final cleanCandidate = normalized.trim().replaceFirst(
        RegExp(r'#.*$'),
        '',
      );
      if (cleanCandidate == normalizedBase) return false;
    }
    return true;
  }

  for (final match in RegExp(
    r'var\s+player_\w+\s*=\s*(\{.*?\})\s*(?:;|</script)',
    dotAll: true,
  ).allMatches(html)) {
    final object = match.group(1);
    if (object == null) continue;
    final url = _playerJsonUrl(object);
    if (url != null &&
        url.isNotEmpty &&
        _isUrlLikeMediaCandidate(url, allowRootRelative: true)) {
      final normalized = _normalizePlayableUrl(url, baseUrl);
      if (acceptsCandidate(url, normalized, fromPlayerConfig: true)) {
        return normalized;
      }
    }
  }

  for (final match in RegExp(
    r'"url"\s*:\s*"([^"]+)"',
    dotAll: true,
  ).allMatches(html)) {
    final url = _decodePlayerUrl(match.group(1) ?? '');
    if (_isUrlLikeMediaCandidate(url)) {
      final normalized = _normalizePlayableUrl(url, baseUrl);
      if (acceptsCandidate(url, normalized, fromPlayerConfig: false)) {
        return normalized;
      }
    }
  }

  final directMatch = RegExp(
    r'https?:\\?/\\?/[^\s"<>]+?\.(?:m3u8|mpd|mp4|webm|mkv|flv|m4v)(?:\?[^\s"<>]*)?',
    caseSensitive: false,
  ).firstMatch(html);
  if (directMatch == null) return null;
  return _normalizePlayableUrl(
    _decodePlayerUrl(directMatch.group(0) ?? ''),
    baseUrl,
  );
}

bool _isUrlLikeMediaCandidate(String raw, {bool allowRootRelative = false}) {
  final lower = raw.trim().toLowerCase();
  if (lower.isEmpty) return false;
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('//')) {
    return true;
  }
  if (!lower.startsWith('/')) return false;
  return allowRootRelative || _isExplicitPlayableUrl(lower);
}

String? _playerJsonUrl(String source) {
  try {
    final decoded = jsonDecode(source);
    if (decoded is Map) {
      return _decodePlayerUrl(decoded['url'], decoded['encrypt']);
    }
  } catch (_) {
    final match = RegExp(
      r'''['"]url['"]\s*:\s*['"]([^'"]+)['"]''',
    ).firstMatch(source);
    if (match != null) return _decodePlayerUrl(match.group(1));
  }
  return null;
}

String _decodePlayerUrl(Object? raw, [Object? encrypt]) {
  var text = raw?.toString().trim() ?? '';
  if (text.isEmpty) return '';
  text = text.replaceAll(r'\/', '/').replaceAll(r'\\/', '/');
  text = text.replaceAll(r'\u002F', '/').replaceAll(r'\u002f', '/');

  final encryptValue = encrypt?.toString();
  if (encryptValue == '2') {
    final compact = text.replaceAll(RegExp(r'\s+'), '');
    try {
      final normalized = base64.normalize(
        compact.replaceAll('-', '+').replaceAll('_', '/'),
      );
      text = utf8.decode(base64Decode(normalized));
    } catch (_) {
      return text;
    }
  }
  final lower = text.toLowerCase();
  final needsPercentDecode =
      encryptValue == '1' ||
      lower.startsWith('http%3a') ||
      lower.startsWith('https%3a') ||
      lower.startsWith('%68%74%74%70') ||
      (encryptValue == '2' &&
          !lower.startsWith('http://') &&
          !lower.startsWith('https://') &&
          text.contains('%'));
  if (needsPercentDecode) {
    // MacCMS encrypt=1/2 uses JS escape(), which emits %uXXXX for non-ASCII
    // characters and mixes %XX percent escapes. Decode %uXXXX first, then
    // decode contiguous %XX runs so raw non-ASCII characters never trip
    // Dart's ASCII-only Uri.decodeFull validator.
    final unescaped = text.replaceAllMapped(
      RegExp(r'%u([0-9a-fA-F]{4})'),
      (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 16)),
    );
    text = unescaped.replaceAllMapped(RegExp(r'(?:%[0-9a-fA-F]{2})+'), (match) {
      final token = match.group(0)!;
      try {
        return Uri.decodeComponent(token);
      } catch (_) {
        return token;
      }
    });
  }
  return text;
}

String _normalizePlayableUrl(String url, String baseUrl) {
  final decoded = _decodePlayerUrl(url);
  if (decoded.isEmpty) return decoded;
  return _absoluteUrl(decoded, baseUrl);
}

bool _looksPlayable(String url) {
  final lower = url.toLowerCase();
  if (lower.startsWith('magnet:') || lower.contains('ed2k://')) return false;
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    return false;
  }
  if (_isExplicitPlayableUrl(lower)) return true;
  return !lower.endsWith('.html') && !lower.contains('/vodplay/');
}

bool _isExplicitPlayableUrl(String url) {
  final lower = url.toLowerCase();
  return RegExp(
        r'\.(?:m3u8|mpd|mp4|webm|mkv|flv|m4v)(?:$|[?#])',
        caseSensitive: false,
      ).hasMatch(lower) ||
      lower.contains('/m3u8') ||
      lower.contains('type=m3u8');
}

String? _pageHref(String raw, String base) {
  try {
    final url = _absoluteUrl(raw, base);
    return url.isEmpty || Uri.tryParse(url) == null ? null : url;
  } on FormatException {
    // A malformed link cannot invalidate every other row on the page.
    return null;
  }
}

String _absoluteUrl(String value, String baseUrl) {
  final text = _decodePlayerUrl(value).trim();
  if (text.isEmpty) return '';
  if (text.startsWith('//')) return 'https:$text';
  final base = Uri.tryParse(baseUrl);
  final uri = Uri.tryParse(text);
  if (uri != null && uri.hasScheme) {
    // Some reverse-proxied HTTPS sites (e.g. AGE) emit `http://` links for
    // their own host inside HTTPS pages. Upgrade same-host default-port links
    // to HTTPS instead of tripping the cleartext policy or sending plaintext.
    if (uri.scheme.toLowerCase() == 'http' &&
        !uri.hasPort &&
        base != null &&
        base.scheme.toLowerCase() == 'https' &&
        uri.host.toLowerCase() == base.host.toLowerCase()) {
      return uri.replace(scheme: 'https').toString();
    }
    return text.codeUnits.any((unit) => unit > 0x7f) ? uri.toString() : text;
  }
  if (base == null) return text;
  return base.resolve(text).toString();
}
