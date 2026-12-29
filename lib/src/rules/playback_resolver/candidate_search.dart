part of '../rule_playback_resolver.dart';

// Shared candidate scheduling and title matching.

class _EpisodeLink {
  const _EpisodeLink({required this.title, required this.url});

  final String title;
  final String url;
}

typedef _DirectRoute = ({
  String url,
  String title,
  String key,
  Map<String, String> headers,
});

extension _CandidateLines on _RuleLookup {
  /// Build candidates lazily. A quick lookup often uses just the first three
  /// slots. A complete lookup must preserve every advertised route on timeout.
  Future<List<PlaybackLine>> _directRoutes(
    int count,
    String referer,
    _DirectRoute? Function(int) select, {
    bool allowHandoff = false,
    Stopwatch? failureTimer,
    Duration? budget,
  }) {
    PlaybackLine line(_DirectRoute route, _PlayableProbeResult probe) =>
        _lineFromProbe(
          probe,
          url: route.url,
          title: route.title,
          referer: referer,
          headers: route.headers,
          routeKey: route.key,
        );

    Future<PlaybackLine?> verify(int index) async {
      final route = select(index);
      if (route == null) return null;
      try {
        final handoff = allowHandoff && route.url.endsWith('.m3u8')
            ? _HlsProbeSamples()
            : null;
        if (handoff != null) route.headers['Accept'] = '*/*';
        final generation = resolver._cacheGeneration;
        final probe = await _probePlayableUrl(
          route.url,
          route.headers,
          enrichMetadata: verifyPlayable,
          handoff: handoff,
        );
        final result = line(route, probe);
        if (generation == resolver._cacheGeneration && !cancelled) {
          final start = handoff?.forOpen(result, route.headers);
          if (start != null) resolver._rememberVod(result, start);
        }
        return result;
      } catch (error) {
        if (cancelled) return null;
        return line(
          route,
          _PlayableProbeResult(
            false,
            _friendlyError(error),
            latency: failureTimer?.elapsed,
          ),
        );
      }
    }

    return _collectPlaybackCandidates(
      count,
      verify,
      budget: budget,
      pendingCandidate: (index) {
        final route = select(index);
        if (route == null) return null;
        return line(
          route,
          const _PlayableProbeResult(false, '线路验证未完成，仍保留在完整列表中，可重新查找。'),
        );
      },
    );
  }

