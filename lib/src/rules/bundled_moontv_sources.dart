import 'rule_models.dart';
import 'rule_security.dart';

/// Internal scheme identifier for Zeluna's built-in curated MoonTV MacCMS
/// catalog. Unlike `zeluna://managed/...`, this uses `zeluna://builtin/...` so
/// entries remain visible and individually toggleable in 「扩展来源」.
const builtInMoonTvSubscriptionUrl = 'zeluna://builtin/moontv-curated';

const builtInMoonTvSubscriptionName = '内置精选采集源（MoonTV）';

class BuiltInMoonTvSourceSpec {
  const BuiltInMoonTvSourceSpec({
    required this.key,
    required this.name,
    required this.api,
    required this.detail,
    required this.contentType,
    required this.adult,
    required this.priority,
    this.hasHentaiCategory = false,
  });

  final String key;
  final String name;
  final String api;
  final String detail;
  final RuleContentType contentType;
  final bool adult;
  final int priority;
  final bool hasHentaiCategory;
}

/// 41 deduplicated, HTTPS-verified, searchable MacCMS JSON sources:
/// - 22 general TV/anime/movie sources (`adult: false`)
/// - 19 adult/erotic sources (`adult: true`, strictly hidden & inactive while
///   Safe Mode is enabled)
const builtInMoonTvSourceSpecs = <BuiltInMoonTvSourceSpec>[
  // --- 22 Regular TV / Anime / Movie Sources ---
  BuiltInMoonTvSourceSpec(
    key: 'liangzi',
    name: '量子资源',
    api: 'https://cj.lziapi.com/api.php/provide/vod',
    detail: 'https://cj.lziapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 90,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'feifan',
    name: '非凡资源',
    api: 'https://api.ffzyapi.com/api.php/provide/vod',
    detail: 'http://ffzy5.tv',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 91,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'baofeng',
    name: '暴风资源',
    api: 'https://bfzyapi.com/api.php/provide/vod',
    detail: 'https://bfzyapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 92,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'modu',
    name: '魔都资源',
    api: 'https://www.mdzyapi.com/api.php/provide/vod',
    detail: 'https://www.mdzyapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 93,
    hasHentaiCategory: true,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'wujin',
    name: '无尽资源',
    api: 'https://api.wujinapi.com/api.php/provide/vod',
    detail: 'https://api.wujinapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 94,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'zuida',
    name: '最大资源',
    api: 'https://api.zuidapi.com/api.php/provide/vod',
    detail: 'https://api.zuidapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 95,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'dytt',
    name: '电影天堂',
    api: 'https://caiji.dyttzyapi.com/api.php/provide/vod',
    detail: 'https://caiji.dyttzyapi.com',
    contentType: RuleContentType.movie,
    adult: false,
    priority: 96,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'jisu',
    name: '极速资源',
    api: 'https://jszyapi.com/api.php/provide/vod',
    detail: 'https://jszyapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 97,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'jinying',
    name: '金鹰资源',
    api: 'https://jyzyapi.com/api.php/provide/vod',
    detail: 'https://jyzyapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 98,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'haohua',
    name: '豪华资源',
    api: 'https://hhzyapi.com/api.php/provide/vod',
    detail: 'https://hhzyapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 99,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'guangsu',
    name: '光速资源',
    api: 'https://api.guangsuapi.com/api.php/provide/vod',
    detail: 'https://api.guangsuapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 100,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'xinlang',
    name: '新浪资源',
    api: 'https://api.xinlangapi.com/xinlangapi.php/provide/vod',
    detail: 'https://api.xinlangapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 101,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'hongniu',
    name: '红牛资源',
    api: 'https://www.hongniuzy2.com/api.php/provide/vod',
    detail: 'https://www.hongniuzy2.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 102,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'huya',
    name: '虎牙资源',
    api: 'https://www.huyaapi.com/api.php/provide/vod',
    detail: 'https://www.huyaapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 103,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'subo',
    name: '速博资源',
    api: 'https://subocaiji.com/api.php/provide/vod',
    detail: 'https://subocaiji.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 104,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'zy1080',
    name: '1080资源',
    api: 'https://api.1080zyku.com/inc/api_mac10.php',
    detail: 'https://api.1080zyku.com',
    contentType: RuleContentType.movie,
    adult: false,
    priority: 105,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'ruyi',
    name: '如意资源',
    api: 'https://cj.rycjapi.com/api.php/provide/vod',
    detail: 'https://cj.rycjapi.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 106,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'ikun',
    name: 'ikun资源',
    api: 'https://ikunzyapi.com/api.php/provide/vod',
    detail: 'https://ikunzyapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 107,
    hasHentaiCategory: true,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'zy360',
    name: '360资源',
    api: 'https://360zy.com/api.php/provide/vod',
    detail: 'https://360zy.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 108,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'uku',
    name: 'U酷资源',
    api: 'https://api.ukuapi88.com/api.php/provide/vod',
    detail: 'https://api.ukuapi88.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 109,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'iqiyi',
    name: '爱奇艺资源',
    api: 'https://www.iqiyizyapi.com/api.php/provide/vod',
    detail: 'https://www.iqiyizyapi.com',
    contentType: RuleContentType.anime,
    adult: false,
    priority: 110,
    hasHentaiCategory: true,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'baiduyun',
    name: '百度云资源',
    api: 'https://api.apibdzy.com/api.php/provide/vod',
    detail: 'https://api.apibdzy.com',
    contentType: RuleContentType.series,
    adult: false,
    priority: 111,
  ),

  // --- 19 Adult / Erotic Sources (strictly gated by Safe Mode) ---
  BuiltInMoonTvSourceSpec(
    key: 'av_lebo',
    name: 'AV-乐播资源',
    api: 'https://lbapi9.com/api.php/provide/vod',
    detail: 'https://lbapi9.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 200,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_shayu',
    name: 'AV-鲨鱼资源',
    api: 'https://shayuapi.com/api.php/provide/vod',
    detail: 'https://shayuapi.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 201,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_dadi',
    name: 'AV-大地资源',
    api: 'https://dadiapi.com/api.php/provide/vod',
    detail: 'https://dadiapi.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 202,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_senlin',
    name: 'AV-森林资源',
    api: 'https://slapibf.com/api.php/provide/vod',
    detail: 'https://slapibf.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 203,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_fanhao',
    name: 'AV-番号资源',
    api: 'https://fhapi9.com/api.php/provide/vod',
    detail: 'https://fhapi9.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 204,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_lajiao',
    name: 'AV-辣椒资源',
    api: 'https://apilj.com/api.php/provide/vod',
    detail: 'https://apilj.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 205,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_lsb',
    name: 'AV-老色逼资源',
    api: 'https://apilsbzy1.com/api.php/provide/vod',
    detail: 'https://apilsbzy1.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 206,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_155',
    name: 'AV-155资源',
    api: 'https://155api.com/api.php/provide/vod',
    detail: 'https://155api.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 207,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_jkun',
    name: 'AV-JKUN资源',
    api: 'https://jkunzyapi.com/api.php/provide/vod',
    detail: 'https://jkunzyapi.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 208,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_xingba',
    name: 'AV-杏吧资源',
    api: 'https://xingba111.com/api.php/provide/vod',
    detail: 'https://xingba111.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 209,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_xiaoji',
    name: 'AV-小鸡资源',
    api: 'https://api.xiaojizy.live/provide/vod',
    detail: 'https://api.xiaojizy.live',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 210,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_jingpin',
    name: 'AV-精品资源',
    api: 'https://www.jingpinx.com/api.php/provide/vod',
    detail: 'https://www.jingpinx.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 211,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_91md',
    name: 'AV-91麻豆',
    api: 'https://91md.me/api.php/provide/vod',
    detail: 'https://91md.me',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 212,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_msnii',
    name: 'AV-美少女资源',
    api: 'https://www.msnii.com/api/json.php',
    detail: 'https://www.msnii.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 213,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_gdlsp',
    name: 'AV-香奶儿资源',
    api: 'https://www.gdlsp.com/api/json.php',
    detail: 'https://www.gdlsp.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 214,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_pgxdy',
    name: 'AV-黄AV资源',
    api: 'https://www.pgxdy.com/api/json.php',
    detail: 'https://www.pgxdy.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 215,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_xrbsp',
    name: 'AV-淫水机资源',
    api: 'https://www.xrbsp.com/api/json.php',
    detail: 'https://www.xrbsp.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 216,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_kxgav',
    name: 'AV-白嫖资源',
    api: 'https://www.kxgav.com/api/json.php',
    detail: 'https://www.kxgav.com',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 217,
  ),
  BuiltInMoonTvSourceSpec(
    key: 'av_ck',
    name: 'AV-CK伦理资源',
    api: 'https://ckzy.me/api.php/provide/vod',
    detail: 'https://ckzy.me',
    contentType: RuleContentType.movie,
    adult: true,
    priority: 218,
  ),
];

