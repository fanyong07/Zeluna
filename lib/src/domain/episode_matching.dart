import 'anime_models.dart';
import 'subject_content_type.dart';

// Only an episode label (not a URL, resolution or arbitrary substring) can
// identify an entry in an unordered list. Explicit numbers outrank position.
const _digits = ['一壹', '二两兩贰貳', '三叁參', '四肆', '五伍', '六陆陸', '七柒', '八捌', '九玖'];
final _chapterDigits = '0-9零〇${_digits.join()}十百千万萬拾佰仟廿卅卌点點';
const _special =
    r'(?:番外|特典|特[别別]篇|(?:^|[^a-z])(?:sp|ova|oad|special)(?![a-z]))';
const _markedEpisode =
    '(?:(?:^|[^a-z])(?:episode|ep|e)|$_special(?:\\s*第)?)'
    r'\s*(?:[-:：]\s*)?';
final _episodeLabel = RegExp(
  '第([$_chapterDigits\\s]+)[集话話回期]|$_markedEpisode'
  r'(\d+)(?![\da-z])|^(?:备用\s*|第\s*)?(\d+)(?:\s*[集话話回期])?$'
  r'|^[\[【〔［（(]\s*(\d{1,3})\s*[\]】〕］）)]|^(?<heading>\d{1,3})(?=\s+\S)',
  caseSensitive: false,
);
final _invalidChapter = RegExp(
  r'^\d+\s*[.．、,，~～至到-]\s*\d+(?:$|\s*[集话話回期])|'
  '(?:第\\s*|$_markedEpisode)[$_chapterDigits]+'
  r'\s*[.．点點、,，~～至到-]\s*(?:第|ep?|s\d+e)?'
  '[$_chapterDigits]',
  caseSensitive: false,
);
final _promoLabel = RegExp(
  r'预告|預告|花絮|(?:^|[^a-z])(?:pv|trailer)(?![a-z])',
  caseSensitive: false,
);
final _specialLabel = RegExp(_special, caseSensitive: false);
final _collectionLabel = RegExp('全集|合集|合辑|合輯');
final _seasonAsciiLabel = RegExp(
  r'(?:^|[^a-z])(?:season\s*0*(\d+)|s0*(\d+)(?=\s*e\s*(?:[-:：]\s*)?\d|\b))',
  caseSensitive: false,
);
const _seasonOrdinal = r'([0-9一二三四五六七八九十两兩]+)';
final _seasonChineseLabel = RegExp(r'第\s*' + _seasonOrdinal + r'\s*季');
// 第2期 in a programme's episode list means episode two. Only an anime
// catalogue title can use this Japanese suffix as a season identifier.
final _animeTermSuffix = RegExp(
  r'(?:第\s*' + _seasonOrdinal + r'\s*期|シーズン\s*' + _seasonOrdinal + r')\s*$',
);
final _animePart = RegExp(
  r'(?:第\s*' +
      _seasonOrdinal +
      r'\s*(?:部\s*分|クール)|(?:^|[^a-z])((?:part|cour)\s*(\d+)))\s*$',
  caseSensitive: false,
);

/// Split broadcasts may restart episode numbers without starting a season.
({String title, int part})? animeBroadcastPart(String text) {
  final title = normalizeOrdinalDigits(text.trim());
  final m = _animePart.firstMatch(title);
  if (m == null) return null;
  final n = _ordinal(m[1] ?? m[3]!);
  if (n == null) return null;
  final start = m[2] == null ? m.start : m.end - m[2]!.length;
  if (start == 0) return null;
  return (title: title.substring(0, start).trim(), part: n);
}

final _wideDigit = RegExp('[０-９]');
String normalizeOrdinalDigits(String text) => text.replaceAllMapped(
  _wideDigit,
  (match) => String.fromCharCode(text.codeUnitAt(match.start) - 0xfee0),
);

bool isMainEpisode(AnimeEpisode episode) =>
    episode.number > 0 && isMainEpisodeLabel(episode.title);

bool isMainEpisodeLabel(String label) =>
    !_promoLabel.hasMatch(label) &&
    !_specialLabel.hasMatch(label) &&
    !_collectionLabel.hasMatch(label);