  Future<List<PlaybackLine>> _collectPlaybackCandidates(
    int count,
    Future<PlaybackLine?> Function(int index) request, {
    Duration? budget,
    bool Function(PlaybackLine line)? preferredQuickCandidate,
    PlaybackLine? Function(int index)? pendingCandidate,
  }) async {
    if (count == 0) return const [];
    if (verifyPlayable) {
      final candidateTimeout = budget ?? timeout;
      final results = List<PlaybackLine?>.filled(count, null);
      var nextIndex = 0;
      var expired = false;
      Future<void> worker() async {
        while (!expired && nextIndex < count && !cancelled) {
          final index = nextIndex++;
          try {
            results[index] = await request(index).timeout(candidateTimeout);
          } catch (_) {
            // One slow/broken route must not erase the other returned routes.
          }
        }
      }

      final work = Future.wait(
        List.generate(count < 4 ? count : 4, (_) => worker()),
      );
      if (pendingCandidate == null) {
        await work;
      } else {
        // Direct API inventories are known before probes. Return every known
        // route within the rule budget, keeping pending ones non-playable.
        await work.timeout(
          candidateTimeout,
          onTimeout: () {
            expired = true;
            return <void>[];
          },
        );
      }
      return [
        for (var index = 0; index < results.length; index++)
          ?(results[index] ?? pendingCandidate?.call(index)),
      ];
    }

    // The startup lookup only needs one usable route. Waiting for every road in
    // the same rule made one slow play page hold back faster siblings and often
    // pushed the whole rule beyond the outer quick-lookup budget. Start at most
    // three roads at once and stop once a preferred choice is available.
    const concurrency = 3;
    final ranker = LocalRouteRanker.instance;
    final result = Completer<List<PlaybackLine>>();
    PlaybackLine? firstUnavailable;
    ({PlaybackLine line, int rank})? best;
    Timer? deadline;
    Timer? retry;
    int? extraEnd;
    var next = 0;
    var active = 0;

    void finish(PlaybackLine? line) {
      if (result.isCompleted) return;
      deadline?.cancel();
      retry?.cancel();
      result.complete([?line]);
    }

    void consider(PlaybackLine? line) {
      if (result.isCompleted || line == null) return;
      if (!line.available) {
        firstUnavailable ??= line;
        return;
      }
      final preferred = preferredQuickCandidate?.call(line) ?? true;
      final rank = ranker.autoplayPenalty(line) * 2 + (preferred ? 0 : 1);
      if (rank == 0) return finish(line);
      if (best == null || rank < best!.rank) best = (line: line, rank: rank);
      final remaining =
          RulePlaybackResolver.quickRuleTimeout -
          const Duration(milliseconds: 100) -
          lookupTimer.elapsed;
      final allowance = ranker.isLastResort(line)
          ? LocalRouteRanker.alternativeWait
          : const Duration(milliseconds: 1100);
      final grace = remaining < allowance ? remaining : allowance;
      if (grace <= Duration.zero) return finish(best!.line);
      deadline ??= Timer(grace, () => finish(best!.line));
    }

    // Keep three slots busy until we have a fallback. Only a last-resort
    // match may open one extra batch while waiting for a better candidate.
    void dispatch({bool expand = false}) {
      if (result.isCompleted) return;
      final fallback = best?.line;
      if (fallback != null) {
        if (!ranker.isLastResort(fallback)) {
          if (active == 0) finish(fallback);
          return;
        }
        if (extraEnd == null && next < count) {
          if (!expand && active > 0) {
            retry ??= Timer(
              const Duration(milliseconds: 300),
              () => dispatch(expand: true),
            );
            return;
          }
          extraEnd = next + concurrency;
        }
      }
      Future<void> run(int index) async {
        try {
          consider(await request(index));
        } catch (_) {
          // A failed provider slot must not cancel the other candidates.
        } finally {
          active--;
          dispatch();
        }
      }

      while (!result.isCompleted &&
          active < concurrency &&
          next < count &&
          next < (extraEnd ?? count)) {
        active++;
        unawaited(run(next++));
      }
      if (active == 0) finish(best?.line ?? firstUnavailable);
    }

    final unlink = cancellationToken?.register(() => finish(null));
    try {
      dispatch();
      return await result.future;
    } finally {
      unlink?.call();
    }
  }
}

class _RankedResult<T> {
  const _RankedResult({
    required this.value,
    required this.score,
    required this.preference,
  });

  final T value;
  final int score;
  final int preference;
}

bool _isHlsPlaybackLine(PlaybackLine line) =>
    line.format.trim().toUpperCase() == 'HLS' ||
    (line.url?.toLowerCase().contains('.m3u8') ?? false);

Future<T?> _firstConfidentResult<T>(List<Future<_RankedResult<T>?>> requests) {
  if (requests.isEmpty) return Future<T?>.value();

  final completer = Completer<T?>();
  _RankedResult<T>? best;
  Object? firstError;
  StackTrace? firstStackTrace;
  var remaining = requests.length;

  for (final request in requests) {
    unawaited(() async {
      try {
        final result = await request;
        if (result != null) {
          final current = best;
          if (current == null ||
              result.score > current.score ||
              (result.score == current.score &&
                  result.preference < current.preference)) {
            best = result;
          }
          if (result.score >= 80 && !completer.isCompleted) {
            completer.complete(result.value);
          }
        }
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      } finally {
        remaining--;
        if (remaining == 0 && !completer.isCompleted) {
          final result = best;
          if (result != null) {
            completer.complete(result.value);
          } else if (firstError != null) {
            completer.completeError(firstError!, firstStackTrace);
          } else {
            completer.complete(null);
          }
        }
      }
    }());
  }
  return completer.future;
}

String _searchUrl(String template, String keyword) {
  final encoded = Uri.encodeQueryComponent(keyword);
  return template
      .replaceAll('@keyword', encoded)
      .replaceAll('{keyword}', encoded)
      .replaceAll('{wd}', encoded)
      .replaceAll('{pg}', '1');
}

String _searchBody(String template, String keyword) {
  final encoded = Uri.encodeQueryComponent(keyword);
  return template
      .replaceAll('{wd}', encoded)
      .replaceAll('@keyword', encoded)
      .replaceAll('{pg}', '1');
}

List<String> _searchKeywords(AnimeSubject subject) =>
    _distinctTitles([subject.title, subject.originalTitle]);

