import '../domain/anime_models.dart';
import '../domain/content_classification.dart';
import '../domain/subject_content_type.dart';
import '../recommendations/canonical_work_key.dart';

/// A restricted detail is a final decision, not a network error. In particular
/// it must never fall back to synthetic episodes or an offline playback route.
final class RestrictedContentException implements Exception {
  const RestrictedContentException();
}

/// One per signed-in account (or guest). Keep user records intact and project
/// only the visible rows into the UI, recommendation pool and playback jobs.
final class ContentVisibility {
  ContentVisibility({this.showRestricted = false});

  final bool showRestricted;
  final _restrictedIds = <String>{};
  final _restrictedTitles = <String>{};
  int _revision = 0;
  int get revision => _revision;
  int get knownCount => _restrictedIds.length;

  ContentVisibility withMode(bool enabled) =>
      ContentVisibility(showRestricted: enabled)
        .._restrictedIds.addAll(_restrictedIds)
        .._restrictedTitles.addAll(_restrictedTitles)
        .._revision = _revision;

  void restrictDetail(AnimeSubject card) {
    remember(card);
    _revision++;
  }

  // Serializing a placeholder may assign it a shared key such as bangumi:0.
  static bool _hasId(AnimeSubject subject) => subject.id != 0;

  static bool _hasOriginalAndYear(AnimeSubject row) =>
      row.originalTitle.trim().isNotEmpty &&
      (int.tryParse(row.year) ?? 0) >= 1800;

  static bool _compatibleEditions(AnimeSubject first, AnimeSubject second) {
    if (first.source.split(':').first == second.source.split(':').first) {
      return false;
    }
    // A simultaneous live-action adaptation can share both title and year.
    // Keep an unknown format distinct from an explicit live-action label.
    bool? animation(AnimeSubject s) =>
        s.animation ?? (usesAnimationSources(s) ? true : null);
    final a = animation(first);
    final b = animation(second);
    return a == null || b == null || a == b;
  }

  bool _known(AnimeSubject row) =>
      _restrictedIds.isNotEmpty &&
      _hasId(row) &&
      _restrictedIds.contains(row.identityKey);

  bool allows(AnimeSubject subject) =>
      showRestricted || (!subject.isRestricted && !_known(subject));

  bool allowsTerm(String term) =>
      showRestricted ||
      (!ContentClassification.searchTerm(term) &&
          !_restrictedTitles.contains(term.trim().toLowerCase()));

  bool allowsFacet(String label) =>
      showRestricted ||
      (!ContentClassification.restrictedFacet(label) && allowsTerm(label));

  // Inspect a batch before displaying any row. A saved hero or favorite can
  // be a sparse copy of a later, fully tagged record with the same stable ID.
  void rememberRestricted(Iterable<AnimeSubject> subjects) {
    for (final subject in subjects) {
      if (subject.isRestricted) remember(subject);
    }
  }

  void remember(AnimeSubject subject) {
    if (_hasId(subject)) _restrictedIds.add(subject.identityKey);
    for (final title in [
      subject.title,
      subject.originalTitle,
      ...subject.searchAliases,
    ]) {
      if (title.trim().length > 1) {
        _restrictedTitles.add(title.trim().toLowerCase());
      }
    }
    while (_restrictedTitles.length > 4096) {
      _restrictedTitles.remove(_restrictedTitles.first);
    }
  }

  List<AnimeSubject> searchResults(List<AnimeSubject> rows) {
    // Search can return a fully tagged version and a sparse second provider
    // in either order. Compare the original title, release year and format,
    // not a bare numeric ID or a substring of a translated title.
    final editions = <String, List<AnimeSubject>>{};
    for (final row in rows) {
      if (!row.isRestricted && !_known(row)) continue;
      remember(row);
      if (!_hasOriginalAndYear(row)) continue;
      (editions[canonicalWorkKey(row)] ??= []).add(row);
    }
    final result = <AnimeSubject>[];
    for (var row in rows) {
      if (editions.isNotEmpty &&
          !row.isRestricted &&
          _hasOriginalAndYear(row)) {
        final matches = editions[canonicalWorkKey(row)];
        if (matches != null &&
            matches.any((s) => _compatibleEditions(s, row))) {
          remember(row);
          row = row.copyWith(restrictedContent: true);
        }
      }
      if (showRestricted && !row.isRestricted && _known(row)) {
        row = row.copyWith(restrictedContent: true);
      }
      if (allows(row)) result.add(row);
    }
    return List.unmodifiable(result);
  }

