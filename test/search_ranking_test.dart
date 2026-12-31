import 'package:anime/src/catalog/search_ranking.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';

AnimeSubject _subject(
  int id,
  String title, {
  String original = '',
  String source = 'bangumi',
  String platform = 'TV',
}) {
  return AnimeSubject(
    id: id,
    title: title,
    originalTitle: original,
    summary: '',
    coverUrl: null,
    bannerUrl: null,
    date: '2026-01-01',
    platform: platform,
    language: '日语',
    region: '日本',
    status: '',
    categories: const [],
    tags: const [],
    totalEpisodes: 12,
    source: source,
  );
}

void main() {
  test(
    'film previews filter before the top six and preserve the all-media search',
    () {
      final live = List.generate(
        8,
        (i) => _subject(i + 1, '相同片名 $i', source: 'tmdb:movie', platform: '电影'),
      );
      final animated = _subject(93, '相同片名 动画电影', platform: '剧场版');
      final items = [...live, animated];
      final feed = AnimeHomeFeed(
        hero: live.first,
        recent: items,
        recommended: const [],
        index: const [],
        categories: const [],
        tags: const [],
      );
      final preview = previewSearchSubjects(
        '相同片名',
        feed,
        scope: SubjectContentType.movie,
        movieScope: CatalogMovieScope.animation,
      );
      expect(preview.single.id, 93);
      expect(
        rankSearchSubjects(
          '相同片名',
          items,
          scope: SubjectContentType.movie,
          movieScope: CatalogMovieScope.regular,
        ),
        live,
      );
      expect(rankSearchSubjects('相同片名', items), hasLength(9));
    },
  );

  test('精确命中排在前缀与包含之前', () {
    final ranked = rankSearchSubjects('孤独摇滚', [
      _subject(1, '不孤独摇滚的日常'),
      _subject(2, '孤独摇滚 剧场版'),
      _subject(3, '孤独摇滚'),
    ]);
    expect(ranked.map((item) => item.id).toList(), [3, 2, 1]);
  });

  test('原名命中排在标题模糊匹配之前，全角折叠生效', () {
    final ranked = rankSearchSubjects('fate', [
      _subject(1, '命运之夜', original: 'ＦＡＴＥ／ｓｔａｙ　ｎｉｇｈｔ'),
      _subject(2, '发条特工'),
      _subject(3, 'Fate Zero'),
    ]);
    expect(ranked.first.id, 3);
    expect(ranked[1].id, 1);
  });

  test('同分保持来源顺序（稳定排序）', () {
    final ranked = rankSearchSubjects('测试', [
      _subject(1, '测试甲'),
      _subject(2, '测试乙'),
    ]);
    expect(ranked.map((item) => item.id).toList(), [1, 2]);
  });

  test('分区隔离只保留对应内容类型，tmdb:tv 判定为剧集', () {
    final subjects = [
      _subject(1, '相同关键词', source: 'bangumi'),
      _subject(2, '相同关键词', source: 'tmdb:tv', platform: 'TV'),
      _subject(3, '相同关键词', source: 'tmdb:movie', platform: '电影'),
    ];
    expect(
      rankSearchSubjects(
        '相同关键词',
        subjects,
        scope: SubjectContentType.series,
      ).single.id,
      2,
    );
    expect(
      rankSearchSubjects(
        '相同关键词',
        subjects,
        scope: SubjectContentType.anime,
      ).single.id,
      1,
    );
    expect(
      rankSearchSubjects(
        '相同关键词',
        subjects,
        scope: SubjectContentType.movie,
      ).single.id,
      3,
    );
  });

  test('无命中结果保持在底部而不是被丢弃', () {
    final ranked = rankSearchSubjects('莉可丽丝', [
      _subject(1, '后端认为相关的条目'),
      _subject(2, '莉可丽丝'),
    ]);
    expect(ranked.map((item) => item.id).toList(), [2, 1]);
    expect(ranked, hasLength(2));
  });

  test('片名末尾的全角标点不会让续作排到原片前面', () {
    final rows = [
      _subject(1, '年会不能停！2'),
      _subject(2, '年会不能停！'),
      _subject(3, '年会不能停'),
    ];
    expect(rankSearchSubjects('年会不能停', rows).map((s) => s.id), [3, 2, 1]);
    expect(rankSearchSubjects('年会不能停！2', rows).first.id, 1);
    expect(searchMatchScore('年会不能停', rows[1]), lessThan(900));
    expect(searchMatchScore('年会不能停', _subject(4, '年会！不能停')), 180);
  });

  test('仅在整名一致时兼容汉字与阿拉伯数字的编号', () {
    final rows = [
      _subject(1, '九号秘事之黑帷背后'),
      _subject(2, '9号秘事'),
      _subject(3, '19号秘事'),
      _subject(4, '9号秘事 第二季'),
    ];
    expect(rankSearchSubjects('九号秘事', rows).map((s) => s.id), [2, 1, 3, 4]);
    expect(
      rankSearchSubjects('９号秘事', [
        _subject(5, '9号秘事前传'),
        _subject(6, '九号秘事'),
      ]).first.id,
      6,
    );
    expect(searchMatchScore('一一', _subject(7, '11')), 0);
    expect(searchMatchScore('一拳超人', _subject(8, '1拳超人')), 0);
    expect(searchMatchScore('四号门', _subject(9, '十四号门')), lessThan(850));
  });

  test('两个分散汉字不能挤走来源返回的外文片名，连续命中仍在前面', () {
    final rows = [
      _subject(1, '千古风流人物'),
      _subject(2, 'Slow Horses'),
      _subject(3, '潮流合伙人'),
      _subject(4, '流砂上的恋人'),
    ];
    expect(rankSearchSubjects('流人', rows).map((s) => s.id), [1, 2, 3, 4]);
    expect(
      rankSearchSubjects('流人', [
        ...rows,
        _subject(5, '流人 第二季'),
      ]).map((s) => s.id),
      [5, 1, 3, 4, 2],
    );
    expect(searchMatchScore('流人', rows[1]), 0);
    expect(searchMatchScore('机智医生生活', _subject(6, '机智的医生生活')), 180);
    expect(searchMatchScore('fp', _subject(7, 'Fate Project')), 180);
  });
}
