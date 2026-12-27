part of '../rule_playback_resolver.dart';

// TVBox JSON/XML catalog search and episode resolution.

extension _TvBoxApiResolution on RulePlaybackResolver {
  Future<List<PlaybackLine>> _resolveTvBoxApi(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode,
    Stopwatch started, {
    required bool xml,
    required bool verifyPlayable,
  }) async {
    final _TvBoxPage Function(String) decodePage = xml
        ? (text) => (items: _tvBoxXmlItems(text), pages: 1)
        : _tvBoxJsonPage;
    final endpoint = Uri.tryParse(rule.baseUrl.trim());
    if (endpoint == null || !endpoint.hasScheme || endpoint.host.isEmpty) {
      return [_unavailableLine(rule, subject, episode, '这个来源的地址不对，用不了。')];
    }

    final searches = <Future<_RankedResult<_TvBoxHit>?>>[];
    var preference = 0;
    for (final keyword in _searchKeywords(subject)) {
      for (final searchUri in _tvBoxSearchUris(
        endpoint,
        keyword,
        action: rule.rawConfig['searchAction']?.toString(),
      )) {
        searches.add(
          _searchTvBoxItem(
            client,
            rule,
            subject,
            episode,
            endpoint,
            searchUri,
            preference++,
            decodePage,
          ),
        );
      }
    }
    final hit = await _firstConfidentResult(searches);
    if (hit == null) {
      return [_unavailableLine(rule, subject, episode, '接口没有匹配到当前条目。')];
    }
    var item = hit.item;
    if (_tvBoxPlayUrl(item).isEmpty) {
      final vodId = item['vod_id']?.toString().trim() ?? '';
      if (vodId.isNotEmpty) {
        for (final detailUri in _tvBoxDetailUris(endpoint, vodId)) {
          try {
            final details = decodePage(
              await _get(
                client,
                detailUri,
                _headers(rule: rule, referer: endpoint.toString()),
              ),
            ).items;
            if (details.isEmpty) continue;
            // Some feeds return several records or reveal category/year only
            // on the detail response. Recheck identity before touching media.
            final matched = _matchTvBoxDetail(item, details, subject, episode);
            if (matched == null) continue;
            item = matched;
            if (_tvBoxPlayUrl(item).isNotEmpty) {
              break;
            }
          } catch (_) {
            // 聚合接口的 detail/videolist 支持并不一致，逐个尝试。
          }
        }
      }
    }

    final type = subjectContentTypeOf(subject);
    final movie = type == SubjectContentType.movie;
    final rawGroups = _tvBoxPlayGroups(item);
    final groups = movie && episode.number == 1
        ? _filmGroups(rawGroups)
        : rawGroups;
    final broadcast = type == SubjectContentType.anime
        ? broadcastNumbering(subject, _tvBoxTitle(item))
        : null;
    final lookup = playbackChapterTarget(
      subject,
      broadcast == null
          ? hit.lookup ?? _seasonLookupForItem(item, episode, type)
          : episode,
    );
    final selections = [
      for (final group in groups)
        _pickTvBoxEpisode(
          group.episodes,
          lookup,
          movie: movie,
          broadcast: broadcast,
        ),
    ];
    if (groups.isNotEmpty && selections.every((entry) => entry == null)) {
      return [_unavailableLine(rule, subject, episode, '已匹配作品，但来源缺少本集。')];
    }
    final lines = await _collectPlaybackCandidates(
      [
        for (var index = 0; index < groups.length; index++)
          () => _resolveTvBoxLine(
            client,
            rule,
            episode,
            endpoint,
            groups[index],
            started,
            selected: selections[index],
            verifyPlayable: verifyPlayable,
          ),
      ],
      verifyPlayable: verifyPlayable,
      candidateTimeout: timeout >= const Duration(seconds: 5)
          ? timeout + const Duration(seconds: 5)
          : timeout,
      pendingCandidate: (index) {
        final group = groups[index];
        final selected = selections[index];
        if (selected == null) return null;
        final url = _normalizePlayableUrl(selected.url, endpoint.toString());
        if (!_looksPlayable(url)) return null;
        return _deadLine(
          rule,
          episode,
          url: url,
          title: '${selected.title} · ${group.name}',
          latency: null,
          message: '线路验证未完成，仍保留在完整列表中，可重新查找。',
          headers: _headers(rule: rule, referer: endpoint.toString()),
          routeKey: '${group.index}:${group.name}',
        );
      },
    );
    if (lines.isEmpty) {
      return [
        _unavailableLine(rule, subject, episode, '已找到条目，但当前集没有可直接播放的地址。'),
      ];
    }
    return lines;
  }

