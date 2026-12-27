import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('a bare alias cannot outrank the exact broadcast part', () async {
    final visits = await _visits(
      '<a href="/first">星海 第1部分</a>'
      '<a href="/wrong">星海 第二季</a>'
      '<a href="/bare">星海</a>'
      '<a href="/detail">星海 第２クール</a>',
      title: '星海 第2部分',
      original: '星海',
    );
    expect(visits.last, '/detail');
  });

  test(
    'Animeko removes punctuation before taking the first nonempty word',
    () async {
      final visits = await _visits(
        '<a href="/detail">《星海》 新篇</a>',
        title: '《星海》 新篇',
        original: '「星海」 新篇',
      );
      expect(visits, ['星海', '/detail']);
    },
  );

  test(
    'a substring alone never opens the wrong work or its spin-off',
    () async {
      for (final (title, name) in [
        ('重启人生', '回复术士的重启人生（回复术士的重来人生）【日语】'),
        ('星海', '星海外传'),
        ('星海', '星海剧场版'),
        ('星海外传', '星海'),
        ('尚未结束', '没有尚未结束的事'),
      ]) {
        final visits = await _visits(
          '<a href="/wrong">$name</a>',
          title: title,
        );
        expect(visits, isNot(contains('/wrong')), reason: name);
      }
    },
  );
  test(
    'edition labels and alternate complete titles remain eligible',
    () async {
      for (final name in [
        '星海【日语】',
        '星海（国语）',
        '星海 第一季',
        '星海（星之海）',
        '星之海 / 星海',
      ]) {
        expect(
          await _visits('<a href="/real">$name</a>'),
          contains('/real'),
          reason: name,
        );
      }
    },
  );

  test('unusable links cannot mask the first valid exact match', () async {
    final visits = await _visits(
      '<a href="/weak">星海外传</a>'
      '<a href="https://[">星海</a>'
      '<a href="">星海</a>'
      '<a href="detail">星海</a>'
      '<a href="/tie">星海</a>',
    );
    expect(visits, ['星海', '/catalog/detail']);
  });

  test(
    'unrelated malformed rows do not invalidate a usable partial match',
    () async {
      final visits = await _visits(
        '<a href="https://[">无关作品</a>'
        '<a href="/detail">星海 中文版</a>',
      );
      expect(visits, ['星海', '/detail']);
    },
  );

  test('a shared alias cannot open a conflicting named season', () async {
    final visits = await _visits(
      '<a href="/wrong">星海 第三季</a>'
      '<a href="/detail">星海 第二季</a>',
      title: '星海 第2季',
      original: '星海',
    );
    expect(visits, ['星海', '/detail']);
  });

  test('simple XPath retains parent order and exact class matching', () async {
    final visits = await _visits(
      '<div class="item extra"><strong>星海</strong><a href="/extra"></a></div>'
      '<section><div class="item"><strong>星海</strong><a href="/nested"></a></div></section>'
      '<div class="item"><strong>星海</strong><a href="/sibling"></a></div>',
      kazumi: true,
    );
    expect(visits, ['星海', '/sibling']);
  });

  test('nested sparse JSON paths preserve the outer and inner index', () async {
    final visits = await _visits(
      '{"groups":['
      '{"names":["星海","无关"],"ids":[null,"wrong"]},'
      '{"names":[null,"星海"],"ids":["wrong","target"]}]}',
      paths: const AnimekoSubjectJsonPathIndexedConfig(
        selectNames: r'$.groups[*].names[*]',
        selectLinks: r'$.groups[*].ids[*]',
        linkTemplate: '/detail/{value}',
      ),
    );
    expect(visits, ['星海', '/detail/target']);
  });

  test(
    'an invalid earlier link must not change positional episode numbers',
    () async {
      final visits = await _visits(
        '<a href="/detail">星海</a>',
        detail:
            '<a href="https://[">上</a>'
            '<a href="/watch/second">中</a>'
            '<a href="/watch/third">下</a>',
        episodeNumber: 2,
      );
      expect(visits, ['星海', '/detail', '/watch/second']);
    },
  );
}

Future<List<String>> _visits(
  String results, {
  String title = '星海',
  String original = '',
  AnimekoSubjectJsonPathIndexedConfig? paths,
  String detail = '',
  int episodeNumber = 1,
  bool kazumi = false,
}) async {
  const search = 'https://example.com/catalog/search?wd={keyword}';
  final rule = RulePlugin.fromJson({
    'id': 'custom:animeko:search',
    'name': 'Search fixture',
    'source': 'custom',
    'contentType': 'anime',
    'baseUrl': 'https://example.com/',
    'searchUrl': search,
    if (kazumi)
      'kazumi': const KazumiParserConfig(
        searchList: "//div[@class='item']",
        searchName: '//strong',
        searchResult: '//a',
        chapterRoads: '//ul',
        chapterResult: '//li/a',
      ).toJson()
    else
      'animeko': AnimekoWebSelectorConfig(
        searchUrl: search,
        matchVideoUrl: '',
        searchUseOnlyFirstWord: true,
        searchRemoveSpecial: true,
        subjectFormatId: paths == null ? 'a' : 'json-path-indexed',
        subjectJsonPathIndexed:
            paths ?? const AnimekoSubjectJsonPathIndexedConfig(),
        subjectA: const AnimekoSubjectAConfig(selectLists: 'a'),
        channelNoChannel: const AnimekoChannelNoChannelConfig(
          selectEpisodes: 'a',
        ),
        channelFormatId: 'no-channel',
      ).toJson(),
  });
  final visits = <String>[];
  final client = MockClient((request) async {
    final keyword = request.url.queryParameters['wd'];
    visits.add(keyword ?? request.url.path);
    if (request.url.path.startsWith('/watch/')) return http.Response('', 404);
    return http.Response(
      keyword == null ? detail : results,
      200,
      headers: const {'content-type': 'text/html; charset=utf-8'},
    );
  });
  addTearDown(client.close);
  await RulePlaybackResolver(client: client).resolveRule(
    rule: rule,
    subject: AnimeSubject.fromJson({
      'id': 1,
      'title': title,
      'originalTitle': original,
    }),
    episode: AnimeEpisode.fromJson({
      'id': 1,
      'subjectId': 1,
      'number': episodeNumber,
    }),
  );
  return visits;
}