/// Detail and background discovery must agree on the catalogue row to open.
/// A history gap is actionable by the viewer, never an implicit restart.
AnimeEpisode? episodeToStart(
  List<AnimeEpisode> episodes, [
  LibraryEntry? history,
]) {
  if (history != null && history.episode != null) {
    AnimeEpisode? match;
    for (final candidate in episodes) {
      if (!history.matchesEpisode(candidate)) continue;
      if (match != null) return null;
      match = candidate;
    }
    return match;
  }
  AnimeEpisode? first;
  for (final item in episodes) {
    if (!isMainEpisode(item)) continue;
    final season = item.seasonNumber ?? 0;
    if (first == null ||
        season < (first.seasonNumber ?? 0) ||
        (season == (first.seasonNumber ?? 0) &&
            item.displayNumber < first.displayNumber)) {
      first = item;
    }
  }
  return first ?? episodes.firstOrNull;
}

/// One immutable navigation index per player. Null entries denote ambiguity.
/// Do not reorder the UI list or renumber history and subtitle identities.
final class EpisodeSequence {
  EpisodeSequence(List<AnimeEpisode> episodes) {
    for (final item in episodes) {
      if (!isMainEpisode(item)) continue;
      final key = (item.seasonNumber, item.displayNumber);
      _local[key] = _local.containsKey(key) ? null : item;
      if (item.seasonNumber != null) {
        _absolute[item.number] = _absolute.containsKey(item.number)
            ? null
            : item;
      }
    }
  }

  final _local = <(int?, int), AnimeEpisode?>{};
  final _absolute = <int, AnimeEpisode?>{};

  AnimeEpisode? _current, _previous, _next;

  // Playback ticks, controls and warmup repeatedly ask about the same row.
  // Recompute once per change, even when the next or previous row is absent.
  void _select(AnimeEpisode current) {
    if (identical(current, _current)) return;
    _current = current;
    _previous = _neighbor(current, -1);
    _next = _neighbor(current, 1);
  }

  AnimeEpisode? next(AnimeEpisode current) {
    _select(current);
    return _next;
  }

  AnimeEpisode? previous(AnimeEpisode current) {
    _select(current);
    return _previous;
  }

  AnimeEpisode? _neighbor(AnimeEpisode current, int step) {
    final season = current.seasonNumber;
    final n = current.displayNumber;
    final here = _local[(season, n)];
    if (here == null ||
        here.id != current.id ||
        here.subjectId != current.subjectId ||
        here.number != current.number) {
      return null;
    }
    final key = (season, n + step);
    if (_local.containsKey(key)) {
      final adjacent = _local[key];
      return adjacent?.subjectId == current.subjectId ? adjacent : null;
    }
    // Cross seasons only with a unique absolute successor and a local reset.
    if (season == null || _absolute[current.number] != here) return null;
    final other = _absolute[current.number + step];
    if (other == null ||
        other.subjectId != current.subjectId ||
        other.seasonNumber != season + step ||
        _local[(other.seasonNumber, other.displayNumber)] != other ||
        (step > 0 ? other : here).seasonEpisodeNumber != 1 ||
        _local.containsKey((other.seasonNumber, other.displayNumber - step))) {
      return null;
    }
    return other;
  }
}

/// A part can publish 1..13 or 13..25 for the same thirteen episodes.
/// Only scope a local index to a catalogue that named this part.
typedef BroadcastNumbering = ({int length, bool named});

BroadcastNumbering? broadcastNumbering(AnimeSubject subject, String candidate) {
  final wanted =
      animeBroadcastPart(subject.title) ??
      animeBroadcastPart(subject.originalTitle);
  if (wanted == null) return null;
  return (
    length: subject.totalEpisodes,
    named: animeBroadcastPart(candidate)?.part == wanted.part,
  );
}

int? _broadcastSlot(
  BroadcastNumbering part,
  AnimeEpisode episode,
  Set<int> slots,
) {
  final absolute = episode.number;
  final local = episode.displayNumber;
  if (!part.named) return absolute;
  final first = absolute - local + 1;
  final length = part.length;
  if (slots.isEmpty || local < 1 || local > length) return null;
  // A partial list can still disambiguate the two ranges. Every chapter
  // must fit one system and at least one must rule out the other.
  final relative = slots.every((n) => n >= 1 && n <= length);
  final global = slots.every((n) => n >= first && n < first + length);
  if (relative == global ||
      (slots.length < length &&
          slots.contains(local) &&
          slots.contains(absolute))) {
    return null;
  }
  return relative ? local : absolute;
}

