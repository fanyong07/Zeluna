part of '../rule_playback_resolver.dart';

// Animeko selectors, episode extraction, and WebView sniffing.

extension _AnimekoResolution on RulePlaybackResolver {
  Future<List<PlaybackLine>> _resolveAnimekoWebSelector(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool verifyPlayable,
  }) async {
    final config = rule.animeko;
    if (config == null) {
      return [_unavailableLine(rule, subject, episode, '这个来源的解析设置不全，用不了。')];
    }

    final token = _activeRulePlaybackResolveContext?.cancellationToken;
    final query = _TitleQuery(subject, episode.seasonNumber);
    final page = await _findDetail(
      _animekoSearchKeywords(subject, config),
      (word, index) =>
          _searchAnimekoKeyword(client, rule, config, query, word, index),
    );
    if (token?.isCancelled == true) return const [];
    if (page == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目的详情页。')];
    }

    final detailHtml = await _get(
      client,
      page.url,
      _headers(rule: rule, referer: rule.baseUrl),
    );
    final episodeLinks = await parseRulePage(_parseAnimekoEpisodes, (
      detailHtml,
      page,
      config,
      episode,
    ), cancellation: token);
    if (token?.isCancelled == true) return const [];
    if (episodeLinks == null) throw TimeoutException('Episode parsing failed');
    if (episodeLinks.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '详情页缺少本集，没有匹配的播放入口。')];
    }
    final verifyQuickCandidates = !verifyPlayable && episodeLinks.length > 1;

    final lines = await _collectPlaybackCandidates(
      [
        for (var index = 0; index < episodeLinks.length; index++)
          () => _resolveAnimekoLine(
            client,
            rule,
            config,
            episode,
            page.url,
            episodeLinks[index],
            index,
            verifyPlayable: verifyPlayable,
            verifyExplicitMedia: verifyQuickCandidates,
          ),
      ],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout,
    );

    if (token?.isCancelled == true) return const [];
    if (lines.isEmpty) {
      return [
        _unavailableLine(rule, subject, episode, '找到了播放页，但没有解析到 mp4/m3u8 直链。'),
      ];
    }
    return lines;
  }

  Future<PlaybackLine?> _resolveAnimekoLine(
    http.Client client,
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    AnimeEpisode episode,
    Uri detailUrl,
    _EpisodeLink link,
    int index, {
    required bool verifyPlayable,
    bool verifyExplicitMedia = false,
  }) async {
    try {
      final playHtml = await _get(
        client,
        Uri.parse(link.url),
        _headers(rule: rule, referer: detailUrl.toString()),
      );
      var playableUrl = await _extractAnimekoPlayableUrl(
        rule,
        config,
        playHtml,
        link.url,
        get: (url, headers) => _get(client, url, headers),
      );
      final token = _activeRulePlaybackResolveContext?.cancellationToken;
      if (token?.isCancelled == true) return null;
      var sniffedCookie = '';
      if ((playableUrl == null || !_looksPlayable(playableUrl)) &&
          _animekoWebViewSniffer.supported) {
        final sniffed = await _sniffAnimekoPlayableUrl(
          client,
          rule,
          config,
          link.url,
          detailUrl.toString(),
        );
        playableUrl = sniffed.url;
        sniffedCookie = sniffed.cookieHeader;
      }
      if (token?.isCancelled == true ||
          playableUrl == null ||
          !_looksPlayable(playableUrl)) {
        return null;
      }

      final referer = _animekoVideoReferer(config, link.url);
      final headers = _animekoVideoHeaders(rule, config, referer);
      if (sniffedCookie.isNotEmpty) {
        headers['Cookie'] = _mergeCookieHeaders(
          headers['Cookie'] ?? '',
          sniffedCookie,
        );
      }
      final probe = await _playableCandidateStatus(
        client,
        playableUrl,
        headers,
        verifyPlayable: verifyPlayable,
        verifyExplicitMedia: verifyExplicitMedia,
      );
      final quality = config.defaultResolution.trim();
      return _lineFromProbe(
        rule,
        episode,
        probe,
        url: playableUrl,
        title:
            '${link.title.isEmpty ? episode.displayTitle : link.title} · 线路${index + 1}',
        referer: referer,
        quality: quality.isEmpty ? null : quality,
        headers: headers,
      );
    } catch (_) {
      return null;
    }
  }

  Future<({String? url, String cookieHeader})> _sniffAnimekoPlayableUrl(
    http.Client client,
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    String playPageUrl,
    String detailUrl,
  ) async {
    final parent = _activeRulePlaybackResolveContext?.cancellationToken;
    final token = RulePlaybackCancellationToken();
    final unlink = parent?.register(token.cancel);
    // Resource authorization, inspection and nested matching can see the
    // same request multiple times. Share work only within this one session.
    final cache = <(String, String), Future<_AnimekoMatch?>>{};
    Future<_AnimekoMatch?> match(String value, String base) {
      if (token.isCancelled) return Future.value(null);
      final key = (value, base);
      final existing = cache[key];
      if (existing != null) return existing;
      final future = _matchAnimekoPage(
        value,
        base,
        config,
        cancellation: token,
      );
      if (value.length <= 8192 && base.length <= 8192) {
        if (cache.length >= 64) cache.remove(cache.keys.first);
        cache[key] = future;
      }
      return future;
    }

    final AnimekoWebViewSniffResult? result;
    try {
      result = await _animekoWebViewSniffer.sniff(
        AnimekoWebViewSniffRequest(
          pageUrl: Uri.parse(playPageUrl),
          headers: filterRuleRequestHeaders(
            _animekoVideoHeaders(rule, config, detailUrl),
            rule.effectiveManifest,
          ),
          matchVideo: (value, base) async => (await match(value, base))?.video,
          matchNested: (value, base) async =>
              (await match(value, base))?.nested,
          manifest: _effectiveScopeManifest(rule),
          cancellationToken: token,
          timeout: const Duration(seconds: 8),
        ),
      );
    } finally {
      unlink?.call();
      token.cancel();
      cache.clear();
    }
    if (result == null || parent?.isCancelled == true) {
      return (url: null, cookieHeader: '');
    }
    var resolved = result.videoUrl;
    final nestedUrl = result.nestedUrl;
    if ((resolved == null || !_looksPlayable(resolved)) &&
        nestedUrl != null &&
        nestedUrl.trim().isNotEmpty) {
      final nestedHeaders = _animekoNestedHeaders(rule, config, playPageUrl);
      if (result.cookieHeader.isNotEmpty) {
        nestedHeaders['Cookie'] = _mergeCookieHeaders(
          nestedHeaders['Cookie'] ?? '',
          result.cookieHeader,
        );
      }
      final nestedHtml = await _get(
        client,
        Uri.parse(nestedUrl),
        nestedHeaders,
      );
      final page = await _matchAnimekoPage(
        nestedHtml,
        nestedUrl,
        config,
        cancellation: parent,
        allowNested: false,
      );
      resolved = page?.video;
    }
    return (url: resolved, cookieHeader: result.cookieHeader);
  }

  Future<_RankedPage?> _searchAnimekoKeyword(
    http.Client client,
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    _TitleQuery query,
    String keyword,
    int preference,
  ) async {
    final searchUri = Uri.parse(_searchUrl(config.searchUrl, keyword));
    final searchHtml = await _get(
      client,
      searchUri,
      _headers(rule: rule, referer: rule.baseUrl),
    );
    final json =
        config.subjectFormatId.trim().toLowerCase() == 'json-path-indexed';
    final jsonBase = config.rawBaseUrl.trim();
    return parseRulePage(
      _parseAnimekoSearch,
      (
        searchHtml,
        json
            ? (jsonBase.isEmpty ? rule.baseUrl : jsonBase)
            : searchUri.toString(),
        json,
        config,
        query,
        preference,
      ),
      cancellation: _activeRulePlaybackResolveContext?.cancellationToken,
    );
  }

  Map<String, String> _animekoVideoHeaders(
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    String referer,
  ) {
    final headers = _headers(
      rule: rule,
      referer: referer,
      userAgent: config.videoUserAgent,
    );
    final cookie = config.cookies.trim();
    if (rule.effectiveManifest.cookiePolicy == RuleCookiePolicy.taskScoped &&
        cookie.isNotEmpty) {
      headers['Cookie'] = cookie;
    }
    return headers;
  }
}