  Future<_RankedResult<_TvBoxHit>?> _searchTvBoxItem(
    http.Client client,
    RulePlugin rule,
    AnimeSubject subject,
    AnimeEpisode episode,
    Uri endpoint,
    Uri searchUri,
    int preference,
    _TvBoxPage Function(String) decodePage,
  ) async {
    try {
      // A short film query can fill the entire first page with spin-offs
      // and unrelated web dramas. Only follow declared pages for the main
      // query. Never multiply every alias/action or guess an unbounded range.
      final canPage =
          preference == 0 &&
          subjectContentTypeOf(subject) == SubjectContentType.movie &&
          !searchUri.queryParameters.containsKey('pg');
      String? lastPage;
      var uri = searchUri;
      for (var page = 1; page <= 3; page++) {
        if (_activeRulePlaybackResolveContext?.cancellationToken?.isCancelled ==
            true) {
          return null;
        }
        final response = decodePage(
          await _get(
            client,
            uri,
            _headers(rule: rule, referer: endpoint.toString()),
          ),
        );
        final items = response.items;
        final season = _splitSeriesHit(items, subject, episode);
        if (season != null) {
          return _RankedResult(
            value: season,
            score: 135,
            preference: preference,
          );
        }
        final match = _rankBestTvBoxItem(items, subject, episode, preference);
        if (match != null) {
          // A faster keyword/action sometimes returns just season one.
          // Keep its missing-episode explanation, but not as an early winner.
          final incomplete =
              subjectContentTypeOf(subject) == SubjectContentType.series &&
              episode.seasonNumber == null &&
              seasonNumberInLabel(match.value['vod_name']?.toString() ?? '') ==
                  1 &&
              _tvBoxPlayGroups(match.value).every(
                (group) => _pickTvBoxEpisode(group.episodes, episode) == null,
              );
          return _RankedResult(
            value: (item: match.value, lookup: null),
            score: incomplete ? 79 : match.score,
            preference: preference,
          );
        }
        if (!canPage || items.isEmpty || page >= response.pages || page == 3) {
          return null;
        }
        final signature = jsonEncode([
          for (final item in items) [item['vod_id'], item['vod_name']],
        ]);
        if (signature == lastPage) break;
        lastPage = signature;
        uri = searchUri.replace(
          queryParameters: {
            ...searchUri.queryParameters,
            'pg': (page + 1).toString(),
          },
        );
      }
      return null;
    } catch (_) {
      // TVBox 聚合接口格式并不完全一致，单个查询失败时让其他查询继续。
      return null;
    }
  }

