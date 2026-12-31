import 'anime_models.dart';

enum SubjectContentType {
  anime('anime'),
  series('tv'),
  movie('movie');

  const SubjectContentType(this.apiName);
  final String apiName;
}

/// A view of the movie catalogue. Never part of the stable work or episode ID.
enum CatalogMovieScope {
  all,
  regular,
  animation;

  bool accepts(AnimeSubject subject) =>
      this == all ||
      (subjectContentTypeOf(subject) == SubjectContentType.movie &&
          usesAnimationSources(subject) == (this == animation));
}

/// A film stays a film for catalogue, episode and resume purposes. Playback
/// can use animation evidence. A title, region, language or
/// CDN hostname cannot classify a work.
bool usesAnimationSources(AnimeSubject subject) {
  if (subject.animation case final bool known) return known;
  final source = subject.source.trim().toLowerCase();
  if (const {
    'bangumi',
    'anilist',
    'jikan',
    'kitsu',
  }.contains(source.split(':').first)) {
    return true;
  }
  return _catalogueAnimation(subject) ?? false;
}

/// Public animation playback can apply to a feature or a series. Never
/// infer a different catalogue, season or episode from that policy.
bool usesAnimePlaybackPolicy(AnimeSubject subject) =>
    usesAnimationSources(subject) &&
    !const {
      'direct',
      'offline',
      'local',
      'network',
      'm3u-channel',
      'peertube',
      'archive',
      'commons',
    }.contains(subject.source.trim().toLowerCase().split(':').first);

/// Retain evidence on a sparse card only while the identity is unchanged.
/// A fresh explicit classification always wins, including a live-action one.
bool? mergedAnimation(AnimeSubject primary, AnimeSubject previous) {
  if (primary.animation != null ||
      !sameSubjectIdentity(primary, previous) ||
      // Tags include regional display labels such as 国漫 and 日漫.
      // They cannot reverse a structured genre or Bangumi subject type.
      _catalogueAnimation(primary, includeTags: previous.animation == null) !=
          null) {
    return primary.animation;
  }
  return previous.animation ?? _catalogueAnimation(previous);
}

bool? _catalogueAnimation(AnimeSubject subject, {bool includeTags = true}) {
  // Older TMDB cards stored the numeric genre in categories.
  if (subject.source.trim().toLowerCase().startsWith('tmdb:') &&
      subject.categories.any((item) => item.name.trim() == '16')) {
    return true;
  }
  return animationLabelEvidence([
    subject.platform,
    ...subject.categories.map((item) => item.name),
    if (includeTags)
      for (final tag in subject.tags)
        if (!isAnimeReleaseFormat(tag.name)) tag.name,
  ]);
}

// Accept these exact formats only in structured platform or genre fields.
// SP and theatrical releases can also be live action.
bool isAnimeReleaseFormat(Object? value) =>
    value is String &&
    const {'ova', 'oad', 'ona', 'oav'}.contains(value.trim().toLowerCase());

/// Preserve "unknown": an absent genre is not evidence of live action.
bool? animationLabelEvidence(Iterable<Object?> values) {
  var animated = false;
  for (final value in values) {
    final raw = value is Map ? value['name'] : value;
    if (raw is! String) continue;
    final label = raw.trim().toLowerCase();
    if (_liveActionLabels.contains(label)) return false;
    animated |= _animationLabels.contains(label) || isAnimeReleaseFormat(label);
  }
  return animated ? true : null;
}

const _liveActionLabels = {
  '真人',
  '真人版',
  '真人电影',
  '真人電影',
  '真人剧',
  '真人劇',
  '真人改编',
  '真人改編',
  'live-action',
  'live action',
  '実写',
  '実写版',
  '실사',
};

const _animationLabels = {
  'animation',
  'anime',
  'animated',
  'animated movie',
  'animated film',
  '动画',
  '動畫',
  '动漫',
  '動漫',
  '番剧',
  '番劇',
  '国漫',
  '國漫',
  '日漫',
  '国产动漫',
  '國產動漫',
  '日本动漫',
  '日本動漫',
  '电视动画',
  '電視動畫',
  '网络动画',
  '網絡動畫',
  '动画片',
  '動畫片',
  '动画电影',
  '動畫電影',
  '动漫电影',
  '動漫電影',
  'アニメ',
  'アニメーション',
  'アニメ映画',
  '애니메이션',
};

SubjectContentType subjectContentTypeOf(AnimeSubject subject) {
  final source = subject.source.trim().toLowerCase();
  final platform = subject.platform.trim().toLowerCase();

  // Release format wins over provider identity. In particular, theatrical
  // anime returned by an anime provider belongs to the movie catalogue rather
  // than appearing in both the anime and movie catalogues.
  if (platform.contains('movie') ||
      platform.contains('film') ||
      platform.contains('电影') ||
      platform.contains('電影') ||
      platform.contains('映画') ||
      platform.contains('영화') ||
      platform.contains('劇場版') ||
      platform.contains('剧场版')) {
    return SubjectContentType.movie;
  }

  if (source.startsWith('cinemeta:movie:') ||
      source == 'tmdb:movie' ||
      source.startsWith('tmdb:movie:') ||
      source == 'wikidata' ||
      source.startsWith('archive:') ||
      source.startsWith('peertube:') ||
      source.startsWith('commons:')) {
    return SubjectContentType.movie;
  }

  if (usesAnimationSources(subject)) return SubjectContentType.anime;
  if (subject.animation == false) return SubjectContentType.series;

  if (source.startsWith('cinemeta:series:') ||
      source.startsWith('tmdb:series:') ||
      source == 'tmdb:tv' ||
      source.startsWith('tmdb:tv:') ||
      source.startsWith('tvmaze')) {
    return SubjectContentType.series;
  }

  if (platform.contains('series') ||
      platform.contains('scripted') ||
      platform.contains('show') ||
      platform.contains('reality') ||
      platform.contains('剧集') ||
      platform.contains('连续剧') ||
      platform.contains('电视剧')) {
    return SubjectContentType.series;
  }
  return SubjectContentType.anime;
}

bool subjectMatchesContentType(AnimeSubject subject, SubjectContentType type) {
  return subjectContentTypeOf(subject) == type;
}