_RankedPage? _parseAnimekoSearch(
  (String, String, bool, AnimekoWebSelectorConfig, _TitleQuery, int) input,
) {
  final (html, base, json, config, query, preference) = input;
  if (json) {
    Object? decoded;
    try {
      decoded = jsonDecode(html);
    } on FormatException {
      return null;
    }
    final selectors = config.subjectJsonPathIndexed;
    final rows = _jsonPathPairs(
      decoded,
      selectors.selectNames,
      selectors.selectLinks,
    );
    final template = selectors.linkTemplate.trim();
    return _rankBestHit(
      rows,
      query,
      preference,
      base: base,
      titleOf: (row) => _cleanText(row.$1),
      linkOf: (row) =>
          template.isEmpty ? row.$2 : template.replaceAll('{value}', row.$2),
    );
  }
  final root = _documentRoot(html);
  if (config.subjectFormatId.trim().toLowerCase() == 'indexed') {
    final selectors = config.subjectIndexed;
    final names = _querySelectorAll(root, selectors.selectNames);
    final links = _querySelectorAll(root, selectors.selectLinks);
    return _rankBestHit(
      names.take(links.length).indexed,
      query,
      preference,
      base: base,
      titleOf: (row) => _cleanText(row.$2.text),
      linkOf: (row) => _elementHref(links[row.$1]),
    );
  }
  return _rankBestHit(
    _querySelectorAll(root, config.subjectA.selectLists),
    query,
    preference,
    base: base,
    titleOf: (item) => _cleanText(
      _attrFromElement(item, 'title') ??
          _attrFromElement(item, 'alt') ??
          item.text,
    ),
    linkOf: _elementHref,
  );
}

