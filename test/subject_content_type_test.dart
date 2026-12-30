import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'animated TV from mixed providers never leaks into live-action series',
    () {
      for (final source in ['tmdb:tv:123', 'cinemeta:series:tt123', 'tvmaze']) {
        final subject = _subject(
          source: source,
          platform: 'Series',
        ).copyWith(categories: const [AnimeCategory(name: '动画')]);
        expect(
          subjectContentTypeOf(subject),
          SubjectContentType.anime,
          reason: source,
        );
        expect(
          subjectMatchesContentType(subject, SubjectContentType.series),
          isFalse,
        );
      }
    },
  );

  test(
    'direct video formats require structured metadata and keep film identity',
    () {
      for (final format in ['OVA', ' OAD ', 'ona', 'OAV']) {
        final movie = _subject(source: 'tmdb:movie:7', platform: format);
        expect(usesAnimationSources(movie), isTrue, reason: format);
        expect(subjectContentTypeOf(movie), SubjectContentType.movie);
        expect(usesAnimationSources(movie.copyWith(animation: false)), isFalse);
        final show = _subject(source: 'tmdb:tv:9', platform: 'TV');
        expect(
          usesAnimationSources(
            show.copyWith(categories: [AnimeCategory(name: format)]),
          ),
          isTrue,
        );
        expect(
          usesAnimationSources(
            show.copyWith(
              title: format,
              tags: [AnimeTag(name: format)],
            ),
          ),
          isFalse,
        );
      }
      for (final format in ['SP', '特别篇', '剧场版', '映画', 'NOVA', 'OAD 原作']) {
        expect(
          usesAnimationSources(
            _subject(source: 'tmdb:movie:9', platform: format),
          ),
          isFalse,
        );
      }
    },
  );

  test(
    'animation playback policy keeps release identity and excludes private inputs',
    () {
      for (final format in ['OVA', 'OAD', 'ONA', 'OAV', '特别篇', '剧场版']) {
        final feature = _subject(
          source: 'tmdb:movie:2',
          platform: format,
        ).copyWith(animation: true);
        expect(usesAnimePlaybackPolicy(feature), isTrue);
        expect(subjectContentTypeOf(feature), SubjectContentType.movie);
        expect(
          usesAnimePlaybackPolicy(feature.copyWith(animation: false)),
          isFalse,
        );
      }
      for (final source in [
        'offline',
        'direct',
        'local:1',
        'network',
        'm3u-channel:1',
      ]) {
        final item = _subject(
          source: source,
          platform: 'OVA',
        ).copyWith(animation: true);
        expect(usesAnimePlaybackPolicy(item), isFalse, reason: source);
      }
      final special = _subject(source: 'tmdb:tv:2', platform: '特别篇');
      expect(usesAnimePlaybackPolicy(special), isFalse);
      expect(
        usesAnimePlaybackPolicy(special.copyWith(animation: true)),
        isTrue,
      );
      expect(
        usesAnimePlaybackPolicy(_subject(source: 'bangumi', platform: '剧场版')),
        isTrue,
      );
    },
  );

  test('movie format wins over anime provider identity', () {
    for (final source in const ['bangumi', 'anilist', 'jikan', 'kitsu']) {
      for (final platform in const ['Movie', 'Film', '电影', '剧场版']) {
        expect(
          subjectContentTypeOf(_subject(source: source, platform: platform)),
          SubjectContentType.movie,
          reason: '$source / $platform',
        );
      }
    }
  });

  test('non-movie items from anime providers stay in the anime catalogue', () {
    for (final source in const ['bangumi', 'anilist', 'jikan', 'kitsu']) {
      expect(
        subjectContentTypeOf(_subject(source: source, platform: 'TV')),
        SubjectContentType.anime,
        reason: source,
      );
    }
  });

  test('series and movie metadata sources are classified strictly', () {
    expect(
      subjectContentTypeOf(_subject(source: 'tvmaze', platform: 'Scripted')),
      SubjectContentType.series,
    );
    expect(
      subjectContentTypeOf(
        _subject(source: 'cinemeta:series:tt123', platform: 'Series'),
      ),
      SubjectContentType.series,
    );
    expect(
      subjectContentTypeOf(
        _subject(source: 'tmdb:series:123', platform: 'Series'),
      ),
      SubjectContentType.series,
    );
    for (final source in const [
      'cinemeta:movie:tt456',
      'tmdb:movie:456',
      'wikidata',
      'archive:public-film',
      'peertube:video',
      'commons:file',
    ]) {
      expect(
        subjectContentTypeOf(_subject(source: source, platform: 'Movie')),
        SubjectContentType.movie,
        reason: source,
      );
    }
  });

  test('localized legacy platform labels retain their content type', () {
    expect(
      subjectContentTypeOf(_subject(source: 'custom', platform: '电影')),
      SubjectContentType.movie,
    );
    expect(
      subjectContentTypeOf(_subject(source: 'custom', platform: '电视剧')),
      SubjectContentType.series,
    );
  });
}

AnimeSubject _subject({required String source, required String platform}) {
  return AnimeSubject(
    id: source.hashCode,
    title: '测试条目',
    originalTitle: 'Test Subject',
    summary: '',
    coverUrl: null,
    bannerUrl: null,
    date: '2026-01-01',
    platform: platform,
    language: '',
    region: '',
    status: '',
    categories: const [],
    tags: const [],
    totalEpisodes: 1,
    source: source,
  );
}
