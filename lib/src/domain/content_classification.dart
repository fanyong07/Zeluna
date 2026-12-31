/// Classify by evidence, not by the search term. The same policy applies to
/// animation, films and series, including cards saved by older clients.
abstract final class ContentClassification {
  static final _fullWidth = RegExp(r'[！-～]');
  static final _invisible = RegExp(r'[\u200b-\u200f\u2060\ufeff]');
  static final _separators = RegExp(r'[\s._·・/\\\-—–:：]+');

  static String _normalize(String text) {
    if (_fullWidth.hasMatch(text)) {
      text = text.replaceAllMapped(
        _fullWidth,
        (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
      );
    }
    if (_invisible.hasMatch(text)) text = text.replaceAll(_invisible, '');
    return text.toLowerCase().trim();
  }

  static final _rating = RegExp(
    r'(?:^|[^a-z0-9])(?:r[\s._-]*18\+?|18\s*[+x禁]|nsfw|nc[\s-]?17)(?![a-z0-9]|文[学學])'
    r'|十八禁|18[歳岁歲]未[満满]禁止|18금(?:\s|$)',
  );
  static final _anime = RegExp(
    r'[里裏裡]番(?![組组外茄])|肉番(?![付長长茄外組组])|福利番(?![組组外])|僧[侶侣][档檔]'
    r'|エロアニメ|アダルトアニメ|hアニメ|工口番|(?:2d|3d)hentai',
  );
  static final _negative = RegExp(r'(?:^非|不是|并非|並非|没有|沒有|不含|不算|拒绝|拒絕)');
  static final _explicitLabel = RegExp(
    r'^(?:性[爱愛]片|エロ|エッチ|エロ動画|アダルト|av|高?h|h番|h[动動][画畫漫]|工口[动動]漫|'
    r'成人(?:向[动動][画畫漫]|[动動]漫|[专專][区區]|[写寫]真|[录錄][像影])|'
    r'(?:色情|情色|[软軟]色情)(?:[专專][区區]|[资資]源|[剧劇]集?|[影視视]+|[动動][画畫漫])|'
    r'(?:日[韩韓]|[韩韓][国國]|日本|香港|港台|欧美|歐美|台湾|台灣|[国國][产產])[伦倫]理|'
    r'(?:[伦倫]理|情色|色情|[艳艷]情|[风風]月|[软軟]色情|性[爱愛]|[黄黃])片|'
    r'情色|色情|[软軟]色情|情色[电電]影|[无無][码碼]|[无無]修正|'
    r'adultsonly|adultvideos?|adultmovies?|adultfilms?|adultseries|xxx|'
    r'(?:hardcore|softcore)?porn(?:o|ography|ographic)?(?:films?|movies?|videos?)?|'
    r'erotica?|softcore|hentai|ecchi)$',
  );
  static final _adultMedia = RegExp(
    r'成人(?:片|影片|[电電]影|[频頻]道|[视視][频頻])|三[级級]片|'
    r'色情(?:[电電]影|影片|[视視][频頻])|アダルトビデオ',
  );
  static final _annotation = RegExp(r'[\[【(「]([^\]】)」]{1,24})[\]】)」]');
  static final _summary = RegExp(
    r'(?:^|[。！？\n，,：:])\s*(?:本片|本作|本[剧劇])?[仅僅]限(?:成人|18[岁歲歳]以上)(?:观|觀|收看|限定|$)|'
    r'(?:^|[。！？\n])\s*(?:本片|本作|本[剧劇]|本[动動][画畫]|[这這]|《[^》]{1,60}》)(?:是|为|為)?(?:一部)?(?:[韩韓][国國]|日本|香港|限制[级級])?'
    r'(?:情色(?:片|[电電]影|[剧劇]集?)|色情(?:片|[电電]影)|成人(?:影片|片|[电電]影)|[里裏裡]番|肉番)'
    r'(?=$|[。，、！：？\s,.!?:])'
    r'|(?:以[^。！？\n]{1,40}[为為](?:背景|舞台)的)[^。！？\n]{0,12}(?:情色故事|色情片)',
  );

  // Exact catalogue identities of sparse editions. A word shared by an
  // unrelated work must never turn a whole series of search hits invisible.
  static const _editions = {
    // The original and two independently catalogued cuts of 缘之空.
    'bangumi:7157',
    'tmdb:tv:68005',
    'tmdb:tv:293662',
    // Sparse copies of explicitly tagged releases, matched on original
    // title and year. Keep the reference ID to make future reviews possible.
    'tmdb:tv:96444', // Bangumi 285482
    'tmdb:tv:99071', // Bangumi 295017
    'tmdb:tv:64163', // Bangumi 100205
    'tmdb:movie:507732', // Bangumi 228625
    'tmdb:tv:45950', // Bangumi 15910
    'tmdb:tv:103409', // Bangumi 306559
    'tmdb:tv:114477', // Bangumi 322130
    'tmdb:tv:207840', // Bangumi 395537
    'tmdb:tv:37867', // Bangumi 3446
    'tmdb:movie:584547', // Bangumi 149418
    // Alternate titles on the same premiere date. The first two also
    // match the labelled animation's synopsis, the last adds a subtitle.
    'tmdb:tv:26563', // Bangumi 50598
    'tmdb:tv:313786', // Bangumi 53669
    'tmdb:tv:230317', // TMDB TV 217728
  };

  static bool knownEdition(String identity) => _editions.contains(identity);

  static final _eroticTitle = RegExp(r'\ber[oó]tica?\b', caseSensitive: false);

  static bool pairedTitles(
    String title,
    String original,
    Iterable<String> labels,
  ) {
    if (!title.contains('情色') && !title.contains('色情')) return false;
    if (!_eroticTitle.hasMatch(original) &&
        !(title == '色情电影' && _normalize(original) == 'blue movie')) {
      return false;
    }
    // A documentary can use the subject matter in both translations.
    // Explicit provider labels are checked independently.
    return !labels.any(
      (label) => const {
        '纪录',
        '纪录片',
        '紀錄',
        '紀錄片',
        'documentary',
        'ドキュメンタリー',
      }.contains(_normalize(label)),
    );
  }

  static bool label(String value) => labels([value]);

  // A discovery shortcut is a deliberate invitation to browse this topic.
  // Weak community labels alone still do not classify an entire work.
  static bool restrictedFacet(String value) {
    if (label(value)) return true;
    final key = _normalize(value).replaceAll(_separators, '');
    return const {
      '卖肉',
      '賣肉',
      '肉',
      '工口',
      '色气',
      '色氣',
      '擦边',
      '擦邊',
      '福利向',
      '成人',
      '成人动画',
      '成人動畫',
      '成人向动画',
      '成人向動畫',
      '成人作品',
      '限制级动画',
      '限制級動畫',
    }.contains(key);
  }

  static bool labels(
    Iterable<String> values, {
    Iterable<String> titles = const [],
  }) {
    var sexAppeal = false;
    var secondary = false;
    var mature = false;
    var violent = false;
    for (final value in values) {
      if (value.isEmpty) continue;
      final text = _normalize(value);
      final key = text.replaceAll(_separators, '');
      if (_negative.hasMatch(key)) continue;
      if (_explicitLabel.hasMatch(key) ||
          _anime.hasMatch(key) ||
          _adultMedia.hasMatch(key)) {
        return true;
      }
      if (key == '卖肉' || key == '賣肉') sexAppeal = true;
      if (key == '肉' || key == '工口' || key == '色气' || key == '色氣') {
        secondary = true;
      }
      if (_rating.hasMatch(text) ||
          const {'成人向', '成人向け', 'adult', 'explicit'}.contains(key)) {
        mature = true;
      }
      if (const {'血腥', '暴力', '猎奇', '獵奇', '恐怖', 'gore'}.contains(key)) {
        violent = true;
      }
    }
    // Community tags like 卖肉 and 成人 appear on mainstream comedy too.
    // A violence-related age tag alone says nothing about sexual content.
    return (sexAppeal && secondary) ||
        (mature && !violent) ||
        titles.any((value) => title(value, includeRating: !violent));
  }

  static bool title(String value, {bool includeRating = true}) {
    if (value.isEmpty) return false;
    final text = _normalize(value);
    final key = text.replaceAll(_separators, '');
    if ((includeRating && _rating.hasMatch(text)) ||
        (!_negative.hasMatch(key) && _anime.hasMatch(key)) ||
        key.contains('成人频道') ||
        key.contains('成人頻道') ||
        key.contains('色情a片')) {
      return true;
    }
    // A plot can discuss the adult industry. Require an explicit release
    // annotation, not a word inside the title, translation or synopsis.
    return _annotation.allMatches(text).any((m) {
      final annotation = m[1]!;
      if (m[0]!.startsWith('(') && (annotation == 'xxx' || annotation == 'h')) {
        return false;
      }
      return (includeRating || !_rating.hasMatch(annotation)) &&
          label(annotation);
    });
  }

  // A one-letter query and the ordinary film alias xXx are ambiguous outside
  // a provider's category field.
  static bool searchTerm(String value) {
    final key = _normalize(value);
    if (key == 'h' || key == 'xxx') return false;
    return title(value) || label(value);
  }

  static bool summary(String value) =>
      value.isNotEmpty && _summary.hasMatch(value);

  static bool _flag(Object? value) =>
      value == true ||
      value == 1 ||
      (value is String &&
          const {'1', 'true', 'yes'}.contains(value.trim().toLowerCase()));

  static final _delimiters = RegExp(r'[,，、/|;；\n]+');

  static Iterable<String> _labels(Map<Object?, Object?> raw) sync* {
    for (final key in const [
      'age_rating',
      'ageRating',
      'content_rating',
      'contentRating',
      'certification',
      'classification',
      'rating',
    ]) {
      final value = raw[key];
      if (value is String) yield value;
    }
    for (final key in const ['genres', 'categories', 'tags', 'meta_tags']) {
      final values = raw[key];
      if (values is String) yield* values.split(_delimiters);
      if (values is! List) continue;
      for (final item in values) {
        final name = item is Map ? item['name'] : item;
        if (name is String) yield name;
      }
    }
  }

  /// Inspect original tags and aliases before display translation and limits.
  /// Numerical review scores, years and episode counts are never age ratings.
  static bool metadata(Map<Object?, Object?> raw) {
    for (final key in const [
      'restrictedContent',
      'adult',
      'nsfw',
      'is_adult',
      'isAdult',
      'is_nsfw',
      'isNsfw',
      'isNSFW',
      'is_explicit',
      'explicit',
    ]) {
      if (_flag(raw[key])) return true;
    }
    final aliases = raw['aliases'];
    return labels(
      _labels(raw),
      titles: aliases is List ? aliases.whereType<String>() : const [],
    );
  }
}