List<_EpisodeLink> _parseAnimekoEpisodes(
  (String, _ChapterPage, AnimekoWebSelectorConfig, AnimeEpisode) input,
) {
  final (html, page, config, episode) = input;
  // Channel and episode selectors can contain provider-supplied regexes too.
  return _animekoEpisodeLinks(_documentRoot(html), page, config, episode);
}

// Every [*] pairs two arrays by their original index. Split the paths at
// wildcard boundaries so missing fields never shift titles onto other links.
// Numeric indexes and dotted keys in brackets remain ordinary field steps.
Iterable<(String, String)> _jsonPathPairs(
  Object? root,
  String namePath,
  String linkPath,
) sync* {
  final names = _jsonPathSteps(namePath.trim());
  final links = _jsonPathSteps(linkPath.trim());
  if (names.isEmpty || names.length != links.length) return;
  Iterable<(Object?, Object?)> rows = [(root, root)];
  for (var i = 0; i < names.length - 1; i++) {
    final pairs = _pairedChildren(rows, names[i], links[i]);
    // Stream the final array. Materialize only intermediate levels to keep
    // the call stack bounded even on deeply nested user-supplied paths.
    rows = i == names.length - 2 ? pairs : pairs.toList();
  }
  for (final (row, target) in rows) {
    final name = _jsonField(row, names.last);
    final link = _jsonField(target, links.last);
    if ((name is String || name is num) && (link is String || link is num)) {
      final title = name.toString().trim();
      final href = link.toString().trim();
      if (title.isNotEmpty && href.isNotEmpty) yield (title, href);
    }
  }
}

