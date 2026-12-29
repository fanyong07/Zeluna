part of '../rule_playback_resolver.dart';

// Kazumi and XBPQ page rules and shared HTML/media URL helpers.

extension _PageSourceResolution on _RuleLookup {
  List<PlaybackLine> _missingSubject(_TitleQuery query) => _unavailable(
    '没有匹配到当前条目。',
    diagnosticStatus: query.results.missing
        ? PlaybackDiscoveryStatus.searchMiss
        : '',
  );

  List<PlaybackLine> _missingEpisode() => _unavailable(
    '详情页没有匹配到当前集。',
    diagnosticStatus: PlaybackDiscoveryStatus.matchedNoEpisode,
  );

  Future<List<PlaybackLine>> _resolveKazumi() async {
    final config = rule.kazumi;
    if (config == null) {
      return _unavailable('这个来源的解析设置不全，用不了。');
    }

    final query = _TitleQuery(subject, episode.seasonNumber);
    final page = await _findDetail(
      _searchKeywords(subject),
      (word, index) => _searchKazumiKeyword(config, query, word, index),
    );
    if (page == null) return _missingSubject(query);

    if (config.chapterMode.toLowerCase() == 'api') {
      return _resolveKazumiApiChapters(config, page);
    }

    final detailHtml = await _get(
      page.url,
      _headers(referer: rule.baseUrl, userAgent: config.userAgent),
    );
    final detailRoot = _documentRoot(detailHtml);
    final roadNodes = _xpathNodes(detailRoot, config.chapterRoads);
    if (roadNodes.isEmpty) {
      return _unavailable('详情页没有解析到播放线路。');
    }
    return _resolvePageLines(
      page.url,
      roadNodes,
      (road, chapters) {
        final entries = _xpathNodes(road, config.chapterResult);
        final node = matchingEpisodes(
          entries,
          episode,
          (node) => node.text ?? '',
          movie: page.movie,
          localNumbering: page.localNumbering,
          broadcast: page.broadcast,
        ).firstOrNull;
        chapters.observe(entries.isNotEmpty, node != null);
        return node == null
            ? null
            : _EpisodeLink(title: '', url: _nodeHref(node));
      },
      userAgent: config.userAgent,

      verifyQuickCandidates: !verifyPlayable && roadNodes.length > 1,
    );
  }