  Future<PlaybackLine?> _resolveTvBoxLine(
    http.Client client,
    RulePlugin rule,
    AnimeEpisode episode,
    Uri endpoint,
    _TvBoxPlayGroup group,
    Stopwatch started, {
    required _EpisodeLink? selected,
    required bool verifyPlayable,
  }) async {
    if (selected == null) return null;
    final playableUrl = _normalizePlayableUrl(
      selected.url,
      endpoint.toString(),
    );
    if (!_looksPlayable(playableUrl)) return null;
    final headers = _headers(rule: rule, referer: endpoint.toString());
    final title = group.name.trim().isEmpty
        ? selected.title
        : '${selected.title} · ${group.name}';
    final routeKey = '${group.index}:${group.name}';
    try {
      // Only anonymous public catalogues on the Windows relay can reuse
      // their just-verified response. Keep the wire identity identical.
      final handoff =
          !kIsWeb &&
              defaultTargetPlatform == TargetPlatform.windows &&
              rule.requestHeaders.isEmpty &&
              !rule.requiresPrivateAuth &&
              !rule.requiresManualVerification &&
              endpoint.isScheme('https') &&
              endpoint.userInfo.isEmpty &&
              !endpoint.hasQuery &&
              playableUrl.endsWith('.m3u8')
          ? _HlsProbeSamples()
          : null;
      if (handoff != null) headers['Accept'] = '*/*';
      final generation = _cacheGeneration;
      final probe = await _probePlayableUrl(
        client,
        playableUrl,
        headers,
        enrichMetadata: verifyPlayable,
        handoff: handoff,
      );
      final line = _lineFromProbe(
        rule,
        episode,
        probe,
        url: playableUrl,
        title: title,
        referer: endpoint.toString(),
        headers: headers,
        routeKey: routeKey,
      );
      if (generation == _cacheGeneration &&
          _activeRulePlaybackResolveContext?.cancellationToken?.isCancelled !=
              true) {
        final start = handoff?.forOpen(line, headers);
        if (start != null) _rememberVod(line, start);
      }
      return line;
    } catch (error) {
      if (_activeRulePlaybackResolveContext?.cancellationToken?.isCancelled ==
          true) {
        return null;
      }
      // Keep the route and explain policy/network failures; never relax its
      // media permissions just to make an inventory entry appear playable.
      return _deadLine(
        rule,
        episode,
        url: playableUrl,
        title: title,
        latency: started.elapsed,
        message: _friendlyError(error),
        headers: headers,
        routeKey: routeKey,
      );
    }
  }
}

List<Uri> _tvBoxSearchUris(Uri endpoint, String keyword, {String? action}) {
  final result = <String, Uri>{};
  // Some public MacCMS APIs accept keyword search only with ac=list.
  // A reviewed declaration avoids probing several redundant actions per title.
  final actions = const {'list', 'detail', 'videolist'}.contains(action)
      ? [action!]
      : const ['detail', 'videolist'];
  for (final action in actions) {
    final query = <String, String>{...endpoint.queryParameters}
      ..remove('ids')
      ..['ac'] = action
      ..['wd'] = keyword;
    final uri = endpoint.replace(queryParameters: query);
    result[uri.toString()] = uri;
  }
  return result.values.toList(growable: false);
}

List<Uri> _tvBoxDetailUris(Uri endpoint, String vodId) {
  final result = <String, Uri>{};
  for (final action in const ['detail', 'videolist']) {
    final query = <String, String>{...endpoint.queryParameters}
      ..remove('wd')
      ..['ac'] = action
      ..['ids'] = vodId;
    final uri = endpoint.replace(queryParameters: query);
    result[uri.toString()] = uri;
  }
  return result.values.toList(growable: false);
}

typedef _TvBoxPage = ({List<Map<String, dynamic>> items, int pages});

_TvBoxPage _tvBoxJsonPage(String text) {
  final decoded = jsonDecode(text);
  final count = decoded is Map ? decoded['pagecount'] : null;
  return (
    items: _tvBoxItems(decoded),
    pages: int.tryParse(count?.toString() ?? '') ?? 1,
  );
}

List<Map<String, dynamic>> _tvBoxItems(Object? decoded) {
  Object? value = decoded;
  if (value is Map) {
    value = value['list'] ?? value['data'] ?? value['items'];
    if (value is Map) value = value['list'] ?? value['items'];
  }
  if (value is! List) return const [];
  return value
      .whereType<Map>()
      .map((item) => item.cast<String, dynamic>())
      .toList(growable: false);
}

