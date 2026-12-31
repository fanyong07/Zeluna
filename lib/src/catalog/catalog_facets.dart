import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import 'content_visibility.dart';

// These are shortcuts into the community tag index. Users can also submit
// an exact tag that has never appeared in their home recommendations.
const _bangumi = {
  '常用': '校园 青春 日常 治愈 乐队 搞笑 战斗 恋爱 热血 异世界 百合 后宫 萌 催泪 纯爱 穿越 推理 成长 友情 童年',
  '原作':
      '原创 漫画改 轻小说改 游戏改 小说改 漫改 轻改 GAL改 视觉小说改 手游改 四格漫画改 四格改 网文改 媒体组合 续作 重制 总集篇 改编 同人',
  '形式':
      'TV WEB OVA OAD ONA SP 特别篇 泡面番 短片 短篇 单元剧 PV MV CM 3D CG 2D 手绘 水墨 定格动画 独立动画 实验动画',
  '故事与设定':
      '奇幻 科幻 魔法 冒险 悬疑 惊悚 恐怖 动作 喜剧 剧情 爱情 历史 战争 军事 机战 萝卜 武侠 仙侠 神话 怪谈 灵异 妖怪 吸血鬼 超能力 魔法少女 变身 特摄 侦探 犯罪 智斗 大逃杀 生存 末世 末日 丧尸 反乌托邦 赛博朋克 蒸汽朋克 太空 宇宙 未来 时间旅行 时间循环 平行世界 转生 重生 游戏 VR 龙傲天 复仇 公路 旅行 群像 冒险者',
  '生活与情感':
      '社团 亲情 家庭 都市 乡村 职场 打工 美食 料理 露营 田园 农业 医疗 科普 动物 猫 宠物 少年 少女 少年向 少女向 女性向 子供向 儿童 轻百合 BL GL 乙女向 逆后宫 恋爱喜剧 青梅竹马 三角恋 多角恋 同居 失忆 离别 初恋',
  '风格':
      '温馨 温情 欢乐 轻松 浪漫 感动 励志 热血 青春 不良 吐槽 恶搞 沙雕 无厘头 玩梗 黑色幽默 电波 意识流 文艺 哲学 社会 讽刺 心理 致郁 黑暗 现实 残酷 猎奇 血腥 作画 演出 神作 经典 冷门',
  '运动与舞台':
      '音乐 偶像 古典 钢琴 吉他 摇滚 吹奏乐 歌舞 舞蹈 演艺圈 戏剧 运动 竞技 体育 篮球 足球 棒球 排球 网球 乒乓球 羽毛球 游泳 滑冰 自行车 赛车 拳击 武术 围棋 将棋 麻将 电竞',
  '地区与系列':
      '日本 中国 国产 国创 国漫 欧美 美国 英国 法国 韩国 香港 台湾 高达 Fate Type-Moon key 芳文社 东方 宝可梦 数码宝贝 名侦探柯南 龙珠 新世纪福音战士 哆啦A梦 鲁邦三世 吉卜力 迪士尼 皮克斯',
  '动画制作':
      '京阿尼 京都动画 A-1Pictures J.C.STAFF MADHouse SUNRISE BONES P.A.WORKS MAPPA SHAFT 动画工房 CloverWorks ufotable WITSTUDIO TRIGGER Production.I.G GAINAX 龙之子 东映动画 东映 新锐动画 WHITEFOX 8bit SILVERLINK. LIDENFILMS Brain’sBase GONZO StudioDEEN CygamesPictures ScienceSARU Orange 小丑社 国产动画 上海美术电影制片厂 绘梦',
  '主创与声优':
      '新房昭之 宫崎骏 虚渊玄 新海诚 今敏 细田守 汤浅政明 押井守 庵野秀明 高畑勋 山田尚子 渡边信一郎 几原邦彦 水岛努 石原立也 冈田麿里 麻枝准 菅野洋子 梶浦由记 泽野弘之 久石让 花泽香菜 神谷浩史 早见沙织 钉宫理惠 悠木碧 宫野真守 坂本真绫 杉田智和',
  '其他标签': '里番 肉番 卖肉 工口 福利番 僧侣档 R18 成人向 Hentai',
};

// Exact labels accepted by the discovery API's translated keyword index.
const _screen = {
  '故事与设定': '成长 友情 校园 时间旅行 时间循环 平行世界 太空 外星人 人工智能 机器人 赛博朋克 末世 丧尸 超能力 超级英雄 魔法',
  '生活与冒险': '家庭关系 公路 生存 职场 体育 武术 黑色幽默',
  '悬疑与犯罪': '复仇 侦探 间谍 法庭 连环杀手',
  '改编': '真实事件改编 小说改编 漫画改编 游戏改编',
  '其他标签': '情色',
};

const maxCatalogTags = 4; // two more slots are reserved for genre and country
const theatricalTags = {'剧场版', '劇場版', '动画电影', '動畫電影'};
final _invalidTag = RegExp(
  r'^[+-]|[\x00-\x1f\x7f\u200b-\u200f\u2060\ufeff]|://',
);
final _dateTag = RegExp(r'^(19|20)\d\d(?:年(?:\d{1,2}月)?)?$');

bool validCatalogTag(String tag, ContentVisibility visibility) =>
    tag.isNotEmpty &&
    tag.trim() == tag &&
    tag != '全部' &&
    tag.runes.length <= 32 &&
    !_invalidTag.hasMatch(tag) &&
    visibility.allowsFacet(tag);

/// The home tag cloud mixes all media. Only borrow label suggestions from
/// actual visible anime cards, including those loaded beyond the first page.
Iterable<String> bangumiCommunityTags(
  Iterable<AnimeSubject> subjects,
  ContentVisibility visibility,
) sync* {
  final seen = <String>{};
  for (final subject in subjects) {
    if (subject.source.split(':').first != 'bangumi' ||
        subjectContentTypeOf(subject) != SubjectContentType.anime ||
        !visibility.allows(subject)) {
      continue;
    }
    for (final tag in subject.tags) {
      final value = tag.name.trim();
      if (seen.add(value.toLowerCase())) yield value;
    }
  }
}

Map<String, List<String>> catalogTagGroups({
  required bool bangumi,
  required ContentVisibility visibility,
  Iterable<String> suggestions = const [],
}) {
  final seen = <String>{};
  final result = <String, List<String>>{};
  void add(String group, Iterable<String> items) {
    final tags = <String>[];
    for (final value in items) {
      final tag = value.trim();
      if (!theatricalTags.contains(tag) &&
          !_dateTag.hasMatch(tag) &&
          validCatalogTag(tag, visibility) &&
          seen.add(tag.toLowerCase())) {
        tags.add(tag);
      }
    }
    if (tags.isNotEmpty) result[group] = tags;
  }

  for (final entry in (bangumi ? _bangumi : _screen).entries) {
    add(entry.key, entry.value.split(' '));
  }
  if (bangumi) add('片库中更多标签', suggestions);
  return result;
}
