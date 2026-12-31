import 'package:anime/src/catalog/catalog_facets.dart';
import 'package:anime/src/catalog/content_visibility.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'extra shortcuts come from visible Bangumi series, never mixed home tags',
    () {
      AnimeSubject item(
        int id,
        String tag, {
        String source = 'bangumi',
        String platform = 'TV',
        bool restricted = false,
      }) => AnimeSubject.fromJson({
        'id': id,
        'title': 'test $id',
        'platform': platform,
        'source': source,
        'tags': [
          {'name': tag},
        ],
        'restrictedContent': restricted,
      });
      final fixtures = [
        item(1, '室内乐社'),
        item(2, '课后合奏'),
        item(3, '商业院线', platform: '剧场版'),
        item(4, '英剧', source: 'tmdb:tv:4'),
        item(5, '不可见条目的普通标签', restricted: true),
      ];
      expect(bangumiCommunityTags(fixtures, ContentVisibility()), [
        '室内乐社',
        '课后合奏',
      ]);
    },
  );

  test('compiled and community tags obey the same switch and input limits', () {
    List<String> displayed(bool enabled) => catalogTagGroups(
      bangumi: true,
      visibility: ContentVisibility(showRestricted: enabled),
      suggestions: [
        '  合奏  ',
        '合奏',
        '  ',
        '校园',
        'りんご',
        '里番',
        'Ｒ－１８',
        '-幻想',
        'https://not-a-tag.invalid',
        'a' * 33,
        'a\nb',
        '2024年4月',
        '2021',
        '剧场版',
      ],
    ).values.expand((group) => group).toList();
    final normal = displayed(false);
    expect(
      normal,
      containsAll([
        '合奏',
        'りんご',
        '校园',
        '漫画改',
        '原创',
        'TV',
        'OVA',
        'WEB',
        '京阿尼',
        '新房昭之',
        '热血',
        '异世界',
      ]),
    );
    expect(normal, hasLength(normal.toSet().length));
    expect(normal.length, greaterThan(130));
    for (final tag in [
      '里番',
      '肉番',
      '卖肉',
      '工口',
      'Ｒ－１８',
      '-幻想',
      'a' * 33,
      'a\nb',
      '2024年4月',
      '2021',
      '剧场版',
      'https://not-a-tag.invalid',
    ]) {
      expect(normal, isNot(contains(tag)), reason: tag);
    }
    expect(displayed(true), containsAll(['里番', '肉番', '卖肉', '工口']));
    expect(validCatalogTag('A-1Pictures', ContentVisibility()), isTrue);
    expect(validCatalogTag('Ｒ－１８', ContentVisibility()), isFalse);
  });
  test('the film keyword index has its own constrained vocabulary', () {
    final normal = catalogTagGroups(
      bangumi: false,
      visibility: ContentVisibility(),
      suggestions: ['任意标签', '肉番'],
    );
    final words = normal.values.expand((items) => items);
    expect(words, containsAll(['时间旅行', '平行世界', '成长', '武术', '游戏改编']));
    expect(words, isNot(contains('任意标签')));
    expect(words, isNot(contains('肉番')));
    expect(words, isNot(contains('情色')));
    expect(
      catalogTagGroups(
        bangumi: false,
        visibility: ContentVisibility(showRestricted: true),
      ).values.expand((items) => items),
      contains('情色'),
    );
  });
}