List<Map<String, dynamic>> _tvBoxXmlItems(String source) {
  final document = XmlDocument.parse(source);
  final videos = document.descendants.whereType<XmlElement>().where(
    (element) => element.name.local.toLowerCase() == 'video',
  );
  return videos
      .map((video) {
        final playSources = <String>[];
        final playGroups = <String>[];
        final downloads = video.descendants.whereType<XmlElement>().where(
          (element) => element.name.local.toLowerCase() == 'dd',
        );
        for (final download in downloads) {
          final playText = download.innerText.trim();
          if (playText.isEmpty) continue;
          playGroups.add(playText);
          final flag = download.getAttribute('flag')?.trim() ?? '';
          playSources.add(flag.isEmpty ? '线路${playSources.length + 1}' : flag);
        }
        return <String, dynamic>{
          'vod_id': _xmlChildText(video, const ['id', 'vod_id']),
          'vod_name': _xmlChildText(video, const ['name', 'vod_name', 'title']),
          'vod_year': _xmlChildText(video, const ['year', 'vod_year']),
          'vod_area': _xmlChildText(video, const ['area', 'vod_area']),
          'type_name': _xmlChildText(video, const ['type', 'type_name']),
          'vod_play_from': playSources.join(r'$$$'),
          'vod_play_url': playGroups.join(r'$$$'),
        };
      })
      .toList(growable: false);
}

String _xmlChildText(XmlElement parent, List<String> names) {
  final normalized = names.map((name) => name.toLowerCase()).toSet();
  for (final child in parent.childElements) {
    if (normalized.contains(child.name.local.toLowerCase())) {
      return child.innerText.trim();
    }
  }
  return '';
}

typedef _TvBoxHit = ({Map<String, dynamic> item, AnimeEpisode? lookup});

// Local numbering belongs only to matching the selected season. Never
// replace the episode used to identify the line, progress, or next warmup.
AnimeEpisode _seasonLookup(AnimeEpisode episode, int season, int local) =>
    AnimeEpisode.fromJson({
      ...episode.toJson(),
      'number': local,
      'seasonNumber': season,
      'seasonEpisodeNumber': local,
    });

AnimeEpisode _seasonLookupForItem(
  Map<String, dynamic> item,
  AnimeEpisode episode,
  SubjectContentType type,
) {
  final local = episode.seasonEpisodeNumber;
  final season = episode.seasonNumber;
  if (local == null ||
      local <= 0 ||
      season == null ||
      season <= 0 ||
      seasonNumberInLabel(
            _tvBoxTitle(item),
            animeTitle: type == SubjectContentType.anime,
          ) !=
          season) {
    return episode;
  }
  return _seasonLookup(episode, season, local);
}

final _seasonSuffix = RegExp(
  r'(?:第\s*[0-9０-９一二三四五六七八九十两兩]+\s*季|season\s*[0-9０-９]+|s[0-9０-９]+)$',
  caseSensitive: false,
);
final _seriesOrdinal = RegExp(r'^(?:第)?0*(\d+)(?:集)?$');

/// Some series have only a flat 1..N catalogue. Derive offsets only from
/// a complete, unambiguous partition in one response. Never guess a season
/// length, merge search pages or count extras as episodes.
_TvBoxHit? _splitSeriesHit(
  List<Map<String, dynamic>> items,
  AnimeSubject subject,
  AnimeEpisode episode,
) {
  if (items.length < 2 ||
      subjectContentTypeOf(subject) != SubjectContentType.series ||
      episode.seasonNumber != null ||
      episode.seasonEpisodeNumber != null ||
      episode.number < 1 ||
      episode.number > subject.totalEpisodes ||
      !isMainEpisode(episode) ||
      seasonNumberInLabel(subject.title) != null ||
      seasonNumberInLabel(subject.originalTitle) != null) {
    return null;
  }
  final startYear = _catalogYear(subject.date);
  if (startYear == null) return null;
  final targets = _TitleQuery(subject).names;
  final seasons = <int, ({Map<String, dynamic> item, int year, int count})>{};
  var total = 0;
  for (final item in items) {
    final title = item['vod_name']?.toString().trim() ?? '';
    if (title.isEmpty || title.length > 512) continue;
    final suffix = _seasonSuffix.firstMatch(title);
    if (suffix == null ||
        !targets.contains(_normalizeTitle(title.substring(0, suffix.start)))) {
      continue;
    }
    final category = _tvBoxTypeName(item) ?? '';
    if (_tvBoxCategory(category) != SubjectContentType.series ||
        catalogEntryConflicts(
          SubjectContentType.series,
          subject,
          episode,
          item,
          category,
        ) ||
        RegExp(r'解说|解說|预告|預告|花絮|短剧|短劇').hasMatch(category)) {
      continue;
    }
    final n = seasonNumberInLabel(suffix[0]!);
    final year = _tvBoxYear(item);
    if (n == null || year == null || seasons.containsKey(n)) return null;
    final groups = _tvBoxPlayGroups(item);
    if (groups.isEmpty) return null;
    final count = groups.first.episodes.length;
    total += count;
    if (total > subject.totalEpisodes) return null;
    for (final group in groups) {
      if (group.episodes.length != count) return null;
      for (final (i, entry) in group.episodes.indexed) {
        if (entry.title.length > 32) return null;
        final ordinal = _seriesOrdinal.firstMatch(entry.title);
        if (ordinal == null || int.tryParse(ordinal[1]!) != i + 1) return null;
      }
    }
    seasons[n] = (item: item, year: year, count: count);
  }
  if (seasons.length < 2 ||
      total != subject.totalEpisodes ||
      seasons[1]?.year != startYear) {
    return null;
  }
  var previousYear = startYear;
  var offset = 0;
  _TvBoxHit? hit;
  for (var n = 1; n <= seasons.length; n++) {
    final season = seasons[n];
    if (season == null || season.year < previousYear) return null;
    previousYear = season.year;
    final local = episode.number - offset;
    if (local > 0 && local <= season.count) {
      hit = (item: season.item, lookup: _seasonLookup(episode, n, local));
    }
    offset += season.count;
  }
  return hit;
}

