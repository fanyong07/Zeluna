import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';

/// Only a bounded, declared TV part can be checked against a single page.
bool supportsBangumiChapters(AnimeSubject subject) =>
    subject.source == 'bangumi' &&
    subject.id > 0 &&
    subject.identityKey == 'bangumi:${subject.id}' &&
    subjectContentTypeOf(subject) == SubjectContentType.anime &&
    subject.totalEpisodes > 0 &&
    subject.totalEpisodes <= 100;

bool verifiedBangumiEpisodes(
  AnimeSubject subject,
  List<AnimeEpisode> episodes, {
  int? trailingSpecialId,
}) {
  if (!supportsBangumiChapters(subject) || episodes.isEmpty) {
    return false;
  }
  final ids = <int>{};
  final first = episodes.first.number;
  // A card may count an aired special after its regular run. Accept only
  // the real prefix for display. Cache callers require the entire list.
  if (episodes.length != subject.totalEpisodes) {
    if (first != 1 ||
        episodes.length + 1 != subject.totalEpisodes ||
        trailingSpecialId == null ||
        trailingSpecialId <= 0) {
      return false;
    }
    ids.add(trailingSpecialId);
  }
  for (final (index, episode) in episodes.indexed) {
    if (first < 1 ||
        episode.number != first + index ||
        episode.subjectId != subject.id ||
        episode.id <= 0 ||
        !ids.add(episode.id) ||
        episode.stableKey != '${subject.identityKey}:episode:${episode.id}' ||
        episode.displayNumber != index + 1) {
      return false;
    }
  }
  return true;
}

/// The catalogue answered, but the episode identity cannot be trusted.
/// Unlike a missing connection, this must never activate offline placeholders.
final class CatalogDetailFormatException extends FormatException {
  const CatalogDetailFormatException() : super('作品或分集信息有误，暂时无法播放。');
}

/// Neither temporary state can satisfy a later authoritative detail request.
sealed class ProvisionalCatalogDetail extends AnimeDetailBundle {
  const ProvisionalCatalogDetail(
    AnimeSubject subject,
    List<AnimeEpisode> episodes,
  ) : super(
        subject: subject,
        episodes: episodes,
        characters: const [],
        staff: const [],
        recommendations: const [],
      );
}

/// The work is known but its source episode identities are still unavailable.
final class CatalogDetailPending extends ProvisionalCatalogDetail {
  const CatalogDetailPending(AnimeSubject subject) : super(subject, const []);
}

/// Retain the original local numbering only when no server could be reached.
final class CatalogOfflineDetail extends ProvisionalCatalogDetail {
  CatalogOfflineDetail(AnimeSubject subject)
    : super(
        subject,
        List.unmodifiable([
          for (var number = 1; number <= subject.totalEpisodes; number++)
            AnimeEpisode(
              id: subject.id * 1000 + number,
              subjectId: subject.id,
              number: number,
              title: '',
              airdate: null,
              duration: '',
              description: '',
            ),
        ]),
      );
}
