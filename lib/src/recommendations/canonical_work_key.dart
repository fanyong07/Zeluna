import '../core/identity/stable_identity.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';

/// Returns a provider-neutral, privacy-safe key used only by recommendation
/// ranking and de-duplication.
///
/// Explicit cross-provider identifiers win. A normalized original title,
/// release year and content type then form a conservative provider-neutral
/// identity. Provider IDs remain the fallback when that cross-provider tuple
/// is incomplete. Raw values are hashed and never appear in the key.
String canonicalWorkKey(
  AnimeSubject subject, {
  Map<String, String> externalIds = const <String, String>{},
}) {
  if (externalIds.isNotEmpty) {
    final ids = {
      for (final entry in externalIds.entries)
        _normalizeExternalIdName(entry.key): entry.value.trim().toLowerCase(),
    };
    for (final type in const ['imdb', 'tmdb:movie', 'tmdb:tv']) {
      final id = ids[type];
      if (id != null && id.isNotEmpty) return _externalWorkKey(type, id);
    }
  }

  final title = _normalizeWorkTitle(
    subject.originalTitle.trim().isNotEmpty
        ? subject.originalTitle
        : subject.title,
  );
  final year = _releaseYear(subject.date);
  final contentType = _isTheatricalMovie(subject) ? 'movie' : 'episodic';
  if (title.isNotEmpty && year != null) {
    return 'work:$stableIdentityVersion:${stableDigest('work|$stableIdentityVersion|title:$title|year:$year|type:$contentType')}';
  }

  final sourceIdentity = _sourceExternalIdentity(subject);
  if (sourceIdentity != null) {
    return _externalWorkKey(sourceIdentity.$1, sourceIdentity.$2);
  }

  if (title.isNotEmpty) {
    return 'work:$stableIdentityVersion:${stableDigest('work|$stableIdentityVersion|title:$title|type:$contentType')}';
  }
  return 'work:$stableIdentityVersion:${stableDigest('work|$stableIdentityVersion|subject:${subject.identityKey}')}';
}

String _externalWorkKey(String provider, String identifier) =>
    'work:$stableIdentityVersion:${stableDigest('work|$stableIdentityVersion|$provider|$identifier')}';

(String, String)? _sourceExternalIdentity(AnimeSubject subject) {
  final source = subject.source.trim().toLowerCase();
  final parts = source.split(':');
  if (parts.firstOrNull == 'tmdb') {
    final type = parts.length >= 2
        ? switch (parts[1]) {
            'series' => 'tv',
            final value => value,
          }
        : '';
    final id = parts.length >= 3 ? parts[2] : '${subject.id}';
    if ((type == 'tv' || type == 'movie') && id.isNotEmpty) {
      return ('tmdb:$type', id);
    }
  }
  if (source == 'bangumi' || parts.firstOrNull == 'bangumi') {
    final id = parts.length >= 2 ? parts[1] : '${subject.id}';
    if (id.isNotEmpty) return ('bangumi', id);
  }
  return null;
}

String _normalizeExternalIdName(String value) {
  final normalized = value.trim().toLowerCase().replaceAll('_', ':');
  return switch (normalized) {
    'imdbid' || 'imdb:id' => 'imdb',
    'tmdbmovie' || 'tmdb:film' || 'tmdb:movie:id' => 'tmdb:movie',
    'tmdbtv' || 'tmdb:series' || 'tmdb:show' || 'tmdb:tv:id' => 'tmdb:tv',
    _ => normalized,
  };
}

String _normalizeWorkTitle(String value) =>
    value.trim().toLowerCase().replaceAll(
      RegExp(
        r'''[\s\-_.,:;!?/\\|()\[\]{}<>~`'"·・—–…，。！？：；（）【】《》「」『』、]+''',
        unicode: true,
      ),
      '',
    );