List<String> _distinctTitles(Iterable<String> values) {
  final seen = <String>{};
  final titles = <String>[];
  for (final value in values) {
    final key = _normalizeTitle(value);
    if (key.isNotEmpty && seen.add(key)) titles.add(value.trim());
  }
  return titles;
}

// Keep the winning row and its numbering together across concurrent searches
// and the Animeko parser isolate. The search keyword cannot prove the part.
typedef _ChapterPage = ({
  Uri url,
  bool movie,
  bool localNumbering,
  BroadcastNumbering? broadcast,
});
// A malformed winning URI still ranks as a miss, as before.
typedef _RankedPage = _RankedResult<_ChapterPage?>;

Future<_ChapterPage?> _findDetail(
  List<String> keywords,
  Future<_RankedPage?> Function(String, int) search,
) => _firstConfidentResult<_ChapterPage?>([
  for (final (index, word) in keywords.indexed) search(word, index),
]);

// Preserve the first winner on a tie. Extract and resolve a link only if it
// can improve the match. API chapter identifiers are opaque when base is null.
_RankedPage? _rankBestHit<T>(
  Iterable<T> hits,
  _TitleQuery query,
  int preference, {
  required String Function(T) titleOf,
  required String Function(T) linkOf,
  String? base,
}) {
  _RankedPage? best;
  for (final hit in hits) {
    final title = titleOf(hit);
    if (title.length > 512) continue;
    final key = _normalizeTitle(title);
    if (key.isNotEmpty) query.results.listed = true;
    final score = query.score(title, key);
    if (score <= (best?.score ?? 0)) continue;
    if (query.type == SubjectContentType.movie
        ? !query.matchesFilm(key, query.year)
        : query.hasSeasonConflict(title) ||
              (score < 100 && query.hasSplitAliasConflict(title))) {
      continue;
    }
    query.results.matched = true;
    final raw = linkOf(hit);
    final url = base == null ? raw : _pageHref(raw, base);
    if (url == null || url.isEmpty) continue;
    final uri = Uri.tryParse(url);
    best = _RankedPage(
      value: uri == null
          ? null
          : (
              url: uri,
              movie: query.type == SubjectContentType.movie,
              localNumbering: query.confirmsSeason(title),
              broadcast: query.type == SubjectContentType.anime
                  ? broadcastNumbering(query.subject, title)
                  : null,
            ),
      score: score,
      preference: preference,
    );
    if (score == 100) break;
  }
  return best;
}

final _yearPattern = RegExp(r'(?:19|20)\d{2}');
int? _catalogYear(Object? value) => value == null
    ? null
    : int.tryParse(_yearPattern.firstMatch(value.toString())?[0] ?? '');

// A catalogue substring search can return a different film, a sequel or a
// compilation. Allow a year or a conventional language/edition suffix, never
// arbitrary text after the title. Keep the exact match first for numeric
// titles and for films with a year as part of their actual name.
final _movieEditionSuffix = RegExp(
  r'[\[【（(]?(?:国(?:语|配)?|粤(?:语)?|普通话|原声|原音|英语|日语|韩语|双语|中英双字|中文字幕|中字|修复|重映|加长|导演剪辑|高清|4k|1080p)(?:版)?[\]】）)]?$',
);
final _titleYearSuffix = RegExp(r'[\[【（(]?((?:19|20)\d{2})[\]】）)]?$');

// Search rank alone cannot prove identity. A series can have the same words
// as an unrelated longer title, even with year and category both matching.
// Qualifiers and complete alternative names are allowed at a boundary.
final _seriesVersion = RegExp(
  r'[\[【（(]?(?:中文|普通话|国配|国语|原声|日语|韩语|粤语|双语|英语|中英双字|中文字幕|中字|简中|繁中|配音|字幕|未删减|无删减|高清|超清|4k|1080p|720p|hd|bd)(?:版)?[\]】）)]?$',
);
final _animeSeason = RegExp(
  r'(?:第[0-9０-９一二三四五六七八九十两兩]+期|シーズン[0-9０-９一二三四五六七八九十两兩]+)$',
);
final _aliasBoundary = RegExp(r'[/／|｜、]');
final _alternateTitle = RegExp(r'[（(【\[《「]([^()（）【】\[\]《》「」]+)[）)】\]》」]$');

