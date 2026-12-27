import '../domain/anime_models.dart';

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