Iterable<(Object?, Object?)> _pairedChildren(
  Iterable<(Object?, Object?)> rows,
  List<Object> names,
  List<Object> links,
) sync* {
  for (final (row, target) in rows) {
    final left = _jsonField(row, names);
    final right = _jsonField(target, links);
    if (left is! List || right is! List) continue;
    for (var i = 0; i < left.length && i < right.length; i++) {
      yield (left[i], right[i]);
    }
  }
}

Object? _jsonField(Object? node, List<Object> path) {
  for (final key in path) {
    if (key is int && node is List && key >= 0 && key < node.length) {
      node = node[key];
    } else if (key is String && node is Map) {
      node = node[key];
    } else {
      return null;
    }
  }
  return node;
}

List<List<Object>> _jsonPathSteps(String path) {
  final levels = [<Object>[]];
  var cursor = 0;
  if (path.startsWith(r'$')) cursor = 1;
  while (cursor < path.length) {
    final char = path[cursor];
    if (char == '.' || char == ' ' || char == '\t') {
      cursor++;
      continue;
    }
    if (char == '[') {
      final close = path.indexOf(']', cursor + 1);
      if (close < 0) return const [];
      final inner = path.substring(cursor + 1, close).trim();
      cursor = close + 1;
      if (inner == '*') {
        levels.add([]);
      } else if ((inner.startsWith("'") && inner.endsWith("'")) ||
          (inner.startsWith('"') && inner.endsWith('"'))) {
        if (inner.length >= 2) {
          levels.last.add(inner.substring(1, inner.length - 1));
        }
      } else if (inner.isNotEmpty) {
        levels.last.add(int.tryParse(inner) ?? inner);
      }
      continue;
    }
    var end = cursor;
    while (end < path.length && path[end] != '.' && path[end] != '[') {
      end++;
    }
    final key = path.substring(cursor, end).trim();
    if (key.isNotEmpty) levels.last.add(key);
    cursor = end;
  }
  return levels.length == 1 && levels.single.isEmpty ? const [] : levels;
}

List<_EpisodeLink> _animekoEpisodeLinks(
  dom.Element root,
  _ChapterPage page,
  AnimekoWebSelectorConfig config,
  AnimeEpisode episode,
) {
  final baseUrl = page.url.toString();
  // Keep placeholders for malformed nonempty links until after matching.
  // Dropping a row earlier would shift every unnumbered episode after it.
  List<_EpisodeLink> select(
    List<dom.Element> nodes,
    String selector,
    RegExp? sort, {
    bool ordered = true,
  }) {
    final candidates = <_EpisodeLink>[];
    for (final node in nodes) {
      final href = _animekoEpisodeHref(node, selector);
      if (href.isNotEmpty) {
        candidates.add(_EpisodeLink(title: _cleanText(node.text), url: href));
      }
    }
    final matches = matchingEpisodes(
      candidates,
      episode,
      (item) => item.title,
      ordered: ordered,
      movie: ordered && page.movie,
      broadcast: page.broadcast,
      ruleNumber: sort == null
          ? null
          : (title) => _animekoEpisodeSort(title, sort),
    );
    return [
      for (final match in matches)
        if (_pageHref(match.url, baseUrl) case final url?)
          _EpisodeLink(title: match.title, url: url),
    ];
  }

  final groups = config.channelFlattened;
  final sort = _optionalPattern(groups.matchEpisodeSortFromName);
  if (config.channelFormatId.trim().toLowerCase() == 'no-channel') {
    final single = config.channelNoChannel;
    final links = select(
      _querySelectorAll(root, single.selectEpisodes),
      single.selectEpisodeLinks,
      _optionalPattern(single.matchEpisodeSortFromName),
    );
    if (links.isNotEmpty) return links;
  } else {
    final lists = _querySelectorAll(root, groups.selectEpisodeLists);
    final names = _querySelectorAll(root, groups.selectChannelNames);
    final pattern = _optionalPattern(groups.matchChannelName);
    final seen = <String>{};
    final result = <_EpisodeLink>[];
    for (final (index, list) in lists.indexed) {
      if (pattern != null &&
          index < names.length &&
          !pattern.hasMatch(_cleanText(names[index].text))) {
        continue;
      }
      final links = select(
        _querySelectorAll(list, groups.selectEpisodesFromList),
        groups.selectEpisodeLinksFromList,
        sort,
      );
      result.addAll(links.where((item) => seen.add(item.url)));
    }
    if (result.isNotEmpty) return result;
  }
  return select(root.querySelectorAll('a'), '', sort, ordered: false);
}