/// Returns a privacy-safe series/franchise root key used to prevent multiple
/// seasons or direct sequels of the same franchise from crowding a single
/// recommendation batch (for example, CLANNAD + CLANNAD 〜AFTER STORY〜 or
/// 轻音少女 + 轻音少女 第二季). Returns null when the title cannot be safely
/// grouped without risking false collisions.
String? canonicalFranchiseKey(AnimeSubject subject) {
  final raw = subject.title.trim().isNotEmpty
      ? subject.title.trim()
      : subject.originalTitle.trim();
  if (raw.isEmpty) return null;
  final root = _normalizeFranchiseRoot(raw);
  if (!_isSafeFranchiseRoot(root)) return null;
  final bucket = _isTheatricalMovie(subject) ? 'movie' : 'episodic';
  return 'franchise:$stableIdentityVersion:${stableDigest('franchise|$stableIdentityVersion|$bucket|$root')}';
}

bool _isTheatricalMovie(AnimeSubject subject) {
  if (subjectContentTypeOf(subject) == SubjectContentType.movie) return true;
  if (subject.totalEpisodes > 1) return false;
  for (final label in <String>[
    subject.platform,
    ...subject.categories.map((item) => item.name),
    ...subject.tags.map((item) => item.name),
  ]) {
    final normalized = label.trim().toLowerCase();
    if (const {
      '剧场版',
      '劇場版',
      '电影',
      '電影',
      '动画电影',
      'movie',
      'film',
      'anime movie',
    }.contains(normalized)) {
      return true;
    }
  }
  return false;
}

String _normalizeFranchiseRoot(String value) {
  var text = value.trim();
  // Remove bracketed/tilde sub-arc titles such as "〜AFTER STORY〜" or
  // "～天才们的恋爱头脑战～".
  text = text.replaceAll(RegExp(r'[〜～][^〜～]+[〜～]'), ' ');
  // Remove explicit season / part / arc / final markers.
  text = text.replaceAll(
    RegExp(
      r'(?:第[一二三四五六七八九十百0-9]+[季部期篇话]|'
      r'最终季|最終季|完结篇|完結篇|续篇|續篇|前篇|后篇|後篇|上篇|下篇|'
      r'after\s*story|the\s+final\s+season|final\s+season|'
      r'\bseason\s*\d+\b|\bpart\s*\d+\b|\bs\d+\b|'
      r'\b\d+(?:st|nd|rd|th)\s+season\b|'
      r'\b(?:ova|oad|sp|special)\b)',
      caseSensitive: false,
    ),
    ' ',
  );
  // Remove trailing sequel numerals ("边缘行者 2", "Dune II") or
  // punctuation-marked sequels ("银魂'", "辉夜大小姐想让我告白?").
  // Require a CJK title or a multi-word / long Latin title before stripping a
  // bare Arabic sequel digit so numbered placeholders like "anime 2" stay
  // distinct.
  final trailingDigit = RegExp(
    r'^(.*?)[\s:：\-–—]+([2-4]|ii|iii|iv)\s*$',
    caseSensitive: false,
  ).firstMatch(text);
  if (trailingDigit != null) {
    final prefix = trailingDigit.group(1)?.trim() ?? '';
    final suffix = trailingDigit.group(2)?.toLowerCase() ?? '';
    final isRoman = suffix == 'ii' || suffix == 'iii' || suffix == 'iv';
    final hasCjkPrefix = _twoCjk(prefix);
    final hasMultiWordPrefix = prefix.contains(RegExp(r'\s+'));
    if (isRoman || hasCjkPrefix || hasMultiWordPrefix) {
      text = prefix;
    }
  }
  text = text.replaceAll(RegExp(r'''['’?!？！+★☆]+$'''), '');
  return _normalizeWorkTitle(text);
}

final _cjk = RegExp(r'[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]');
final _latinDigit = RegExp(r'[a-z0-9]');

bool _twoCjk(String value) => _cjk.allMatches(value).skip(1).isNotEmpty;

bool _isSafeFranchiseRoot(String normalized) =>
    _twoCjk(normalized) ||
    _latinDigit.allMatches(normalized).skip(3).isNotEmpty;

int? _releaseYear(String? value) {
  final match = RegExp(
    r'(^|\D)((?:19|20)\d{2})(?:\D|$)',
  ).firstMatch(value?.trim() ?? '');
  return int.tryParse(match?.group(2) ?? '');
}
