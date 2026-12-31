import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';

/// A preview uses the active account's home rows only. Never represent
/// fuzzy matches, live channels or a different scope as a local hit.
List<AnimeSubject> previewSearchSubjects(
  String keyword,
  AnimeHomeFeed? feed, {
  SubjectContentType? scope,
  CatalogMovieScope movieScope = CatalogMovieScope.all,
}) {
  final query = _fold(keyword);
  if (feed == null || query.isEmpty) return const [];
  final matches = <String, AnimeSubject>{};
  for (final subject in [
    feed.hero,
    ...feed.recommended,
    ...feed.recent,
    ...feed.index,
    ...feed.seriesHighlights,
    ...feed.movieHighlights,
  ]) {
    if (subject.title.trim().isEmpty ||
        subject.source.startsWith('m3u-channel:')) {
      continue;
    }
    if (!_fold(subject.title).startsWith(query) &&
        !_fold(subject.originalTitle).startsWith(query)) {
      continue;
    }
    if (scope != null && !subjectMatchesContentType(subject, scope)) continue;
    matches.putIfAbsent(subject.identityKey, () => subject);
  }
  return rankSearchSubjects(
    keyword,
    matches.values,
    movieScope: movieScope,
  ).take(6).toList(growable: false);
}

/// Orders search results by how precisely they match the query and optionally
/// restricts them to one content type. Exact title hits come first, then
/// prefix hits, substring hits (earlier is better), and finally loose
/// in-order character matches; everything else keeps the provider order at
/// the bottom. Sorting is stable so equally-scored rows never shuffle.
List<AnimeSubject> rankSearchSubjects(
  String keyword,
  Iterable<AnimeSubject> subjects, {
  SubjectContentType? scope,
  CatalogMovieScope movieScope = CatalogMovieScope.all,
}) {
  final query = _fold(keyword);
  final filtered = subjects.where(
    (subject) =>
        (scope == null || subjectContentTypeOf(subject) == scope) &&
        movieScope.accepts(subject),
  );
  if (query.isEmpty) return List.unmodifiable(filtered);

  // Score once per row rather than folding both titles at every comparison.
  final runes = query.runes.toList(growable: false);
  final variants = _titleVariants(query);
  final indexed = [
    for (final (index, subject) in filtered.indexed)
      (index, subject, _score(query, runes, variants, subject)),
  ];
  // A pair of scattered Han characters is weak evidence when there is
  // no title, alias or prefix. Keep provider order among these loose hits.
  final weakPair =
      _hanPair.hasMatch(query) && !indexed.any((row) => row.$3 >= 700);
  indexed.sort((left, right) {
    if (weakPair && left.$3 <= 180 && right.$3 <= 180) {
      return left.$1.compareTo(right.$1);
    }
    final score = right.$3.compareTo(left.$3);
    return score == 0 ? left.$1.compareTo(right.$1) : score;
  });
  return List.unmodifiable(indexed.map((item) => item.$2));
}

int searchMatchScore(String keyword, AnimeSubject subject) {
  final query = _fold(keyword);
  return _score(
    query,
    query.runes.toList(growable: false),
    _titleVariants(query),
    subject,
  );
}

// These are search hints only. Keep IDs, explicit names, seasons and
// interior punctuation intact, and never persist an inferred alias.
Set<String> _titleVariants(String query) {
  final names = {'$query!', '$query?'};
  final match = _numberedLabel.firstMatch(query);
  if (match != null) {
    const han = '零一二三四五六七八九';
    final digit = match[0]!;
    final value = int.tryParse(digit);
    final other = value == null ? han.indexOf(digit).toString() : han[value];
    names.add(query.replaceRange(match.start, match.end, other));
  }
  return names;
}

final _hanPair = RegExp(r'^[一-鿿]{2}$');
final _numberedLabel = RegExp(r'(?:^|(?<=第))[0-9零一二三四五六七八九](?=[号號部季卷章集期话話])');

int _score(
  String query,
  List<int> runes,
  Set<String> variants,
  AnimeSubject subject,
) {
  if (query.isEmpty) return 0;
  final title = _fold(subject.title);
  if (title == query) return 1000;
  final original = _fold(subject.originalTitle);
  if (original == query) return 950;
  for (final alias in subject.searchAliases) {
    if (alias != subject.title &&
        alias != subject.originalTitle &&
        _fold(alias) == query) {
      return 900;
    }
  }
  if (variants.contains(title)) return 880;
  if (variants.contains(original)) return 870;
  if (title.startsWith(query)) return 850;
  if (original.startsWith(query)) return 700;

  final titleAt = title.indexOf(query);
  if (titleAt >= 0) return 600 - titleAt.clamp(0, 80);
  final originalAt = original.indexOf(query);
  if (originalAt >= 0) return 450 - originalAt.clamp(0, 80);

  if (_containsInOrder(title, runes)) return 180;
  if (_containsInOrder(original, runes)) return 150;
  return 0;
}

/// Case folding plus full-width to half-width so "ＦＡＴＥ" matches "fate"
/// and spacing differences never break a hit.
String _fold(String value) =>
    value.trim().replaceAllMapped(_widthOrSpace, (match) {
      final code = match.input.codeUnitAt(match.start);
      return code < 0xFF01 ? '' : String.fromCharCode(code - 0xFEE0);
    }).toLowerCase();

final _widthOrSpace = RegExp(r'[ \t\u3000\uFF01-\uFF5E]');

bool _containsInOrder(String haystack, List<int> targets) {
  var index = 0;
  for (final rune in haystack.runes) {
    if (rune == targets[index]) {
      index += 1;
      if (index == targets.length) return true;
    }
  }
  return false;
}