typedef _AnimekoPage = ({
  String text,
  String base,
  String videoPattern,
  String nestedPattern,
});
typedef _AnimekoMatch = ({String? video, String? nested});

_AnimekoMatch _parseAnimekoPage(_AnimekoPage page) {
  final direct = _extractByRegex(
    page.text,
    page.videoPattern,
    baseUrl: page.base,
  );
  final video = direct ?? _extractPlayableUrl(page.text, page.base);
  if (video != null && _looksPlayable(video)) {
    return (video: video, nested: null);
  }
  final nested = _extractByRegex(
    page.text,
    page.nestedPattern,
    baseUrl: page.base,
    requirePlayable: false,
  );
  return (video: null, nested: nested);
}

Future<_AnimekoMatch?> _matchAnimekoPage(
  String text,
  String base,
  AnimekoWebSelectorConfig config, {
  required RulePlaybackCancellationToken? cancellation,
  bool allowNested = true,
}) async {
  if (text.isEmpty || cancellation?.isCancelled == true) return null;
  final nested = allowNested && config.enableNestedUrl
      ? config.matchNestedUrl
      : '';
  Future<_AnimekoMatch?> parse(String pattern) => parseRulePage(
    _parseAnimekoPage,
    (text: text, base: base, videoPattern: pattern, nestedPattern: nested),
    cancellation: cancellation,
    budget: const Duration(milliseconds: 250),
  );
  final result = await parse(config.matchVideoUrl);
  if (result != null ||
      config.matchVideoUrl.isEmpty ||
      cancellation?.isCancelled == true) {
    return result;
  }
  // A slow custom expression must not hide a standard player/JSON video.
  // The fallback is isolated too; never replay the slow expression inline.
  return parse('');
}

Future<String?> _extractAnimekoPlayableUrl(
  RulePlugin rule,
  AnimekoWebSelectorConfig config,
  String html,
  String playPageUrl, {
  required Future<String> Function(Uri url, Map<String, String> headers) get,
}) async {
  final token = _activeRulePlaybackResolveContext?.cancellationToken;
  final match = await _matchAnimekoPage(
    html,
    playPageUrl,
    config,
    cancellation: token,
  );
  if (match == null || token?.isCancelled == true) return null;
  final nestedUrl = match.nested;
  if (nestedUrl == null) return match.video;

  final nestedUri = Uri.parse(nestedUrl);
  final nestedHeaders = _animekoNestedHeaders(rule, config, playPageUrl);
  final nestedHtml = await get(nestedUri, nestedHeaders);
  final page = await _matchAnimekoPage(
    nestedHtml,
    nestedUrl,
    config,
    cancellation: token,
    allowNested: false,
  );
  return page?.video;
}

Map<String, String> _animekoNestedHeaders(
  RulePlugin rule,
  AnimekoWebSelectorConfig config,
  String referer,
) {
  final headers = <String, String>{
    'User-Agent': config.videoUserAgent.trim().isEmpty
        ? RulePlaybackResolver._desktopUserAgent
        : config.videoUserAgent.trim(),
    'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    'Referer': referer,
  };
  final cookie = config.cookies.trim();
  if (cookie.isNotEmpty) headers['Cookie'] = cookie;
  if (rule.baseUrl.trim().isNotEmpty && referer.trim().isEmpty) {
    headers['Referer'] = rule.baseUrl;
  }
  return headers;
}

