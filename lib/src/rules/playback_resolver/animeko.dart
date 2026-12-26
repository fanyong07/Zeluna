part of '../rule_playback_resolver.dart';

// Animeko selectors, episode extraction, and WebView sniffing.

extension _AnimekoResolution on RulePlaybackResolver {
  Future<List<PlaybackLine>> _resolveAnimekoWebSelector(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode,
    Stopwatch started, {
    required bool verifyPlayable,
  }) async {
    final config = rule.animeko;
    if (config == null) {
      return [_unavailableLine(rule, subject, episode, '这个来源的解析设置不全，用不了。')];
    }

    final token = _activeRulePlaybackResolveContext?.cancellationToken;
    final detailUrl = await _findAnimekoDetailUrl(
      client,
      rule,
      config,
      subject,
    );
    if (token?.isCancelled == true) return const [];
    if (detailUrl == null) {
      return [_unavailableLine(rule, subject, episode, '没有匹配到当前条目的详情页。')];
    }

    final detailHtml = await _get(
      client,
      detailUrl,
      _headers(rule: rule, referer: rule.baseUrl),
    );
    final episodeLinks = await parseRulePage(_parseAnimekoEpisodes, (
      detailHtml,
      detailUrl.toString(),
      config,
      episode,
      subjectContentTypeOf(subject) == SubjectContentType.movie,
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
            detailUrl,
            episodeLinks[index],
            index,
            started,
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
    _AnimekoEpisodeLink link,
    int index,
    Stopwatch started, {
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
      final title =
          '${link.title.isEmpty ? episode.displayTitle : link.title} · 线路${index + 1}';
      return probe.available
          ? _availableLine(
              rule,
              episode,
              url: playableUrl,
              title: title,
              probe: probe,
              referer: referer,
              quality: config.defaultResolution.trim().isEmpty
                  ? null
                  : config.defaultResolution.trim(),
              headers: headers,
            )
          : _deadLine(
              rule,
              episode,
              url: playableUrl,
              title: title,
              latency: probe.latency,
              message: probe.message,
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

  Future<Uri?> _findAnimekoDetailUrl(
    http.Client client,
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    AnimeSubject subject,
  ) async {
    final keywords = _animekoSearchKeywords(subject, config);
    final best = await _firstConfidentResult([
      for (var index = 0; index < keywords.length; index++)
        _searchAnimekoKeyword(
          client,
          rule,
          config,
          subject,
          keywords[index],
          index,
        ),
    ]);
    return best == null ? null : Uri.tryParse(best.url);
  }

  Future<_RankedResult<_SearchHit>?> _searchAnimekoKeyword(
    http.Client client,
    RulePlugin rule,
    AnimekoWebSelectorConfig config,
    AnimeSubject subject,
    String keyword,
    int preference,
  ) async {
    final searchUri = Uri.parse(_animekoSearchUrl(config.searchUrl, keyword));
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
        subject,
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

_RankedResult<_SearchHit>? _parseAnimekoSearch(
  (String, String, bool, AnimekoWebSelectorConfig, AnimeSubject, int) input,
) {
  final (html, base, json, config, subject, preference) = input;
  final hits = json
      ? _animekoJsonSearchHits(html, base, config)
      : _animekoSearchHits(_documentRoot(html), base, config);
  return _rankBestHit(hits, subject, preference);
}

class _AnimekoEpisodeLink {
  const _AnimekoEpisodeLink({required this.title, required this.url});

  final String title;
  final String url;
}

List<_AnimekoEpisodeLink> _parseAnimekoEpisodes(
  (String, String, AnimekoWebSelectorConfig, AnimeEpisode, bool) input,
) {
  final (html, base, config, episode, movie) = input;
  // Channel and episode selectors can contain provider-supplied regexes too.
  return _animekoEpisodeLinks(
    _documentRoot(html),
    base,
    config,
    episode,
    movie,
  );
}

List<_SearchHit> _animekoJsonSearchHits(
  String body,
  String baseUrl,
  AnimekoWebSelectorConfig config,
) {
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } catch (_) {
    return const [];
  }
  final names = _jsonPathValues(
    decoded,
    config.subjectJsonPathIndexed.selectNames,
  );
  final links = _jsonPathValues(
    decoded,
    config.subjectJsonPathIndexed.selectLinks,
  );
  final linkTemplate = config.subjectJsonPathIndexed.linkTemplate.trim();
  return [
    for (final entry in names.entries)
      if (links[entry.key] case final link?)
        _SearchHit(
          title: _cleanText(entry.value),
          url: _absoluteUrl(
            linkTemplate.isEmpty
                ? link
                : linkTemplate.replaceAll('{value}', link),
            baseUrl,
          ),
        ),
  ].where((item) => item.title.isNotEmpty && item.url.isNotEmpty).toList();
}

/// Minimal JSONPath reader that supports dotted `$.a.b[*].field`,
/// bracketed `$.a.b[*]['field']` (including dotted keys), and numeric index
/// `$.a[0].field` shapes used by Animeko `json-path-indexed` sources.
/// Keys preserve every wildcard index, including outer groups. A missing
/// field must never shift later titles onto another result's link.
Map<String, String> _jsonPathValues(Object? root, String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return const {};
  final tokens = _tokenizeJsonPath(trimmed);
  if (tokens.isEmpty) return const {};

  var current = <String, Object?>{'': root};
  for (final token in tokens) {
    final next = <String, Object?>{};
    for (final entry in current.entries) {
      final node = entry.value;
      final row = entry.key;
      if (token.wildcard && node is List) {
        for (final (index, item) in node.indexed) {
          next['$row/$index'] = item;
        }
      } else if (token.index != null && node is List) {
        final index = token.index!;
        if (index >= 0 && index < node.length) next[row] = node[index];
      } else if (token.key != null && node is Map) {
        next[row] = node[token.key];
      }
    }
    current = next;
    if (current.isEmpty) return const {};
  }

  final result = <String, String>{};
  for (final entry in current.entries) {
    final value = entry.value;
    if (value is! String && value is! num) continue;
    final text = value.toString().trim();
    if (text.isNotEmpty) result[entry.key] = text;
  }
  return result;
}

List<({bool wildcard, int? index, String? key})> _tokenizeJsonPath(
  String path,
) {
  final tokens = <({bool wildcard, int? index, String? key})>[];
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
        tokens.add((wildcard: true, index: null, key: null));
      } else if ((inner.startsWith("'") && inner.endsWith("'")) ||
          (inner.startsWith('"') && inner.endsWith('"'))) {
        if (inner.length >= 2) {
          tokens.add((
            wildcard: false,
            index: null,
            key: inner.substring(1, inner.length - 1),
          ));
        }
      } else {
        final idx = int.tryParse(inner);
        if (idx != null) {
          tokens.add((wildcard: false, index: idx, key: null));
        } else if (inner.isNotEmpty) {
          tokens.add((wildcard: false, index: null, key: inner));
        }
      }
      continue;
    }
    var end = cursor;
    while (end < path.length && path[end] != '.' && path[end] != '[') {
      end++;
    }
    final key = path.substring(cursor, end).trim();
    if (key.isNotEmpty) {
      tokens.add((wildcard: false, index: null, key: key));
    }
    cursor = end;
  }
  return tokens;
}

List<_SearchHit> _animekoSearchHits(
  dom.Element root,
  String baseUrl,
  AnimekoWebSelectorConfig config,
) {
  final format = config.subjectFormatId.trim().toLowerCase();
  if (format == 'indexed') {
    final names = _querySelectorAll(root, config.subjectIndexed.selectNames);
    final links = _querySelectorAll(root, config.subjectIndexed.selectLinks);
    final length = names.length < links.length ? names.length : links.length;
    return [
      for (var i = 0; i < length; i++)
        _SearchHit(
          title: _cleanText(names[i].text),
          url: _absoluteUrl(_elementHref(links[i]), baseUrl),
        ),
    ].where((item) => item.title.isNotEmpty && item.url.isNotEmpty).toList();
  }

  return [
    for (final item in _querySelectorAll(root, config.subjectA.selectLists))
      _SearchHit(
        title: _cleanText(
          _attrFromElement(item, 'title') ??
              _attrFromElement(item, 'alt') ??
              item.text,
        ),
        url: _absoluteUrl(_elementHref(item), baseUrl),
      ),
  ].where((item) => item.title.isNotEmpty && item.url.isNotEmpty).toList();
}

List<_AnimekoEpisodeLink> _animekoEpisodeLinks(
  dom.Element root,
  String baseUrl,
  AnimekoWebSelectorConfig config,
  AnimeEpisode episode,
  bool movie,
) {
  final links = config.channelFormatId.trim().toLowerCase() == 'no-channel'
      ? _animekoNoChannelEpisodeLinks(root, baseUrl, config, episode, movie)
      : _animekoGroupedEpisodeLinks(root, baseUrl, config, episode, movie);
  if (links.isNotEmpty) return links;

  final fallback = [
    for (final anchor in root.querySelectorAll('a'))
      _AnimekoEpisodeLink(
        title: _cleanText(anchor.text),
        url: _absoluteUrl(_elementHref(anchor), baseUrl),
      ),
  ].where((item) => item.url.isNotEmpty).toList();
  return _pickAnimekoEpisodes(
    fallback,
    episode,
    config.channelFlattened.matchEpisodeSortFromName,
    ordered: false,
  );
}

List<_AnimekoEpisodeLink> _animekoGroupedEpisodeLinks(
  dom.Element root,
  String baseUrl,
  AnimekoWebSelectorConfig config,
  AnimeEpisode episode,
  bool movie,
) {
  final channelConfig = config.channelFlattened;
  final episodeLists = _querySelectorAll(
    root,
    channelConfig.selectEpisodeLists,
  );
  if (episodeLists.isEmpty) return const [];

  final channelNames = _querySelectorAll(
    root,
    channelConfig.selectChannelNames,
  );
  final result = <_AnimekoEpisodeLink>[];
  for (var i = 0; i < episodeLists.length; i++) {
    if (i < channelNames.length &&
        !_matchesOptionalPattern(
          _cleanText(channelNames[i].text),
          channelConfig.matchChannelName,
        )) {
      continue;
    }
    final episodeNodes = _querySelectorAll(
      episodeLists[i],
      channelConfig.selectEpisodesFromList,
    );
    final candidates = [
      for (final item in episodeNodes)
        _AnimekoEpisodeLink(
          title: _cleanText(item.text),
          url: _absoluteUrl(
            _animekoEpisodeHref(item, channelConfig.selectEpisodeLinksFromList),
            baseUrl,
          ),
        ),
    ].where((item) => item.url.isNotEmpty).toList();
    result.addAll(
      _pickAnimekoEpisodes(
        candidates,
        episode,
        channelConfig.matchEpisodeSortFromName,
        movie: movie,
      ),
    );
  }
  return _uniqueEpisodeLinks(result);
}

List<_AnimekoEpisodeLink> _animekoNoChannelEpisodeLinks(
  dom.Element root,
  String baseUrl,
  AnimekoWebSelectorConfig config,
  AnimeEpisode episode,
  bool movie,
) {
  final channelConfig = config.channelNoChannel;
  final candidates = [
    for (final item in _querySelectorAll(root, channelConfig.selectEpisodes))
      _AnimekoEpisodeLink(
        title: _cleanText(item.text),
        url: _absoluteUrl(
          _animekoEpisodeHref(item, channelConfig.selectEpisodeLinks),
          baseUrl,
        ),
      ),
  ].where((item) => item.url.isNotEmpty).toList();
  return _pickAnimekoEpisodes(
    candidates,
    episode,
    channelConfig.matchEpisodeSortFromName,
    movie: movie,
  );
}

List<_AnimekoEpisodeLink> _pickAnimekoEpisodes(
  List<_AnimekoEpisodeLink> candidates,
  AnimeEpisode episode,
  String sortPattern, {
  bool ordered = true,
  bool movie = false,
}) => matchingEpisodes(
  candidates,
  episode,
  (item) => item.title,
  ordered: ordered,
  movie: movie,
  ruleNumber: (title) => _animekoEpisodeSort(title, sortPattern),
);

List<_AnimekoEpisodeLink> _uniqueEpisodeLinks(List<_AnimekoEpisodeLink> links) {
  final seen = <String>{};
  final result = <_AnimekoEpisodeLink>[];
  for (final link in links) {
    if (seen.add(link.url)) result.add(link);
  }
  return result;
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
  return element.querySelector('a') == null
      ? ''
      : _nodeHref(element.querySelector('a')!);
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

bool _matchesOptionalPattern(String value, String pattern) {
  if (pattern.trim().isEmpty) return true;
  try {
    return RegExp(pattern, caseSensitive: false).hasMatch(value);
  } catch (_) {
    return true;
  }
}

int? _animekoEpisodeSort(String title, String pattern) {
  final text = _cleanText(title);
  if (text.isEmpty) return null;
  if (pattern.trim().isNotEmpty) {
    try {
      final match = RegExp(pattern, caseSensitive: false).firstMatch(text);
      if (match == null || match.groupCount == 0) return null;
      final value = match.groupNames.contains('ep')
          ? match.namedGroup('ep')
          : match.group(1);
      return int.tryParse(value ?? '');
    } on FormatException {
      return null;
    }
  }
  return null;
}

String _animekoSearchUrl(String template, String keyword) {
  return _searchUrl(template, keyword);
}

List<String> _animekoSearchKeywords(
  AnimeSubject subject,
  AnimekoWebSelectorConfig config,
) {
  final seen = <String>{};
  return _searchKeywords(subject)
      .map(
        (item) => config.searchRemoveSpecial
            ? item.replaceAll(RegExp(r'[^\w\u4e00-\u9fffぁ-んァ-ン一-龥]+'), ' ')
            : item,
      )
      .map(
        (item) => config.searchUseOnlyFirstWord
            ? item.split(RegExp(r'\s+')).first
            : item,
      )
      .map((item) => item.trim())
      .where((item) {
        final normalized = _normalizeTitle(item);
        return normalized.isNotEmpty && seen.add(normalized);
      })
      .toList(growable: false);
}

String _animekoVideoReferer(AnimekoWebSelectorConfig config, String fallback) {
  final referer = config.videoReferer.trim();
  return referer.isEmpty ? fallback : referer;
}
