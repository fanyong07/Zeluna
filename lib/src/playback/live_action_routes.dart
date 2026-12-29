import '../core/identity/stable_identity.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';

/// Film catalogues include animated films. Only the work's own metadata
/// determines whether the managed series and movie policy applies.
bool usesLiveActionRoutes(AnimeSubject subject) =>
    subjectContentTypeOf(subject) != SubjectContentType.anime &&
    !usesAnimationSources(subject);

bool hasFinishedSeriesCount(AnimeSubject subject) =>
    subject.totalEpisodes > 1 &&
    const {
      'ended',
      '已完结',
      '完结',
      '已结束',
    }.contains(subject.status.trim().toLowerCase());

({int catalog, int release})? seriesEpisodeCounts(
  AnimeSubject subject,
  Object? release,
) {
  if (release is! int ||
      release < 2 ||
      release > 1500 ||
      !hasFinishedSeriesCount(subject) ||
      subjectContentTypeOf(subject) != SubjectContentType.series ||
      usesAnimationSources(subject)) {
    return null;
  }
  return (catalog: subject.totalEpisodes, release: release);
}

/// Older playback responses can omit the size of an episode group. Keep a
/// reviewed conflicting cut available for manual selection. A matching URL
/// alone does not establish that a feed is still serving that cut.
final class ReviewedSeriesCut {
  ReviewedSeriesCut({
    required this.catalogKey,
    required int season,
    required int number,
    required this.requests,
  }) : episodeId = stableInt63(
         stableEpisodeKey(
           subjectKey: catalogKey,
           normalizedNumber: 'season:$season:episode:$number',
         ),
       );

  final String catalogKey;
  final int episodeId;
  final Map<String, ({int playlistMs, int decodedMs})> requests;

  bool matches(PlaybackLine line, String key, {double? measuredSeconds}) {
    if (key != catalogKey ||
        episodeId != line.episodeId ||
        !line.managedLiveAction ||
        line.animeMirror ||
        line.isLive ||
        !(line.clientVerified || line.serverVerified)) {
      return false;
    }
    final url = line.url;
    if (url == null || !url.startsWith('https://')) return false;
    final sample = requests[stableDigest(url)];
    if (sample == null) return false;
    bool near(double? seconds, int ms) =>
        seconds != null &&
        seconds.isFinite &&
        (seconds * 1000 - ms).abs() <= .5;
    return near(line.vodSeconds, sample.playlistMs) ||
        near(measuredSeconds, sample.decodedMs);
  }
}

// SHA-256 of the entire public request URL, paired with the playlist and
// Android decoder lengths. A re-cut or a changed URL needs fresh review.
final _reviewedCuts = <(String, int), ReviewedSeriesCut>{
  for (final cut in [
    ReviewedSeriesCut(
      catalogKey: 'tmdb:tv:89604',
      season: 1,
      number: 6,
      requests: const {
        '0c7438aadf652ff06b2d59afcfc1d1d74dd20952a2f365dc779aa4c28eb81089': (
          playlistMs: 3888082,
          decodedMs: 3819815,
        ),
        '3ff4e0303022c69f3bbeb3f090af2c147157282fafda380b83021460cf21bddf': (
          playlistMs: 3823113,
          decodedMs: 3823113,
        ),
        'a30e4bf0df18b9922943300515abc0072f571d6ab111c48baac5d3d18313ea0a': (
          playlistMs: 3880421,
          decodedMs: 3824820,
        ),
        'f9190199c47e76ad71d1a67b0c610e23373b32f4e2075e26825f3174740a8eb1': (
          playlistMs: 3832139,
          decodedMs: 3775505,
        ),
      },
    ),
    ReviewedSeriesCut(
      catalogKey: 'tmdb:tv:304184',
      season: 1,
      number: 8,
      requests: const {
        'ba247d02b468d2d2ce2a7c09daf4c48aba6efaf668b9516f20e9cf3765beafa4': (
          playlistMs: 2827080,
          decodedMs: 2827079,
        ),
      },
    ),
  ])
    (cut.catalogKey, cut.episodeId): cut,
};

bool reviewedSeriesConflict(PlaybackLine line, String key, double? seconds) =>
    _reviewedCuts[(key, line.episodeId)]?.matches(
      line,
      key,
      measuredSeconds: seconds,
    ) ??
    false;