String _mergeCookieHeaders(String configured, String observed) {
  final cookies = <String, String>{};
  for (final header in [configured, observed]) {
    for (final pair in header.split(';')) {
      final separator = pair.indexOf('=');
      if (separator <= 0) continue;
      final name = pair.substring(0, separator).trim();
      final value = pair.substring(separator + 1).trim();
      if (name.isNotEmpty) cookies[name] = value;
    }
  }
  return cookies.entries
      .map((entry) => '${entry.key}=${entry.value}')
      .join('; ');
}

String? _extractByRegex(
  String source,
  String pattern, {
  required String baseUrl,
  bool requirePlayable = true,
}) {
  if (pattern.trim().isEmpty || pattern.length > 4096) return null;
  if (kIsWeb && source.length > 8192) return null;
  // One common selector adds a greedy player wrapper as its last alternative.
  // Without its literal delimiter that branch cannot match. Omit it instead
  // of rescanning the remaining page at every character until the timeout.
  const playerBranch = r'|(.+player/\?url=(?<v>.+))';
  if (pattern.endsWith(playerBranch) && !_playerDelimiter.hasMatch(source)) {
    pattern = pattern.substring(0, pattern.length - playerBranch.length);
    if (pattern.isEmpty) return null;
  }
  pattern = pattern.replaceFirst(RegExp(r'^\(\?[a-zA-Z-]+\)'), '');
  if (pattern.isEmpty) return null;
  RegExp regex;
  try {
    regex = RegExp(pattern, caseSensitive: false, dotAll: true);
  } catch (_) {
    return null;
  }

  final resourceUrl = _standaloneAnimekoUrl.hasMatch(source);
  for (final match in regex.allMatches(source)) {
    if (match.start == match.end && match.groupCount == 0) continue;
    final whole = match.group(0)!;
    // A selector can flag a CDN by hostname alone. In a resource callback
    // that means the entire request. In HTML, it is not a relative path.
    if (whole.length < source.length &&
        !whole.contains('/') &&
        !_isExplicitPlayableUrl(whole) &&
        _hostFragment.hasMatch(whole)) {
      if (!resourceUrl) continue;
      if (requirePlayable && _staticResource.hasMatch(source)) continue;
      return _normalizePlayableUrl(source, baseUrl);
    }
    for (final value in _regexMatchCandidates(match)) {
      final normalized = _normalizePlayableUrl(value, baseUrl);
      if (normalized.isEmpty) continue;
      if (!requirePlayable || _looksPlayable(normalized)) return normalized;
    }
  }
  return null;
}

Iterable<String> _regexMatchCandidates(RegExpMatch match) sync* {
  // A URL rule may capture just the 's' of https, a domain or an extension.
  // Resolving those against the page would turn them into bogus media URLs.
  // Honour explicit named captures first, followed by a complete URL and
  // finally relative captures, including extensionless player links.
  final names = match.groupNames;
  for (final name in const ['v', 'url']) {
    if (!names.contains(name)) continue;
    final value = _stripVideoUrlPrefix(
      _decodePlayerUrl(match.namedGroup(name)),
    );
    if (value.isNotEmpty) yield value;
  }
  final relative = <String>[];
  for (var i = 1; i <= match.groupCount; i++) {
    final value = _stripVideoUrlPrefix(_decodePlayerUrl(match.group(i)));
    if (value.isEmpty) continue;
    if (_standaloneAnimekoUrl.hasMatch(value)) {
      yield value;
    } else {
      relative.add(value);
    }
  }
  final whole = _decodePlayerUrl(match.group(0));
  if (_standaloneAnimekoUrl.hasMatch(whole)) yield whole;
  yield* relative;
  if (whole.isNotEmpty) yield _stripVideoUrlPrefix(whole);
}

