import 'dart:convert';

import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/canonical_work_key.dart';
import 'catalog_query.dart';

typedef FilmPageLoader =
    Future<CatalogPageResult> Function(CatalogQuery, String?);

/// Keep provider cursors separate. A null slot on a continuation means that
/// provider is exhausted. Never restart it when the other one advances.
Future<CatalogPageResult> queryAnimatedFilms(
  CatalogQuery query, {
  required FilmPageLoader films,
  required FilmPageLoader bangumi,
  String? cursor,
}) async {
  assert(query.movieScope == CatalogMovieScope.animation);
  String? movieCursor;
  String? animeCursor;
  if (cursor != null) {
    final decoded = jsonDecode(cursor);
    if (decoded is! List ||
        decoded.length != 2 ||
        decoded.any((c) => c != null && (c is! String || c.isEmpty))) {
      throw const FormatException('Invalid film cursor');
    }
    movieCursor = decoded.first as String?;
    animeCursor = decoded.last as String?;
  }

  // TMDB keyword IDs and Bangumi community tags are different indexes. Never
  // broaden a selected keyword or country by dropping it on the second query.
  const countryTags = {
    '全部': '全部',
    '中国大陆': '中国',
    '中国香港': '香港',
    '中国台湾': '台湾',
    '日本': '日本',
    '韩国': '韩国',
    '美国': '美国',
    '英国': '英国',
    '法国': '法国',
    '加拿大': '加拿大',
    '德国': '德国',
    '意大利': '意大利',
    '西班牙': '西班牙',
  };
  final region = countryTags[query.region];
  final includeAnime =
      region != null &&
      query.tags.isEmpty &&
      (cursor == null || animeCursor != null);
  final includeFilms = cursor == null || movieCursor != null;
  if (!includeAnime && !includeFilms) {
    throw const FormatException('Exhausted film cursor');
  }

  const empty = CatalogPageResult(subjects: []);
  Object? failure;
  Future<CatalogPageResult> load(
    FilmPageLoader loader,
    CatalogQuery q,
    String? c,
  ) async {
    try {
      return await loader(q, c);
    } on Exception catch (error) {
      failure ??= error;
    } on StateError catch (error) {
      failure ??= error;
    }
    return empty;
  }

  final (movie, anime) = await (
    includeFilms ? load(films, query, movieCursor) : Future.value(empty),
    includeAnime
        ? load(
            bangumi,
            CatalogQuery(
              contentType: SubjectContentType.movie,
              movieScope: CatalogMovieScope.animation,
              sort: query.sort,
              genre: query.genre,
              tags: const ['剧场版'],
              region: region,
              language: query.language,
              year: query.year,
              quarter: query.quarter,
            ),
            animeCursor,
          )
        : Future.value(empty),
  ).wait;
  final rows = <AnimeSubject>[
    for (
      var i = 0;
      i < movie.subjects.length || i < anime.subjects.length;
      i++
    ) ...[
      if (i < movie.subjects.length) movie.subjects[i],
      if (i < anime.subjects.length) anime.subjects[i],
    ],
  ]..removeWhere((s) => !query.matchesType(s));
  if (rows.isEmpty && !movie.hasMore && !anime.hasMore && failure != null) {
    throw failure!;
  }
  if (query.sort == CatalogSortMode.latest) {
    rows.sort((a, b) => (b.date ?? '').compareTo(a.date ?? ''));
  } else if (query.sort == CatalogSortMode.topRated) {
    rows.sort((a, b) => (b.ratingScore ?? 0).compareTo(a.ratingScore ?? 0));
  }
  return CatalogPageResult(
    subjects: rows,
    nextCursor: movie.hasMore || anime.hasMore
        ? jsonEncode([movie.nextCursor, anime.nextCursor])
        : null,
  );
}

/// Only merge matching original titles and release years across providers.
/// Prefer a returned edition the account already uses, in the original slot.
/// No title-based reassignment of a library record or episode takes place.
List<AnimeSubject> distinctAnimatedFilms(
  Iterable<AnimeSubject> subjects,
  Set<String> savedIds,
) {
  final result = <AnimeSubject>[];
  final slots = <String, int>{};
  for (final subject in subjects) {
    if (subject.originalTitle.trim().isNotEmpty &&
        int.tryParse(subject.year) != null) {
      final slot = slots.putIfAbsent(
        canonicalWorkKey(subject),
        () => result.length,
      );
      if (slot < result.length) {
        final first = result[slot];
        if (first.source.split(':').first != subject.source.split(':').first) {
          if (savedIds.contains(subject.identityKey) &&
              !savedIds.contains(first.identityKey)) {
            result[slot] = subject;
          }
          continue;
        }
      }
    }
    result.add(subject);
  }
  return result;
}