Map<String, dynamic>? _matchTvBoxDetail(
  Map<String, dynamic> item,
  List<Map<String, dynamic>> details,
  AnimeSubject subject,
  AnimeEpisode episode,
) {
  final vodId = item['vod_id']?.toString().trim();
  final candidates = <Map<String, dynamic>>[];
  for (final detail in details) {
    final id = detail['vod_id']?.toString().trim() ?? '';
    final title = _tvBoxTitle(detail);
    // XML emits empty fields where JSON often omits them. Inherit a title
    // only on an ID match. A supplied title must always be re-evaluated.
    if (id.isEmpty ? title.isEmpty : id != vodId) continue;
    candidates.add({
      ...item,
      ...detail,
      // Detail aliases must outrank the search row's canonical fields.
      // An empty XML value carries no new identity information.
      'vod_name': title.isEmpty ? _tvBoxTitle(item) : title,
      'type_name': _tvBoxTypeName(detail) ?? _tvBoxTypeName(item),
      'vod_year': _tvBoxYear(detail) ?? _tvBoxYear(item),
    });
  }
  return _rankBestTvBoxItem(candidates, subject, episode, 0)?.value;
}

String? _tvBoxField(Map<String, dynamic> item, List<String> keys) {
  for (final key in keys) {
    final value = item[key]?.toString().trim();
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

String _tvBoxTitle(Map<String, dynamic> item) =>
    _tvBoxField(item, const ['vod_name', 'name', 'title']) ?? '';

String? _tvBoxTypeName(Map<String, dynamic> item) =>
    _tvBoxField(item, const ['type_name', 'type']);

int? _tvBoxYear(Map<String, dynamic> item) =>
    _catalogYear(item['vod_year']) ?? _catalogYear(item['year']);

final _nonEpisodeCategory = RegExp(r'解说|解說|预告|預告|花絮|短视频|短視頻');

_RankedResult<Map<String, dynamic>>? _rankBestTvBoxItem(
  List<Map<String, dynamic>> items,
  AnimeSubject subject,
  AnimeEpisode episode,
  int preference,
) {
  if (items.isEmpty) return null;
  final query = _TitleQuery(subject);
  final targetType = query.type;
  final expectedYear = query.year;
  final anime = targetType == SubjectContentType.anime;
  final namedSeason = query.namedSeason;
  final requestedSeason = chapterSeason(episode) ?? namedSeason;
  // Season 1 is implicit for TV series. Do not reward an extra first-season
  // label, and stop only at a score no later candidate can improve on.
  final rewardSeason =
      targetType != SubjectContentType.movie &&
      requestedSeason != null &&
      !(targetType == SubjectContentType.series &&
          namedSeason == null &&
          requestedSeason == 1);
  const categoryBonus = 8;
  final yearBonus = expectedYear == null ? 0 : 10;
  final seasonBonus = rewardSeason ? 32 : 0;
  final maximum = 100 + categoryBonus + yearBonus + seasonBonus;
  _RankedResult<Map<String, dynamic>>? best;
  for (final item in items) {
    final title = _tvBoxTitle(item);
    if (title.isEmpty || title.length > 512) continue;
    final key = _normalizeTitle(title);
    final score = query.score(title, key);
    if (score < 80) continue;
    final category = _tvBoxTypeName(item) ?? '';
    if (_nonEpisodeCategory.hasMatch(category)) continue;
    final candidateType = _tvBoxCategory(category);
    // Several catalogues use 动画片 for both animated films and TV shows.
    final sharedAnimation = anime && const {'动画片', '動畫片'}.contains(category);
    if (candidateType != null &&
        candidateType != targetType &&
        !sharedAnimation) {
      continue;
    }
    if (catalogEntryConflicts(targetType, subject, episode, item, category)) {
      continue;
    }
    final candidateYear = _tvBoxYear(item);
    if (targetType == SubjectContentType.movie &&
        !query.matchesFilm(key, expectedYear ?? candidateYear)) {
      continue;
    }
    final candidateSeason = targetType == SubjectContentType.movie
        ? null
        : seasonNumberInLabel(title, animeTitle: anime);
    if (candidateSeason != null && candidateSeason != (requestedSeason ?? 1)) {
      continue;
    }
    // A multi-season catalogue gives the premiere date of the entire show.
    // A separately published, explicitly matched later season has its own year.
    final laterSeason = namedSeason == null && (candidateSeason ?? 1) > 1;
    if (!laterSeason && expectedYear != null) {
      if (candidateYear != null && (expectedYear - candidateYear).abs() > 1) {
        continue;
      }
      // Reject a conflicting year suffix only on the exact base name.
      if (targetType == SubjectContentType.series && score < 100) {
        final suffix = _titleYearSuffix.firstMatch(key);
        if (suffix != null &&
            int.tryParse(suffix[1]!) != expectedYear &&
            query.names.contains(key.substring(0, suffix.start))) {
          continue;
        }
      }
    }
    final yearScore = expectedYear == null || candidateYear == null
        ? 0
        : expectedYear == candidateYear
        ? yearBonus
        : 4;
    final total =
        score +
        (candidateType == targetType ? categoryBonus : 0) +
        yearScore +
        (candidateSeason == requestedSeason ? seasonBonus : 0);
    if (total <= (best?.score ?? 0)) continue;
    best = _RankedResult(value: item, score: total, preference: preference);
    if (total == maximum) break;
  }
  return best;
}

final _movieCategory = RegExp(r'电影|片|movie|film', caseSensitive: false);
final _animeCategory = RegExp(r'动漫|动画|動漫|動畫|anime', caseSensitive: false);
final _seriesCategory = RegExp(
  r'电视剧|连续剧|国产剧|内地剧|大陆剧|欧美剧|香港剧|台湾剧|韩国剧|日本剧|海外剧|泰剧|陆剧|港剧|台剧|韩剧|日剧|美剧|综艺|series',
  caseSensitive: false,
);

SubjectContentType? _tvBoxCategory(String value) {
  if (_movieCategory.hasMatch(value)) return SubjectContentType.movie;
  if (_animeCategory.hasMatch(value)) return SubjectContentType.anime;
  if (_seriesCategory.hasMatch(value)) return SubjectContentType.series;
  return null;
}

String _tvBoxPlayUrl(Map<String, dynamic>? item) {
  if (item == null) return '';
  return item['vod_play_url']?.toString() ??
      item['play_url']?.toString() ??
      item['url']?.toString() ??
      '';
}

List<_TvBoxPlayGroup> _tvBoxPlayGroups(Map<String, dynamic>? item) {
  final playText = _tvBoxPlayUrl(item).trim();
  if (playText.isEmpty) return const [];
  final sourceNames = (item?['vod_play_from']?.toString() ?? '').split(r'$$$');
  final groups = playText.split(r'$$$');
  final result = <_TvBoxPlayGroup>[];
  for (final (groupIndex, group) in groups.indexed) {
    final episodes = <_EpisodeLink>[];
    for (final entry in group.split('#')) {
      final raw = entry.trim();
      if (raw.isEmpty) continue;
      final separator = raw.indexOf(r'$');
      final title = separator < 0 ? '' : raw.substring(0, separator).trim();
      final url = separator < 0 ? raw : raw.substring(separator + 1).trim();
      if (url.isEmpty) continue;
      episodes.add(_EpisodeLink(title: title, url: url));
    }
    if (episodes.isEmpty) continue;
    result.add(
      _TvBoxPlayGroup(
        name: groupIndex < sourceNames.length
            ? sourceNames[groupIndex].trim()
            : '线路${groupIndex + 1}',
        episodes: episodes,
        index: groupIndex,
      ),
    );
  }
  // MacCMS feeds almost always publish both an HTML share/player route
  // (`/share/...`, `/play/...`) and a direct `.m3u8` route separated by `$$$`.
  // Drop HTML player groups whenever direct media routes exist so dead web
  // pages never starve the probe limiter.
  bool isDirectMediaGroup(_TvBoxPlayGroup group) =>
      group.episodes.any((ep) => _isExplicitPlayableUrl(ep.url));
  final directGroups = result.where(isDirectMediaGroup).toList(growable: false);
  if (directGroups.isNotEmpty) return directGroups;
  return result;
}

// Some MacCMS rows combine a feature and an entire TV series with the
// same title and year. In a film lookup, the catalogue's synthetic episode
// number 1 must not cause 第01集 to outrank the actual feature.
final _filmVariant = RegExp(
  r'^(?:正片|完整版|電影版|电影版|蓝光|藍光|高清|超清|4K|UHD|FHD|HD|BD|(?:720|1080|2160)P|国语|國語|粤语|粵語|普通话|原声|原聲)'
  r'(?:[ _.-]*(?:国语|國語|粤语|粵語|普通话|原声|原聲|中英双字|双语|雙語|中字|中文字幕|版|高清|无删减|未删减|(?:720|1080|2160)P))*$',
  caseSensitive: false,
);
final _seriesEntry = RegExp(
  r'第\s*\d+\s*[集话話回期]|^(?:s\d+\s*)?(?:ep(?:isode)?|e)\s*\d+',
  caseSensitive: false,
);

List<_TvBoxPlayGroup> _filmGroups(List<_TvBoxPlayGroup> groups) {
  // A secondary language edition can use a different CDN. Keep distinct
  // feature URLs if the first is down, within the existing probe limiter.
  final result = <_TvBoxPlayGroup>[];
  var nextIndex = groups.isEmpty ? 0 : groups.last.index + 1;
  for (final group in groups) {
    final seen = <String>{};
    final editions = group.episodes
        .where(
          (item) =>
              item.title.length <= 64 &&
              _filmVariant.hasMatch(item.title) &&
              _isExplicitPlayableUrl(item.url) &&
              seen.add(item.url),
        )
        .take(3)
        .toList();
    if (editions.isEmpty) {
      if (!group.episodes.any((item) => _seriesEntry.hasMatch(item.title)) ||
          group.episodes.length == 1) {
        result.add(group);
      }
      continue;
    }
    for (final (i, edition) in editions.indexed) {
      result.add(
        _TvBoxPlayGroup(
          name: group.name,
          episodes: [edition],
          index: i == 0 ? group.index : nextIndex++,
        ),
      );
    }
  }
  return result;
}

_EpisodeLink? _pickTvBoxEpisode(
  List<_EpisodeLink> candidates,
  AnimeEpisode episode, {
  bool movie = false,
  BroadcastNumbering? broadcast,
}) => matchingEpisodes(
  candidates,
  episode,
  (item) => item.title,
  broadcast: broadcast,
  movie: movie,
).firstOrNull;

class _TvBoxPlayGroup {
  const _TvBoxPlayGroup({
    required this.name,
    required this.episodes,
    required this.index,
  });

  final String name;
  final List<_EpisodeLink> episodes;
  final int index;
}