  Future<List<PlaybackLine>> _resolveKazumiApiChapters(
    KazumiParserConfig config,
    _ChapterPage page,
  ) async {
    final source = page.url.toString();
    final api = config.chapterApiConfig;
    final uri = kazumiApiUri(api, {'source': source});
    final decoded = jsonDecode(
      await _get(
        uri,
        _headers(referer: rule.baseUrl, userAgent: config.userAgent),
      ),
    );
    final chapters = _ListingMatches();
    Future<PlaybackLine?> resolve(
      int index,
      String name,
      List<_EpisodeLink> choices,
    ) async {
      final selected = _pickTvBoxEpisode(
        choices,
        episode,
        movie: page.movie,
        localNumbering: page.localNumbering,
        broadcast: page.broadcast,
      );
      chapters.observe(choices.isNotEmpty, selected != null);
      if (selected == null) return null;
      final target = Uri.parse(_absoluteUrl(selected.url, rule.baseUrl));
      final headers = _headers(
        referer: rule.baseUrl,
        userAgent: config.userAgent,
      );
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
          headers,
        );
      } else {
        final body = await _get(target, headers);
        resolved = await _resolveRuleMedia(
          body,
          target.toString(),
          userAgent: config.userAgent,
        );
      }
      if (resolved == null) return null;
      final probe = await _playableCandidateStatus(
        resolved.url,
        resolved.headers,
      );
      if (!probe.available) return null;
      return _lineFromProbe(
        probe,
        url: resolved.url,
        title: '${episode.displayTitle} · $name',
        referer: resolved.referer.toString(),
        headers: resolved.headers,
        routeKey: '$index',
      );
    }

    Future<List<PlaybackLine>> collect(
      int count,
      Future<PlaybackLine?> Function(int) load,
    ) async {
      final lines = await _collectPlaybackCandidates(count.clamp(0, 100), load);
      return lines.isEmpty && chapters.missing ? _missingEpisode() : lines;
    }

    // Expand a road only once the bounded candidate scheduler requests it.
    if (api['format'] == 'delimited') {
      final roadSeparator = api['roadSeparator']?.toString() ?? r'$$$';
      final episodeSeparator = api['episodeSeparator']?.toString() ?? '#';
      final fieldSeparator = api['fieldSeparator']?.toString() ?? r'$';
      if (roadSeparator.isEmpty ||
          episodeSeparator.isEmpty ||
          fieldSeparator.isEmpty) {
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
      return collect(roads.length, (index) {
        final choices = <_EpisodeLink>[];
        for (final text in roads[index].split(episodeSeparator).take(2000)) {
          final split = text.indexOf(fieldSeparator);
          if (split < 1) continue;
          choices.add(
            _EpisodeLink(
              title: text.substring(0, split),
              url: text.substring(split + fieldSeparator.length),
            ),
          );
        }
        return resolve(
          index,
          index < names.length ? names[index] : '',
          choices,
        );
      });
    }
    if (api['format'] != 'nested') return const [];
    final roads = kazumiJsonNodes(decoded, api['roadsPath']?.toString() ?? '');
    final template = api['episodePage'];
    final path = api['episodesPath']?.toString() ?? '';
    return collect(roads.length, (index) {
      final road = roads[index];
      final choices = <_EpisodeLink>[];
      for (final item in kazumiJsonNodes(road, path)) {
        final id = kazumiJsonValue(item, api['episodeUrlPath']);
        if (id.isEmpty) continue;
        final url = template is Map
            ? kazumiApiTemplate(template['url']?.toString() ?? '', {
                'source': source,
                'episodeUrl': id,
              })
            : id;
        if (url.isNotEmpty) {
          choices.add(
            _EpisodeLink(
              title: kazumiJsonValue(item, api['episodeNamePath']),
              url: url,
            ),
          );
        }
      }
      return resolve(
        index,
        kazumiJsonValue(road, api['roadNamePath']),
        choices,
      );
    });
  }

  Future<ResolvedRuleMedia?> _resolveRuleMedia(
    String body,
    String page, {
    String userAgent = '',
    String? initialCandidate,
  }) =>
      RuleMediaResolver(
        readPage: _get,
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
        headersFor: (referer) =>
            _headers(referer: referer.toString(), userAgent: userAgent),
        sniffer: resolver._animekoWebViewSniffer,
      ).resolve(
        page: Uri.parse(page),
        body: body,
        manifest: _effectiveScopeManifest(rule),
        allowSniffing: !rule.requiresCaptcha,
        cancellationToken: cancellationToken,
        budget: timeout,
      );

  Future<List<PlaybackLine>> _resolvePageLines<T>(
    Uri detailUrl,
    List<T> groups,
    _EpisodeLink? Function(T, _ListingMatches) select, {
    bool verifyQuickCandidates = false,
    String userAgent = '',
    String? jumpPlayLink,
  }) async {
    // Keep selection inside the scheduler. A quick winner avoids parsing
    // unneeded groups, and a malformed group cannot discard its siblings.
    final jump = jumpPlayLink == null
        ? null
        : _fieldReader(jumpPlayLink, wildcard: true);
    final chapters = _ListingMatches();
    Future<PlaybackLine?> resolve(int index) async {
      final link = select(groups[index], chapters);
      if (link == null || link.url.isEmpty) return null;
      final page = _absoluteUrl(link.url, detailUrl.toString());
      final html = await _get(
        Uri.parse(page),
        _headers(referer: detailUrl.toString()),
      );
      final candidate = _decodePlayerUrl(jump?.call(html));
      final media = await _resolveRuleMedia(
        html,
        page,
        userAgent: userAgent,
        initialCandidate: candidate.isEmpty ? null : candidate,
      );
      if (media == null) return null;
      final probe = await _playableCandidateStatus(
        media.url,
        media.headers,

        verifyExplicitMedia: verifyQuickCandidates,
      );
      return _lineFromProbe(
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
      groups.length,
      resolve,
      preferredQuickCandidate: verifyQuickCandidates
          ? _isHlsPlaybackLine
          : null,
    );

    if (lines.isEmpty) {
      if (chapters.missing) return _missingEpisode();
      return _unavailable('找到详情页，但当前集没有解析到直链。');
    }
    return lines;
  }

  Future<_RankedPage?> _searchKazumiKeyword(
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
          uri,
          _headers(referer: rule.baseUrl, userAgent: config.userAgent),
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
      Uri.parse(searchUrl),
      _headers(referer: rule.baseUrl, userAgent: config.userAgent),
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

  Future<List<PlaybackLine>> _resolveXbpq() async {
    final config = rule.xbpq;
    if (config == null) {
      return _unavailable('这个来源的解析设置不全，用不了。');
    }

    final query = _TitleQuery(subject, episode.seasonNumber);
    final page = await _findDetail(
      _searchKeywords(subject),
      (word, index) => _searchXbpqKeyword(config, query, word, index),
    );
    if (page == null) return _missingSubject(query);

    final detailHtml = await _get(page.url, _headers(referer: rule.baseUrl));
    final groups = _segmentsByRule(detailHtml, config.playArray).toList();
    if (groups.isEmpty) groups.add(detailHtml);
    final titleOf = _fieldReader(config.playTitle);
    final linkOf = _fieldReader(config.playLink);
    return _resolvePageLines(page.url, groups, (group, chapters) {
      final rows = _segmentsByRule(group, config.playList).toList();
      final row = matchingEpisodes(
        config.reverseEpisodes ? rows.reversed.toList() : rows,
        episode,
        config.playTitle.isEmpty ? _cleanText : titleOf,
        movie: page.movie,
        localNumbering: page.localNumbering,
        broadcast: page.broadcast,
      ).firstOrNull;
      chapters.observe(rows.isNotEmpty, row != null);
      return row == null
          ? null
          : _EpisodeLink(title: _cleanText(titleOf(row)), url: linkOf(row));
    }, jumpPlayLink: config.jumpPlayLink);
  }

  Future<_RankedPage?> _searchXbpqKeyword(
    XbpqParserConfig config,
    _TitleQuery query,
    String keyword,
    int preference,
  ) async {
    final searchUri = Uri.parse(_searchUrl(rule.searchUrl, keyword));
    final searchHtml = config.searchPostBody.trim().isEmpty
        ? await _get(searchUri, _headers(referer: rule.baseUrl))
        : await _post(
            searchUri,
            _searchBody(config.searchPostBody, keyword),
            _headers(referer: rule.baseUrl),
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

String _xpathText(dom.Node root, String xpath) =>
    _cleanText(_xpathNodes(root, xpath).firstOrNull?.text ?? '');

String _xpathHref(dom.Node root, String xpath) {
  try {
    final attr = HtmlXPath.node(root).query('$xpath/@href').attr?.trim() ?? '';
    if (attr.isNotEmpty) return attr;
  } catch (_) {
    // Some sites use data-href or data-url instead of an href attribute.
  }
  final node = _xpathNodes(root, xpath).firstOrNull;
  return node == null ? '' : _nodeHref(node);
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

String Function(String) _fieldReader(String rule, {bool wildcard = false}) {
  final parts = rule.split('&&');
  if (parts.length != 2) return (_) => '';
  final markers = wildcard ? parts.first.split('*') : [parts.first];
  final end = parts.last;
  return (source) {
    var cursor = 0;
    for (final marker in markers) {
      if (marker.isEmpty) continue;
      final index = source.indexOf(marker, cursor);
      if (index < 0) return '';
      cursor = index + marker.length;
    }
    final stop = end.isEmpty ? source.length : source.indexOf(end, cursor);
    return stop < 0 ? '' : source.substring(cursor, stop).trim();
  };
}

/// The chapter bridge must ignore pre-roll ads and next-episode prefetch URLs.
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

  String? candidate(String? raw, {bool player = false}) {
    if (raw == null ||
        !_isUrlLikeMediaCandidate(raw, allowRootRelative: player)) {
      return null;
    }
    final url = _normalizePlayableUrl(raw, baseUrl);
    if (!_looksPlayable(url)) return null;
    if (_isExplicitPlayableUrl(url)) return url;
    final uri = Uri.tryParse(url);
    if (uri == null || looksLikeNonMediaPath(uri)) return null;
    final sameHost = baseHost.isNotEmpty && uri.host.toLowerCase() == baseHost;
    if (player) {
      if (sameHost &&
          url.trim().replaceFirst(RegExp(r'#.*$'), '') == normalizedBase) {
        return null;
      }
    } else {
      // Generic JSON-LD links on the page's own host or at a domain root
      // identify the page itself and other metadata.
      final path = uri.path.trim();
      if (sameHost || ((path.isEmpty || path == '/') && uri.query.isEmpty)) {
        return null;
      }
    }
    return url;
  }

  for (final match in RegExp(
    r'var\s+player_\w+\s*=\s*(\{.*?\})\s*(?:;|</script)',
    dotAll: true,
  ).allMatches(html)) {
    final url = candidate(_playerJsonUrl(match[1]!), player: true);
    if (url != null) return url;
  }

  for (final match in RegExp(r'"url"\s*:\s*"([^"]+)"').allMatches(html)) {
    final url = candidate(_decodePlayerUrl(match[1]));
    if (url != null) return url;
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