// A valid but unrelated list must not penalize the provider. Conversely,
// an empty parser result or a match with a broken link is not a known miss.
final class _ListingMatches {
  bool listed = false;
  bool matched = false;
  bool get missing => listed && !matched;

  void observe(bool hasEntries, bool hasMatch) {
    listed |= hasEntries;
    matched |= hasMatch;
  }
}

class _TitleQuery {
  _TitleQuery(this.subject, [this.episodeSeason]);

  final int? episodeSeason;
  final results = _ListingMatches();

  final AnimeSubject subject;
  late final type = subjectContentTypeOf(subject);
  late final year = _catalogYear(subject.date);
  late final names = {
    _normalizeTitle(subject.title),
    _normalizeTitle(subject.originalTitle),
  }..remove('');

  late final namedSeason = catalogSeason(subject, type);

  int? _season(String title) =>
      seasonNumberInLabel(title, animeTitle: type == SubjectContentType.anime);

  // Only the selected result can prove local numbering. An unrelated
  // alias cannot lend a season suffix to a bare title. Split broadcasts
  // have their own range check even when the season number is known.
  bool confirmsSeason(String title) {
    if (type == SubjectContentType.movie ||
        (episodeSeason ?? 0) < 1 ||
        _parts.isNotEmpty) {
      return false;
    }
    var matched = false;
    for (final alias in title.split(_aliasBoundary)) {
      final season = _season(alias.trim());
      if (season == null) continue;
      if (season != episodeSeason) return false;
      if (_titleScore(_normalizeTitle(alias)) > 0) matched = true;
    }
    return matched;
  }

  bool hasSeasonConflict(String title) {
    final requested = (episodeSeason ?? 0) > 0 ? episodeSeason : namedSeason;
    if (requested == null) return false;
    final candidate = _season(title);
    return candidate != null && candidate != requested;
  }

  late final _split = [
    for (final name in [subject.title, subject.originalTitle])
      ?animeBroadcastPart(name),
  ];
  late final _parts = _split.map((p) => p.part).toSet();

  bool _matchesSplitTitle(String title) {
    final base = _normalizeTitle(title);
    return names.contains(base) ||
        _split.any((p) => _normalizeTitle(p.title) == base);
  }

  // A match on one alias cannot borrow a part suffix from an unrelated one.
  bool hasSplitAliasConflict(String title) {
    if (type != SubjectContentType.anime ||
        _parts.isEmpty ||
        !_aliasBoundary.hasMatch(title)) {
      return false;
    }
    final parts = [
      for (final alias in title.split(_aliasBoundary))
        ?animeBroadcastPart(alias),
    ];
    return parts.isNotEmpty &&
        (parts.any((p) => !_parts.contains(p.part)) ||
            !parts.any((p) => _matchesSplitTitle(p.title)));
  }

  int score(String title, String key) {
    if (type == SubjectContentType.anime) {
      final split = animeBroadcastPart(title);
      if (_parts.length > 1) return 0;
      if (split != null) {
        if (!_parts.contains(split.part)) return 0;
        if (_matchesSplitTitle(split.title)) return 100;
      } else if (_parts.isNotEmpty) {
        if (_season(title) != namedSeason) return 0;
        // Retain a bare series alias for absolute numbering, but let the
        // requested part beat it regardless of endpoint order.
        return _titleScore(key) == 100 ? 80 : 0;
      }
    }
    return _titleScore(key);
  }

  int _titleScore(String key) {
    if (key.isEmpty) return 0;
    if (names.contains(key)) return 100;
    for (final target in names) {
      if (key.contains(target)) {
        if (type == SubjectContentType.movie || _containsTitle(key, target)) {
          return 80;
        }
      } else if (target.contains(key) &&
          key.runes.length > 1 &&
          _containsTitle(target, key)) {
        return 80;
      }
    }
    return 0;
  }

  bool _containsTitle(String text, String wanted) {
    for (var part in text.split(_aliasBoundary)) {
      for (var i = 0; i < 5; i++) {
        if (part == wanted) return true;
        final suffix =
            _seriesVersion.firstMatch(part) ??
            _titleYearSuffix.firstMatch(part) ??
            _seasonSuffix.firstMatch(part) ??
            (type == SubjectContentType.anime
                ? _animeSeason.firstMatch(part)
                : null);
        if (suffix != null && suffix.start > 0) {
          part = part.substring(0, suffix.start);
          continue;
        }
        final alias = _alternateTitle.firstMatch(part);
        if (alias == null) break;
        if (alias[1] == wanted) return true;
        part = part.substring(0, alias.start);
      }
    }
    return false;
  }