final _standaloneAnimekoUrl = RegExp(
  r'''^(?:https?:)?//[^\s"'<>]+$''',
  caseSensitive: false,
);
final _playerDelimiter = RegExp(r'player/\?url=', caseSensitive: false);
final _hostFragment = RegExp(r'^[\w-]+(?:\.[\w-]+)+$');
final _staticResource = RegExp(
  r'\.(?:js|css|png|jpe?g|gif|svg|ico|woff2?)(?:$|[?#])',
  caseSensitive: false,
);

String _stripVideoUrlPrefix(String value) {
  final text = value.trim();
  final urlIndex = text.indexOf(RegExp(r'https?://', caseSensitive: false));
  if (urlIndex > 0) return text.substring(urlIndex);
  return text;
}

List<dom.Element> _querySelectorAll(dom.Element root, String selector) {
  final text = selector.trim();
  if (text.isEmpty) return const [];
  try {
    return root.querySelectorAll(text);
  } catch (_) {
    final patched = _quoteUnquotedAttributeValues(text);
    if (patched == text) return const [];
    try {
      return root.querySelectorAll(patched);
    } catch (_) {
      return const [];
    }
  }
}

String _quoteUnquotedAttributeValues(String selector) {
  final buffer = StringBuffer();
  var cursor = 0;
  final pattern = RegExp(r'''=\s*([^\]\"'\s]+)''');
  for (final match in pattern.allMatches(selector)) {
    buffer.write(selector.substring(cursor, match.start));
    buffer.write('="');
    buffer.write(match.group(1));
    buffer.write('"');
    cursor = match.end;
  }
  buffer.write(selector.substring(cursor));
  return buffer.toString();
}

String? _attrFromElement(dom.Element element, String name) {
  final value = element.attributes[name]?.trim();
  if (value == null || value.isEmpty) return null;
  return value;
}

String _elementHref(dom.Element element) {
  final direct = _nodeHref(element);
  if (direct.isNotEmpty) return direct;
  final anchor = element.querySelector('a');
  return anchor == null ? '' : _nodeHref(anchor);
}

String _animekoEpisodeHref(dom.Element element, String linkSelector) {
  final selector = linkSelector.trim();
  if (selector.isNotEmpty) {
    final selected = _querySelectorAll(element, selector);
    if (selected.isNotEmpty) {
      final selectedHref = _elementHref(selected.first);
      if (selectedHref.isNotEmpty) return selectedHref;
    }
  }
  return _elementHref(element);
}

RegExp? _optionalPattern(String pattern) {
  if (pattern.trim().isEmpty) return null;
  try {
    return RegExp(pattern, caseSensitive: false);
  } on FormatException {
    return null;
  }
}

int? _animekoEpisodeSort(String title, RegExp pattern) {
  if (title.isEmpty) return null;
  final match = pattern.firstMatch(title);
  if (match == null || match.groupCount == 0) return null;
  final value = match.groupNames.contains('ep')
      ? match.namedGroup('ep')
      : match[1];
  return int.tryParse(value ?? '');
}

final _animekoSpecial = RegExp(r'[^\w\u4e00-\u9fffぁ-んァ-ン一-龥]+');

List<String> _animekoSearchKeywords(
  AnimeSubject subject,
  AnimekoWebSelectorConfig config,
) {
  final words = _searchKeywords(subject);
  if (!config.searchRemoveSpecial && !config.searchUseOnlyFirstWord) {
    return words;
  }
  return _distinctTitles(
    words.map((word) {
      final text = config.searchRemoveSpecial
          ? word.replaceAll(_animekoSpecial, ' ').trim()
          : word;
      if (!config.searchUseOnlyFirstWord) return text;
      final end = text.indexOf(_whitespacePattern);
      return end < 0 ? text : text.substring(0, end);
    }),
  );
}

String _animekoVideoReferer(AnimekoWebSelectorConfig config, String fallback) {
  final referer = config.videoReferer.trim();
  return referer.isEmpty ? fallback : referer;
}