final DateTime _builtInCatalogUpdatedAt = DateTime.utc(2026, 12, 6);

List<RulePlugin> buildBuiltInMoonTvRules() {
  return List<RulePlugin>.unmodifiable([
    for (final spec in builtInMoonTvSourceSpecs) _ruleFromSpec(spec),
  ]);
}

RuleImportBundle builtInMoonTvSubscriptionBundle() {
  return RuleImportBundle(
    name: builtInMoonTvSubscriptionName,
    sourceUrl: builtInMoonTvSubscriptionUrl,
    rules: buildBuiltInMoonTvRules(),
    managedInternal: false,
  );
}

RulePlugin _ruleFromSpec(BuiltInMoonTvSourceSpec spec) {
  final id = 'builtin:moontv:${spec.key}';
  final host = Uri.parse(spec.api).host.toLowerCase();
  final tags = <String>[
    'MoonTV',
    'JSON API',
    if (spec.adult) '成人' else '影视',
    if (spec.hasHentaiCategory) '含动漫',
  ];
  final rawConfig = <String, dynamic>{
    'moontvBuiltin': true,
    'adult': spec.adult,
    'hasHentaiCategory': spec.hasHentaiCategory,
    'searchAction': 'videolist',
    'detail': spec.detail,
    'site': {
      'key': spec.key,
      'name': spec.name,
      'type': 1,
      'api': spec.api,
      'detail': spec.detail,
      'searchable': 1,
      'adult': spec.adult,
    },
  };
  final base = RulePlugin(
    id: id,
    name: spec.name,
    version: '1.0',
    source: RuleSourceKind.tvbox,
    contentType: spec.contentType,
    engine: 'tvbox-json-api',
    updatedAt: _builtInCatalogUpdatedAt,
    qualityScore: spec.adult ? 78 : 82,
    tags: tags,
    baseUrl: spec.api,
    searchUrl: spec.api,
    searchable: true,
    quickSearch: true,
    filterable: true,
    installedByDefault: false,
    managedInternal: false,
    rawConfig: rawConfig,
    groupId: 'builtin:moontv',
    priority: spec.priority,
    note: spec.adult
        ? '内置成人采集源，安全模式开启时自动隐藏且不加载。'
        : '内置 MoonTV 精选采集源（全 HTTPS 已测活去重），支持影视/番剧播放与直搜。',
  );
  return base.copyWith(
    permissionManifest: RulePermissionManifest.untrusted(
      id: id,
      name: spec.name,
      version: '1.0',
      engine: 'tvbox-json-api',
      contentTypes: const ['anime', 'series', 'movie'],
      pageDomains: [host],
      mediaDomains: [host],
      sourceRepository: builtInMoonTvSubscriptionUrl,
      customReferer: true,
    ),
  );
}