  AnimeDetailBundle detail(AnimeDetailBundle bundle) {
    if (bundle.subject.isRestricted) remember(bundle.subject);
    rememberRestricted(bundle.recommendations.map((r) => r.subject));
    if (showRestricted) return bundle;
    if (!allows(bundle.subject)) throw const RestrictedContentException();
    final related = bundle.recommendations
        .where((r) => allows(r.subject))
        .toList();
    final links = bundle.watchLinks
        .where(
          (link) =>
              !ContentClassification.title(link.title) &&
              !ContentClassification.label(link.provider),
        )
        .toList();
    if (related.length == bundle.recommendations.length &&
        links.length == bundle.watchLinks.length) {
      return bundle;
    }
    return AnimeDetailBundle(
      subject: bundle.subject,
      episodes: bundle.episodes,
      characters: bundle.characters,
      staff: bundle.staff,
      recommendations: List.unmodifiable(related),
      watchLinks: List.unmodifiable(links),
    );
  }

  AnimeHomeFeed home(AnimeHomeFeed feed, {required AnimeSubject fallback}) {
    rememberRestricted([
      feed.hero,
      ...feed.index,
      ...feed.recent,
      ...feed.recommended,
      ...feed.seriesHighlights,
      ...feed.movieHighlights,
      ...?feed.pinnedPicks,
    ]);
    if (showRestricted) return feed;
    final excluded = <String>{};
    bool visible(AnimeSubject row) {
      if (allows(row)) return true;
      remember(row);
      if (row.coverUrl != null) excluded.add(row.coverUrl!);
      return false;
    }

    final keepHero = visible(feed.hero);
    final recent = feed.recent.where(visible).toList();
    final index = feed.index.where(visible).toList();
    final picks = feed.recommended.where(visible).toList();
    final series = feed.seriesHighlights.where(visible).toList();
    final movies = feed.movieHighlights.where(visible).toList();
    final pinned = feed.pinnedPicks?.where(visible).toList();
    final categories = feed.categories
        .where((c) => allowsFacet(c.name) && !excluded.contains(c.imageUrl))
        .toList();
    final tags = feed.tags
        .where((t) => allowsFacet(t.name) && !excluded.contains(t.imageUrl))
        .toList();
    if (keepHero &&
        recent.length == feed.recent.length &&
        index.length == feed.index.length &&
        picks.length == feed.recommended.length &&
        pinned?.length == feed.pinnedPicks?.length &&
        series.length == feed.seriesHighlights.length &&
        movies.length == feed.movieHighlights.length &&
        categories.length == feed.categories.length &&
        tags.length == feed.tags.length) {
      return feed;
    }
    final hero = keepHero
        ? feed.hero
        : picks.firstOrNull ??
              index.firstOrNull ??
              recent.firstOrNull ??
              series.firstOrNull ??
              movies.firstOrNull ??
              (allows(fallback)
                  ? fallback
                  : AnimeSubject.fromJson({
                      'source': 'unavailable',
                      'title': '暂无可显示内容',
                    }));
    return AnimeHomeFeed(
      hero: hero,
      recent: recent,
      recommended: keepHero ? picks : picks.where((p) => p != hero).toList(),
      index: index,
      categories: categories,
      tags: tags,
      seriesHighlights: series,
      movieHighlights: movies,
      pinnedPicks: pinned,
      hiddenBannerSubjectKeys: feed.hiddenBannerSubjectKeys,
    );
  }
}
