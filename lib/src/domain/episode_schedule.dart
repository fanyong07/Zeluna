import 'anime_models.dart';
import 'subject_content_type.dart';

// A calendar date is local. An ISO timestamp may carry its own UTC offset.
// Dart normalizes dates such as February 30, which must not lock an episode.
final _airdate = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})(?:[T ](?:[01]\d|2[0-3]):[0-5]\d'
  r'(?::[0-5]\d(?:\.\d+)?)?(?:[Zz]|[+-](?:0\d|1[0-4]):?[0-5]\d)?)?$',
);

DateTime? episodeAirTime(AnimeEpisode episode) {
  final raw = episode.airdate?.trim();
  if (raw == null || raw.isEmpty) return null;
  final parts = _airdate.firstMatch(raw);
  if (parts == null) return null;
  final day = int.parse(parts[3]!);
  final calendar = DateTime.utc(
    int.parse(parts[1]!),
    int.parse(parts[2]!),
    day,
  );
  if (calendar.day != day || calendar.month != int.parse(parts[2]!)) {
    return null;
  }
  return DateTime.tryParse(raw)?.toLocal();
}

/// Estimates are presentation only. The catalogue can lag behind a source.
final class EpisodeRelease {
  const EpisodeRelease._(this.episode, this.time);

  final AnimeEpisode episode;
  final DateTime time;

  String get _clock => episode.airdate!.trim().length == 10
      ? ''
      : '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  String get label =>
      '预计 ${time.year}年${time.month}月${time.day}日'
      '${_clock.isEmpty ? '' : ' $_clock'}播出';
  String get compactLabel =>
      '预计 ${time.month}/${time.day}${_clock.isEmpty ? '' : '\n$_clock'}';
  String get episodeLabel => '第 ${episode.displayNumber} 集$label';
}

/// Match the original episode objects, never season-local or recycled IDs.
final class EpisodeSchedule {
  const EpisodeSchedule._(this._upcoming, this.next);
  static const empty = EpisodeSchedule._({}, null);
  final Map<AnimeEpisode, EpisodeRelease> _upcoming;
  final EpisodeRelease? next;
  EpisodeRelease? operator [](AnimeEpisode episode) => _upcoming[episode];

  factory EpisodeSchedule(
    AnimeSubject subject,
    List<AnimeEpisode> episodes,
    DateTime now,
  ) {
    if (episodes.isEmpty ||
        subject.source.startsWith('m3u-channel:') ||
        subjectContentTypeOf(subject) == SubjectContentType.movie) {
      return empty;
    }
    final upcoming = <AnimeEpisode, EpisodeRelease>{};
    EpisodeRelease? next;
    for (final episode in episodes) {
      final time = episodeAirTime(episode);
      if (time == null || !time.isAfter(now)) continue;
      final release = EpisodeRelease._(episode, time);
      upcoming[episode] = release;
      if (next == null || time.isBefore(next.time)) next = release;
    }
    return next == null ? empty : EpisodeSchedule._(upcoming, next);
  }
}
