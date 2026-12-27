import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import 'catalog_short_clip.dart';

final _shortDrama = RegExp(r'短剧|短劇|漫剧|漫劇|爽文|微剧|微劇|竖屏|豎屏');

/// Both TVBox and user-selected MacCMS endpoints can return a remake
/// under the same title and year. Do not probe a known different work.
/// Real short dramas and series with no runtime remain eligible.
bool catalogEntryConflicts(
  SubjectContentType type,
  AnimeSubject subject,
  AnimeEpisode episode,
  Map<String, dynamic> item,
  String category,
) {
  if (_shortDrama.hasMatch(category) &&
      (type != SubjectContentType.series ||
          (longCatalogRuntimeSeconds(episode.catalogRuntime) ?? 0) >= 1800)) {
    return true;
  }
  if (type != SubjectContentType.series) return false;
  final expected = _seriesOriginGroup(subject.region);
  if (expected == null) return false;
  final candidate =
      _seriesOriginGroup(category) ??
      _seriesOriginGroup(item['vod_area']?.toString() ?? '');
  return candidate != null && candidate != expected;
}

// The same localized title can refer to different TV adaptations.
// A single, specific catalogue category is stronger evidence
// than an inconsistent premiere year or a list of co-production countries.
String? _seriesOriginGroup(String value) => switch (value
    .trim()
    .toUpperCase()) {
  'CN' || '中国大陆' || '大陆' || '内地' || '国产剧' || '内地剧' || '大陆剧' || '陆剧' => '国产剧',
  'US' || 'GB' || '英国' || '美国' || '欧美剧' || '英剧' || '美剧' => '欧美剧',
  'JP' || '日本' || '日本剧' || '日本劇' || '日剧' || '日劇' => '日剧',
  'KR' || '韩国' || '韓國' || '韩国剧' || '韓國劇' || '韩剧' || '韓劇' => '韩剧',
  'HK' || '香港' || '中国香港' || '香港剧' || '香港劇' || '港剧' || '港劇' => '港剧',
  'TW' ||
  '台湾' ||
  '台灣' ||
  '臺灣' ||
  '中国台湾' ||
  '台湾剧' ||
  '台灣劇' ||
  '台剧' ||
  '台劇' => '台剧',
  _ => null,
};