  bool matchesFilm(String key, int? year) {
    if (names.contains(key)) return true;
    for (var i = 0; i < 2; i++) {
      final date = _titleYearSuffix.firstMatch(key);
      if (date != null) {
        if (year == null || int.tryParse(date[1]!) != year) return false;
        key = key.substring(0, date.start);
      } else {
        final edition = _movieEditionSuffix.firstMatch(key);
        if (edition == null) return false;
        key = key.substring(0, edition.start);
      }
      if (names.contains(key)) return true;
    }
    return false;
  }
}

final RegExp _titleSeparatorPattern = RegExp(r'[\s·・:：!！?？,，.。_\-—]+');
final RegExp _whitespacePattern = RegExp(r'\s+');
const Map<String, String> _tradToSimpTitleChars = {
  '進': '进',
  '擊': '击',
  '撃': '击',
  '滅': '灭',
  '奧': '奥',
  '無': '无',
  '間': '间',
  '風': '风',
  '龍': '龙',
  '戰': '战',
  '劍': '剑',
  '愛': '爱',
  '國': '国',
  '電': '电',
  '劇': '剧',
  '傳': '传',
  '說': '说',
  '記': '记',
  '錄': '录',
  '語': '语',
  '東': '东',
  '學': '学',
  '園': '园',
  '術': '术',
  '師': '师',
  '異': '异',
  '轉': '转',
  '聖': '圣',
  '靈': '灵',
  '復': '复',
  '聯': '联',
  '銀': '银',
  '護': '护',
  '衛': '卫',
  '隊': '队',
  '時': '时',
  '戀': '恋',
  '與': '与',
  '殺': '杀',
  '紅': '红',
  '藍': '蓝',
  '雙': '双',
  '夢': '梦',
  '終': '终',
  '極': '极',
  '決': '决',
  '勝': '胜',
  '開': '开',
  '關': '关',
  '門': '门',
  '鐵': '铁',
  '變': '变',
  '飛': '飞',
  '長': '长',
  '萬': '万',
  '歸': '归',
  '來': '来',
  '慶': '庆',
  '餘': '余',
  '權': '权',
  '遊': '游',
  '戲': '戏',
  '絕': '绝',
  '屍': '尸',
  '際': '际',
  '盜': '盗',
  '彈': '弹',
  '瘋': '疯',
  '麥': '麦',
  '導': '导',
  '動': '动',
  '網': '网',
  '俠': '侠',
  '義': '义',
  '總': '总',
  '蒼': '苍',
  '華': '华',
  '蓮': '莲',
  '獨': '独',
  '櫻': '樱',
  '話': '话',
  '號': '号',
  '頭': '头',
  '體': '体',
  '會': '会',
  '機': '机',
  '氣': '气',
  '見': '见',
  '觀': '观',
  '視': '视',
  '聽': '听',
  '聲': '声',
  '書': '书',
  '問': '问',
  '題': '题',
  '發': '发',
  '現': '现',
  '經': '经',
  '過': '过',
  '還': '还',
  '這': '这',
  '個': '个',
  '們': '们',
  '為': '为',
  '對': '对',
  '將': '将',
  '島': '岛',
  '雲': '云',
  '霧': '雾',
  '鳥': '鸟',
  '魚': '鱼',
  '馬': '马',
  '貓': '猫',
  '獸': '兽',
  '惡': '恶',
};

final _tradTitlePattern = RegExp(
  '[${RegExp.escape(_tradToSimpTitleChars.keys.join())}]',
);

String _normalizeTitle(String value) => value
    .replaceAllMapped(
      _tradTitlePattern,
      (match) => _tradToSimpTitleChars[match[0]]!,
    )
    .toLowerCase()
    .replaceAll(_titleSeparatorPattern, '')
    .trim();

String _cleanText(String value) {
  // Only spin up the HTML parser when the string actually contains markup or
  // entities; plain titles/channel names just need whitespace collapsing.
  if (!value.contains('<') && !value.contains('&')) {
    return value.replaceAll(_whitespacePattern, ' ').trim();
  }
  final text = html_parser.parseFragment(value).text;
  return text
          ?.replaceAll(_whitespacePattern, ' ')
          .replaceAll('&nbsp;', ' ')
          .trim() ??
      '';
}