List<T> matchingEpisodes<T>(
  List<T> items,
  AnimeEpisode episode,
  String Function(T) label, {
  int? Function(String)? ruleNumber,
  BroadcastNumbering? broadcast,
  bool ordered = true,
  bool movie = false,
  bool localNumbering = false,
}) {
  if (items.isEmpty ||
      episode.number < 1 ||
      _promoLabel.hasMatch(episode.title)) {
    return [];
  }
  final special = _specialLabel.hasMatch(episode.title);
  final local = episode.displayNumber;
  final absolute = localNumbering ? local : episode.number;
  final hasSeason = (episode.seasonNumber ?? 0) > 0;
  final targetSeason = hasSeason
      ? episode.seasonNumber
      : seasonNumberInLabel(episode.title);
  // A label for a different episode cannot supply a missing season.
  final titleNumber = !hasSeason && targetSeason != null
      ? episodeLabelNumber(normalizeOrdinalDigits(episode.title))
      : null;
  final disputed = titleNumber != null && titleNumber != local;
  final split = broadcast != null && !special && absolute > local;
  final slots = split ? <int>{} : null;
  final exact = <T>[], global = <T>[], relative = <T>[];
  var positional = ordered && items.length > 1;
  var hasAbsoluteRange = false;
  var hasBareTitle = false;
  int? named;
  for (final item in items) {
    final title = normalizeOrdinalDigits(label(item).trim());
    final season = _seasonNumber(title);
    if (season != null) {
      if (targetSeason == null && named != null && named != season) return [];
      named = season;
    } else {
      hasBareTitle = true;
    }
    if (season != null &&
            targetSeason != null &&
            (disputed || season != targetSeason) ||
        _promoLabel.hasMatch(title) ||
        _collectionLabel.hasMatch(title) ||
        _specialLabel.hasMatch(title) != special) {
      positional = false;
      continue;
    }
    final slot =
        episodeLabelNumber(title, movie: movie) ?? ruleNumber?.call(title);
    if (movie && items.length == 1 && absolute == 1 && slot == null) {
      return [item];
    }
    if (slot == null) continue;
    positional = false;
    // A film's synthetic slot one cannot identify S02E01.
    if (slot < 1 || (movie && targetSeason == null && (season ?? 0) > 1)) {
      continue;
    }
    slots?.add(slot);
    // E27 with local number 2 implies an offset of 25. A bare E26 is
    // already in that absolute range, even if E27 is still missing.
    if (season == null && slot > absolute - local) hasAbsoluteRange = true;
    // S02E39 can never be a global alias for S02E01. A named part
    // may restart its numbering within one season.
    if (!split && season != null && targetSeason != null) {
      if (slot == local) exact.add(item);
    } else if (slot == absolute) {
      if (season == null || split || absolute == local) global.add(item);
    } else if (slot == local) {
      relative.add(item);
    }
  }
  if (slots != null) {
    final slot = _broadcastSlot(broadcast!, episode, slots);
    if (slot == null) return [];
    return slot == absolute ? global : relative;
  }
  if (exact.isNotEmpty) return exact;
  if (!positional) {
    if (global.isNotEmpty) return global;
    // Bare numbers in a multi-season list are absolute. A source scoped
    // to this season declares localNumbering above. Legacy split catalogues
    // without a season may supply local slots, but cannot fill a known gap.
    return targetSeason == null && !hasAbsoluteRange ? relative : [];
  }

  // One season label cannot renumber unrelated, unscoped rows.
  final scoped = targetSeason != null && named != null;
  if (scoped && hasBareTitle && local != absolute) return [];
  final target = scoped ? local : absolute;
  if (target < 1 || target > items.length) return [];
  final selected = items[target - 1];
  // An exact title elsewhere contradicts an inferred slot. Do not redirect
  // to that row either; two episodes can legitimately share a title.
  final wanted = episode.title.trim();
  if (wanted.isNotEmpty &&
      label(selected).trim() != wanted &&
      items.any((item) => label(item).trim() == wanted)) {
    return [];
  }
  return [selected];
}

// Zero is explicit evidence against positional fallback. Unknown text
// returns null, and only a completely unnumbered list can use position.
int? episodeLabelNumber(String title, {bool movie = false}) {
  int? slot;
  for (final match in _episodeLabel.allMatches(title)) {
    if (movie && match.namedGroup('heading') != null) continue; // 12 Angry Men
    final value = match[1] ?? match[2] ?? match[3] ?? match[4] ?? match[5]!;
    final n = _ordinal(value);
    if (n == null || slot != null && slot != n) return 0;
    if (match.start == 0 && match.end == title.length) return n;
    slot = n;
  }
  return _invalidChapter.hasMatch(title) ? 0 : slot;
}

