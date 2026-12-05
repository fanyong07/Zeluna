import '../../domain/anime_models.dart';
import '../../rules/rule_models.dart';
import '../../sources/source_catalog_models.dart';

/// Centralized content-safety classifier for Zeluna's Safe Mode (安全模式).
///
/// Safe Mode is enabled by default (`MiscSettings.safeMode == true`) and blocks:
/// - dedicated adult / AV / erotic collection sources (`AV-*`, adult domains);
/// - hentai / 里番 / 伦理 / 福利 categories in mixed MacCMS feeds;
/// - Bangumi NSFW (`nsfw: true`) and adult-tagged subjects.
abstract final class ContentSafety {
  static const Set<String> _adultTags = {
    '成人',
    'nsfw',
    'r18',
    'r-18',
    'av',
    '里番',
    '伦理',
    '成人源',
  };

  static const Set<String> _knownAdultHosts = {
    '155api.com',
    '91md.me',
    'aosikazy.com',
    'api.bwzyz.com',
    'api.maozyapi.com',
    'api.sexnguon.com',
    'api.souavzy.vip',
    'api.xiaojizy.live',
    'apilj.com',
    'apilsbzy1.com',
    'apiyutu.com',
    'ckzy.me',
    'dadiapi.com',
    'fhapi9.com',
    'gayapi.com',
    'hsckzy888.com',
    'jkunzyapi.com',
    'lbapi9.com',
    'lbapiby.com',
    'naixxzy.com',
    'shayuapi.com',
    'slapibf.com',
    'www.gdlsp.com',
    'www.jingpinx.com',
    'www.kxgav.com',
    'www.msnii.com',
    'www.pgxdy.com',
    'www.xrbsp.com',
    'www.xxibaozyw.com',
    'xingba111.com',
  };

  /// Chinese keywords that unambiguously indicate adult / hentai / erotic
  /// categories or site names (deliberately excluding ambiguous tags like
  /// "中文字幕" or "制服" that appear on mainstream films and school anime).
  static final RegExp _adultChinesePattern = RegExp(
    r'里番|裡番|h漫|伦理|倫理|福利|三级|三級|成人|色情|情色|无码|無碼|有码|有碼|'
    r'偷拍|麻豆|杏吧|乐播|樂播|鲨鱼资源|鯊魚資源|大地资源|森林资源|'
    r'番号|番號|辣椒资源|老色逼|玉兔资源|淫水机|白嫖资源|美少女资源|香奶儿|'
    r'黄av|黃av|小鸡资源|细胞采集|黄色资源|色猫|色南国|奶香香|奥斯卡资源|'
    r'人妻|巨乳|丝袜|絲襪|强奸|強姦|乱伦|亂倫|写真热舞|寫真熱舞|两性课堂|'
    r'擦边短剧|擦邊短劇|国产传媒|國產傳媒|国产精品|國產精品|欧美精品|歐美精品|'
    r'日韩精品|日韓精品|主播大秀|女优|女優|调教|調教|口交|内射|颜射|探花|'
    r'一本道|加勒比|东京热|東京熱|里番动漫|裡番動漫',
    caseSensitive: false,
  );

  /// Latin / symbol tokens bounded to avoid false positives on normal words
  /// like "Avatar", "Java", "Wave", etc.
  static final RegExp _adultLatinPattern = RegExp(
    r'(?:^|[^a-z0-9])(?:av|r18|r-18|nsfw|hentai|18\+|porn|xxx|jav)(?:$|[^a-z0-9])',
    caseSensitive: false,
  );

  static bool isAdultHost(String urlOrHost) {
    final raw = urlOrHost.trim().toLowerCase();
    if (raw.isEmpty) return false;
    final parsed = Uri.tryParse(raw);
    final host = (parsed != null && parsed.host.isNotEmpty)
        ? parsed.host.toLowerCase()
        : raw.split('/').first.split(':').first;
    if (host.isEmpty) return false;
    if (_knownAdultHosts.contains(host)) return true;
    final withoutWww = host.startsWith('www.') ? host.substring(4) : host;
    return _knownAdultHosts.contains(withoutWww) ||
        _knownAdultHosts.contains('www.$withoutWww');
  }

  static bool isAdultCategoryLabel(String label) {
    final text = label.trim();
    if (text.isEmpty) return false;
    final lower = text.toLowerCase();
    if (_adultTags.contains(lower)) return true;
    if (_adultChinesePattern.hasMatch(text)) return true;
    if (_adultLatinPattern.hasMatch(lower)) return true;
    return false;
  }

  static bool isAdultRule(RulePlugin rule) {
    if (rule.rawConfig['adult'] == true) return true;
    final site = rule.rawConfig['site'];
    if (site is Map && site['adult'] == true) return true;
    if (rule.tags.any((tag) => _adultTags.contains(tag.trim().toLowerCase()))) {
      return true;
    }
    final name = rule.name.trim();
    if (name.toUpperCase().startsWith('AV-') ||
        name.toUpperCase().startsWith('AV ')) {
      return true;
    }
    if (isAdultHost(rule.baseUrl) || isAdultHost(rule.searchUrl)) {
      return true;
    }
    return isAdultCategoryLabel(name);
  }

  static bool isAdultVideoSource(VideoSource source) {
    if (source.rawConfig['adult'] == true) return true;
    if (source.tags.any(
      (tag) => _adultTags.contains(tag.trim().toLowerCase()),
    )) {
      return true;
    }
    if (source.name.trim().toUpperCase().startsWith('AV-')) return true;
    if (isAdultHost(source.baseUrl) || isAdultHost(source.importUrl)) {
      return true;
    }
    return isAdultCategoryLabel(source.name);
  }

  static bool isAdultMacCmsItem(Map<String, dynamic> item) {
    final fields = <Object?>[
      item['type_name'],
      item['type'],
      item['vod_class'],
      item['vod_tag'],
    ];
    for (final field in fields) {
      final text = field?.toString().trim() ?? '';
      if (text.isEmpty) continue;
      if (isAdultCategoryLabel(text)) return true;
    }
    return false;
  }

  static bool isAdultSubject(AnimeSubject subject) {
    final source = subject.source.trim().toLowerCase();
    if (source.startsWith('maccms:adult:')) return true;
    if (isAdultCategoryLabel(subject.platform)) return true;
    for (final category in subject.categories) {
      if (isAdultCategoryLabel(category.name)) return true;
    }
    for (final tag in subject.tags) {
      if (isAdultCategoryLabel(tag.name)) return true;
    }
    return false;
  }

  /// Filters [rules] according to [safeMode].
  static List<RulePlugin> filterRules(
    Iterable<RulePlugin> rules, {
    required bool safeMode,
  }) {
    if (!safeMode) return rules.toList(growable: false);
    return rules.where((rule) => !isAdultRule(rule)).toList(growable: false);
  }

  /// Filters [subjects] according to [safeMode].
  static List<AnimeSubject> filterSubjects(
    Iterable<AnimeSubject> subjects, {
    required bool safeMode,
  }) {
    if (!safeMode) return subjects.toList(growable: false);
    return subjects
        .where((subject) => !isAdultSubject(subject))
        .toList(growable: false);
  }
}
