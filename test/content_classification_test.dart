import 'dart:convert';

import 'package:anime/src/catalog/content_visibility.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'sparse versions are filtered even when the labelled copy is absent',
    () {
      for (final key in [
        'tv:26563',
        'tv:313786',
        'tv:230317',
        'movie:584547',
      ]) {
        final id = int.parse(key.split(':').last);
        final row = AnimeSubject.fromJson({
          'id': id,
          'source': 'tmdb:$key',
          'title': '同名作品',
        });
        final unrelated = AnimeSubject.fromJson({
          'id': id,
          'source': 'bangumi',
          'title': '同名作品',
        });
        expect(ContentVisibility().searchResults([row, unrelated]), [
          unrelated,
        ], reason: key);
      }
    },
  );

  test('a known edition is scoped to its provider and media type', () {
    final policy = ContentVisibility();
    final sparse = AnimeSubject.fromJson({
      'source': 'tmdb:series:45950',
      'id': 45950,
      'title': '同名',
    });
    final movie = AnimeSubject.fromJson({
      'source': 'tmdb:movie:45950',
      'id': 45950,
      'title': '同名',
    });
    final other = AnimeSubject.fromJson({
      'source': 'bangumi',
      'id': 45950,
      'title': '同名',
    });
    expect(policy.searchResults([movie, sparse, other]), [movie, other]);
  });

  test(
    'matching dates and titles do not join a live-action adaptation to animation',
    () {
      final policy = ContentVisibility();
      final animation = AnimeSubject.fromJson({
        'id': 81,
        'title': '同名动画',
        'originalTitle': 'Original',
        'date': '2020-01',
        'animation': true,
        'tags': ['肉番'],
      });
      final tv = AnimeSubject.fromJson({
        'id': 82,
        'title': '正常剧集',
        'originalTitle': 'Original',
        'date': '2020-01',
        'source': 'tmdb:series:82',
        'animation': false,
      });
      expect(policy.searchResults([tv, animation]), [tv]);
    },
  );

  test(
    'a tag-only detail cannot turn into an offline fallback or lose its tag',
    () async {
      final client = MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'stable_id': 'bangumi:120',
              'title': '测试标题',
              'genres': ['里番'],
            }),
          ),
          200,
        ),
      );
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: defaultPlaybackBackendEndpoint,
        client: client,
      );
      final subject = AnimeSubject.fromJson({'id': 120, 'title': '测试标题'});
      await expectLater(
        repository.detail(subject),
        throwsA(isA<RestrictedContentException>()),
      );
    },
  );

  test(
    'provider exclusions give an empty result and no offline fallback',
    () async {
      const raw = {'stable_id': 'bangumi:103', 'adult': true, 'title': '样例'};
      final client = MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(
            jsonEncode(request.url.path.endsWith('/search') ? [raw] : raw),
          ),
          200,
        ),
      );
      addTearDown(client.close);
      final catalog = ZelunaBackendCatalogRepository(
        baseUrl: defaultPlaybackBackendEndpoint,
        client: client,
      );
      expect(await catalog.search('样例'), isEmpty);
      await expectLater(
        catalog.detail(AnimeSubject.fromJson({'id': 103, 'title': '样例'})),
        throwsA(isA<RestrictedContentException>()),
      );
    },
  );

  test(
    'a temporary ID or shared translated title cannot hide another work',
    () {
      final policy = ContentVisibility();
      final hidden = AnimeSubject.fromJson({
        'id': 0,
        'title': '共用片名',
        'originalTitle': 'Same',
        'date': '2024-01-01',
        'tags': ['里番'],
      });
      final unrelated = AnimeSubject.fromJson({'id': 0, 'title': '普通电影'});
      final translated = AnimeSubject.fromJson({
        'id': 8,
        'title': 'Same',
        'source': 'tmdb:series:8',
        'date': '2024-09-01',
      });
      expect(policy.searchResults([hidden, unrelated, translated]), [
        unrelated,
        translated,
      ]);
      final restored = AnimeSubject.fromJson(unrelated.toJson());
      expect(
        policy.searchResults([
          AnimeSubject.fromJson(hidden.toJson()),
          restored,
        ]),
        [restored],
      );
    },
  );

  test(
    'an ordinary title, a plot reference or one weak tag is not a genre',
    () {
      for (final item in [
        {
          'title': '极限特工',
          'aliases': ['xXx'],
        },
        {
          'title': '变态王子与不笑猫。',
          'aliases': ['The HENTAI prince and the stony cat.'],
        },
        {
          'title': '色情男女',
          'genres': ['剧情', '喜剧'],
        },
        {
          'title': '情色小说家',
          'genres': ['剧情'],
        },
        {
          'title': '从成人片到恐怖片',
          'genres': ['纪录'],
        },
        {
          'title': '三级片：香港剥削电影不为人知的故事',
          'genres': ['纪录'],
        },
        {
          'title': '家庭伦理',
          'genres': ['伦理', '家庭'],
        },
        {
          'title': '日常喜剧',
          'tags': ['卖肉', '搞笑', '校园'],
        },
        {
          'title': '黑色幽默剧',
          'tags': ['成人', '欧美', '喜剧'],
        },
        {
          'title': '惊悚动画',
          'tags': ['血腥', '猎奇', 'R18'],
        },
        {'title': '普通剧集', 'originalTitle': 'R-18文学賞 vol.1'},
        {
          'title': '美食故事',
          'tags': ['肉', '料理'],
        },
        {'title': '成人动画的历史', 'summary': '这是一部关于成人动画发展的纪录片。'},
        {'title': '普通故事', 'summary': '主人公辞去成人电影配音的工作，重新开始。'},
        {
          'title': '情色电影拍摄之旅',
          'summary': '有人请导演为下一部成人电影拍摄电影。',
          'genres': ['纪录'],
        },
        {
          'title': '情色电影史',
          'originalTitle': 'A History of Erotic Cinema',
          'categories': ['纪录片'],
        },
        {
          'title': '情色电影幕后',
          'originalTitle': 'Behind Erotic Cinema',
          'tags': ['Documentary'],
        },
        {'title': '喜剧', 'summary': '一个笨拙的摄制组计划拍摄一部色情电影。'},
        {
          'title': '普通故事',
          'tags': ['非里番', '不是肉番', '无卖肉'],
        },
        {
          'title': '牛肉番茄汤',
          'genres': ['纪录片', '美食'],
        },
        {'title': '家里的料理', 'originalTitle': '里番組'},
        {
          'title': '成人动画史',
          'tags': ['成人', '动画', '黑色幽默'],
        },
        {
          'title': '普通故事',
          'tags': ['没有色情内容', '不是成人片'],
        },
        {'title': '剧情调查', 'summary': '本片是一部成人电影行业的纪录片。'},
        {'title': '普通纪录片', 'summary': '导演研究被标注为仅限成人观看的电影。'},
        {
          'title': '成人教育',
          'genres': ['教育', '纪录片'],
        },
        {
          'title': '惊悚动画',
          'tags': ['成人向', '暴力', '血腥'],
        },
        {'title': '生活访谈', 'summary': '这是关于成人片演员职业生涯的访谈。'},
        {
          'title': '极限特工（xXx）',
          'genres': ['动作', '犯罪'],
        },
        {
          'title': '访谈',
          'genres': ['纪录片'],
          'originalTitle': 'Erotica',
          'aliases': ['情色电影纪录片'],
        },
        {
          'title': '不适宜儿童的恐怖片',
          'content_rating': 'R18+',
          'genres': ['恐怖', '血腥'],
        },
        {
          'title': '惊悚连续剧（R18）',
          'tags': ['恐怖', '暴力'],
        },
        {
          'title': '普通剧集',
          'tags': ['无修版', '生肉', '福利', '后宫'],
        },
        {
          'title': '普通故事',
          'tags': ['家庭伦理剧', '伦理道德', '婚姻'],
        },
        {
          'title': '年龄不是分级',
          'rating': 18,
          'tags': ['2018', '18', 'TV-MA'],
        },
        {'title': '一部青春故事', 'summary': '讲述一群18岁以上的年轻人。'},
      ]) {
        expect(
          AnimeSubject.fromJson(item).isRestricted,
          isFalse,
          reason: '${item['title']}',
        );
      }
    },
  );

  test('explicit live action releases use the same boundary as animation', () {
    for (final field in [
      {
        'genres': ['剧情', '情色'],
      },
      {'genres': '剧情 / 情色 / 悬疑'},
      {
        'genres': ['情色剧'],
      },
      {
        'genres': ['成人专区'],
      },
      {
        'tags': ['色情资源'],
      },
      {
        'tags': ['成人动漫'],
      },
      {
        'tags': ['成人写真'],
      },
      {
        'tags': ['エロ動画'],
      },
      {
        'tags': ['Adult Video'],
      },
      {
        'tags': ['Adult Series'],
      },
      {
        'tags': ['Pornographic Film'],
      },
      {
        'tags': ['Hardcore Porn'],
      },
      {
        'tags': ['高H'],
      },
      {
        'tags': ['成人向动画'],
      },
      {
        'tags': ['情色剧集'],
      },
      {'title': '影片【情色专区】'},
      {
        'title': '剧集 [R-18] 特别篇',
        'genres': ['情色', '恐怖'],
      },
      {
        'title': '作品（18禁）',
        'genres': ['悬疑'],
      },
      {'title': '片名【3D同人里番】'},
      {'title': '作品【成 人 影 片】'},
      {'title': '作品［Ｒ－１８］'},
      {'title': '作品【ＡＶ】'},
      {'title': '[Hentai] Title'},
      {'title': '中文剧名', 'originalTitle': '剧集【成人影片】'},
      {'summary': '本剧为一部韩国情色剧。'},
      {
        'genres': ['韩国伦理'],
      },
      {
        'genres': ['色情片'],
      },
      {
        'genres': ['成人影片'],
      },
      {
        'categories': [
          {'name': '香港三級片'},
        ],
      },
      {
        'tags': ['成人视频'],
      },
      {
        'tags': ['Pornography'],
      },
      {
        'tags': ['Erotica'],
      },
      {
        'tags': ['Softcore'],
      },
      {
        'tags': ['风月片'],
      },
      {
        'tags': ['成人视频', '爱情'],
      },
      {'title': '剧集【成人影片】'},
      {'title': '[情色片] 标题'},
      {'title': '剧集 第2季（18禁）'},
      {'summary': '本片是一部情色电影。'},
      {'summary': '这是一部限制级成人影片，仅限成人观看。'},
    ]) {
      for (final source in ['tmdb:series:123', 'tmdb:movie:123']) {
        final row = AnimeSubject.fromJson({'source': source, ...field});
        expect(row.isRestricted, isTrue, reason: '$field');
      }
    }
  });

  test(
    'raw restrictions survive display cleanup, sparse details and storage',
    () async {
      const fields = <Map<String, Object>>[
        {
          'genres': ['动画', '裏番'],
        },
        {
          'genres': [
            {'name': '肉番'},
          ],
        },
        {
          'aliases': ['别名【Ｒ－１８】'],
        },
        {
          'meta_tags': ['成人向け'],
        },
        {'content_rating': 'NC-17'},
        {'age_rating': '18+'},
        {'isAdult': true},
        {'nsfw': 1},
        {'adult': 'true'},
        {
          'tags': ['H'],
        },
        {
          'tags': ['Ecchi'],
        },
        {
          'tags': ['3DHentai'],
        },
        {'summary': '仅限18岁以上观看的成人动画。'},
        {'original_title': '作品（僧侶檔）'},
      ];
      final client = MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(
            jsonEncode([
              for (final (index, extra) in fields.indexed)
                {
                  'stable_id': 'bangumi:${index + 1}',
                  'title': '普通名称 ${index + 1}',
                  ...extra,
                },
            ]),
          ),
          200,
        ),
      );
      addTearDown(client.close);
      final catalog = ZelunaBackendCatalogRepository(
        baseUrl: defaultPlaybackBackendEndpoint,
        client: client,
      );
      final subjects = await catalog.search('名称');
      expect(subjects, hasLength(fields.length));
      for (final (index, row) in subjects.indexed) {
        expect(row.isRestricted, isTrue, reason: '${fields[index]}');
        final copy = row.copyWith(tags: [], categories: [], summary: '');
        expect(copy.toJson(), isNot(contains('searchAliases')));
        expect(
          AnimeSubject.fromJson(copy.toJson()).isRestricted,
          isTrue,
          reason: '${fields[index]}',
        );
      }
    },
  );

  test('old rows are checked without treating weak clues as restrictions', () {
    for (final title in [
      '筋肉番付',
      '蓝色情人节',
      '白色情人梦',
      '爱情色香味',
      '成人礼',
      '连升三级',
      '孤儿的福利',
      '渔港的肉子酱',
      '里世界郊游',
      '后宫之乌',
      '工作细胞',
      '三千里寻母记',
    ]) {
      final row = AnimeSubject.fromJson({
        'title': title,
        'originalTitle': title,
        'adult': 'false',
        'nsfw': 0,
        'summary': '2018 年，一个青年逐渐成长为成人的爱情故事。',
        'tags': [
          for (final tag in [
            'OVA',
            '后宫',
            '恋爱',
            '百合',
            '伦理剧',
            '成年',
            '18集',
            '女性向',
          ])
            {'name': tag},
        ],
      });
      expect(row.isRestricted, isFalse, reason: title);
    }
    for (final field in [
      {'title': '番外【里・番】'},
      {'title': '小剧场 18禁'},
      {
        'tags': ['裡番'],
      },
      {
        'tags': [
          {'name': '卖肉'},
          {'name': '肉'},
        ],
      },
      {
        'tags': [
          {'name': '肉番'},
        ],
      },
      {
        'categories': [
          {'name': '伦理片'},
        ],
      },
      {
        'genres': ['情色'],
      },
      {'is_nsfw': '1'},
      {'title': '作品【Ｒ １８】'},
      {'title': '酒店情色', 'originalTitle': 'Hotel Erotica'},
      {'title': '色情电影', 'originalTitle': 'Blue Movie'},
      {'title': '成人频道'},
    ]) {
      expect(
        AnimeSubject.fromJson(field).isRestricted,
        isTrue,
        reason: '$field',
      );
    }
  });

  test('a short ordinary search is not itself a content category', () {
    final policy = ContentVisibility();
    for (final query in ['H', 'xXx', '成人礼', '后宫', '家庭伦理', '情色小说家', '蓝色情人节']) {
      expect(policy.allowsTerm(query), isTrue, reason: query);
    }
    for (final query in ['成人影片', '3D里番', '肉番', 'Ｒ－１８', '色情资源']) {
      expect(policy.allowsTerm(query), isFalse, reason: query);
    }
  });
}