final _ideograph = '[${_digits.join()}]';
final _ordinalWord = RegExp(
  '^(?:($_ideograph)[千仟])?(?:($_ideograph)[百佰])?([零〇])?'
  '(?:($_ideograph?)[十拾])?($_ideograph)?\$',
);
final _space = RegExp(r'\s+');

int? _ordinal(String text) {
  final number = int.tryParse(text);
  if (number != null) return number > 0 ? number : null;
  final word = _ordinalWord.firstMatch(text.replaceAll(_space, ''));
  if (word == null) return null;
  int digit(int group) {
    final value = word[group];
    if (value == null) return 0;
    if (value.isEmpty) return 1; // 十 starts with an implicit 一.
    return _digits.indexWhere((forms) => forms.contains(value)) + 1;
  }

  final high = digit(1) * 1000 + digit(2) * 100;
  final low = digit(4) * 10 + digit(5);
  final zero = word[3] != null;
  if (low == 0) return high > 0 && !zero ? high : null;
  // 一百零二 is exact. 一百二 could mean 102 or 120.
  if (high > 0 && zero != (high % 1000 == 0 || low < 10)) return null;
  return high + low;
}

/// A split broadcast, a bare name and contradictory translations cannot
/// establish a season. The caller decides whether movies are in scope.
int? catalogSeason(AnimeSubject subject, SubjectContentType type) {
  if (type == SubjectContentType.movie) return null;
  int? season(String value) =>
      seasonNumberInLabel(value, animeTitle: type == SubjectContentType.anime);
  final title = season(subject.title);
  final original = season(subject.originalTitle);
  return title != null && original != null && title != original
      ? null
      : title ?? original;
}

/// A chapter label is usable only when it identifies the same local slot.
int? chapterSeason(AnimeEpisode episode) {
  if ((episode.seasonNumber ?? 0) > 0) return episode.seasonNumber;
  final title = normalizeOrdinalDigits(episode.title);
  final named = _seasonNumber(title);
  return named != null && episodeLabelNumber(title) == episode.displayNumber
      ? named
      : null;
}

int? playbackEpisodeSeason(
  AnimeSubject subject,
  AnimeEpisode episode, {
  SubjectContentType? type,
}) {
  final category = type ?? subjectContentTypeOf(subject);
  if (category == SubjectContentType.movie) return null;
  return chapterSeason(episode) ?? catalogSeason(subject, category);
}

AnimeEpisode playbackChapterTarget(AnimeSubject subject, AnimeEpisode episode) {
  if ((episode.seasonNumber ?? 0) > 0) return episode;
  final season = playbackEpisodeSeason(subject, episode);
  return season == null ? episode : episode.withSeasonMetadata(season: season);
}

/// Explicit season labels can occur in a catalogue title or an episode label.
int? seasonNumberInLabel(String title, {bool animeTitle = false}) =>
    _seasonNumber(normalizeOrdinalDigits(title), animeTitle: animeTitle);

final _shortGroupSeason = RegExp(
  r'(?:^|[/／|｜、,，\[【(（])\s*s\d',
  caseSensitive: false,
);

/// Null denotes an ordinary provider name. Zero denotes conflicting seasons.
/// An S-number following a provider (备用S2, VIP S1) is a line identifier.
int? playbackGroupSeason(String label) {
  final name = normalizeOrdinalDigits(label);
  final seasons = <int>{
    for (final match in _seasonChineseLabel.allMatches(name))
      _ordinal(match[1]!) ?? 0,
  };
  for (final match in _seasonAsciiLabel.allMatches(name)) {
    if (match[2] != null &&
        seasons.isEmpty &&
        !_shortGroupSeason.hasMatch(name)) {
      continue;
    }
    seasons.add(_ordinal(match[1] ?? match[2]!) ?? 0);
  }
  return seasons.length > 1 ? 0 : seasons.firstOrNull;
}

int? _seasonNumber(String title, {bool animeTitle = false}) {
  final ascii = _seasonAsciiLabel.firstMatch(title);
  if (ascii != null) {
    final parsed = int.tryParse(ascii[1] ?? ascii[2] ?? '');
    if (parsed != null && parsed > 0) return parsed;
  }
  final chinese = _seasonChineseLabel.firstMatch(title);
  if (chinese != null) {
    return _ordinal(chinese[1] ?? '');
  }
  if (animeTitle) {
    final term = _animeTermSuffix.firstMatch(title);
    if (term != null) return _ordinal(term[1] ?? term[2]!);
  }
  return null;
}
