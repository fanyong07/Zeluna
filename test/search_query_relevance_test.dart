import 'dart:convert';
import 'package:anime/src/catalog/search_ranking.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Future<List<AnimeSubject>> _decode(
  String keyword,
  List<Map<String, Object?>> rows, {
  SubjectContentType? scope,
}) async {
  final client = MockClient((request) async {
    expect(request.url.queryParameters['query'], keyword);
    expect(request.url.queryParameters['limit'], '60');
    return http.Response.bytes(
      utf8.encode(jsonEncode(rows)),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
  try {
    final repo = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    return await repo.search(keyword, scope: scope);
  } finally {
    client.close();
  }
}

void main() {
  for (final query in ['Ｄａｒｋ', 'dark', 'Ｄ　ＡＲＫ']) {
    test(
      'the complete original remains above a translated prefix ($query)',
      () async {
        final rows = await _decode(query, [
          {'stable_id': 'tmdb:tv:1', 'title': 'Dark Matter'},
          {'stable_id': 'tmdb:tv:2', 'title': '暗黑', 'original_title': 'Dark'},
          {'stable_id': 'tmdb:tv:3', 'title': 'Dark'},
        ]);
        expect(rankSearchSubjects(query, rows).map((s) => s.id), [3, 2, 1]);
      },
    );
  }

  for (final scope in [null, ...SubjectContentType.values]) {
    test(
      'exact aliases survive decoding and scope filtering ($scope)',
      () async {
        final prefix = switch (scope) {
          SubjectContentType.movie => 'tmdb:movie:',
          SubjectContentType.series => 'tmdb:tv:',
          _ => 'bangumi:',
        };
        final rows = await _decode('海贼王', [
          {
            'stable_id': '${prefix}1',
            'title': '海贼王女',
            'aliases': ['海贼王女'],
          },
          {
            'stable_id': '${prefix}2',
            'title': '航海王 第二季',
            'aliases': ['海贼王 第二季'],
          },
          {
            'stable_id': '${prefix}3',
            'title': '航海王',
            'original_title': 'ONE PIECE',
            'aliases': [' 海　贼王 ', null, 42],
            'tags': ['海　贼王', '冒险'],
          },
          {
            'stable_id': '${prefix}4',
            'title': '海贼王',
            'region': '地区甲',
            'date': '1999-01-01',
          },
          {
            'stable_id': '${prefix}5',
            'title': '海贼王',
            'region': '地区乙',
            'date': '2023-01-01',
          },
        ], scope: scope);
        final ranked = rankSearchSubjects('海贼王', rows, scope: scope);
        expect(ranked.map((s) => s.id), [4, 5, 3, 1, 2]);
        final alias = rows[2];
        expect(alias.tags.map((t) => t.name), ['冒险']);
        expect(jsonEncode(alias), isNot(contains('海　贼王')));
        expect(
          rankSearchSubjects('海贼王', [
            rows[0],
            alias.copyWith(status: '完结'),
          ]).first.id,
          3,
        );
        expect(rankSearchSubjects('海贼王 第二季', rows).first.id, 2);
      },
    );
  }

  test(
    'isolated response aliases cannot leak between remakes or later searches',
    () async {
      final rows = await _decode('Ｓｉｇｎａｌ', [
        {'stable_id': 'tmdb:tv:1', 'title': 'Signal 2'},
        {
          'stable_id': 'tmdb:tv:2',
          'title': '信号',
          'region': '韩国',
          'aliases': ['Signal'],
        },
        {
          'stable_id': 'tmdb:tv:3',
          'title': '信号',
          'region': '日本',
          'aliases': ['Signal JP'],
        },
        {'stable_id': 'tmdb:tv:4', 'title': '不同片', 'aliases': 'Signal'},
      ]);
      expect(rankSearchSubjects('Ｓｉｇｎａｌ', rows).map((s) => s.id), [2, 1, 3, 4]);
      expect(rankSearchSubjects('Signal JP', rows).first.id, 3);
      final later = await _decode('Signal', [
        {'stable_id': 'tmdb:tv:2', 'title': '信号'},
      ]);
      expect(searchMatchScore('Signal', later.first), 0);
    },
  );

  test(
    'multi-season suffixes, standalone numbers and specials stay distinct',
    () async {
      final rows = await _decode('大海', [
        for (final (i, title) in [
          '大海2',
          '大海 2 特别篇',
          '大海',
          '大海 2024',
          '大海 第二季',
        ].indexed)
          {'stable_id': 'tmdb:tv:${i + 1}', 'title': title},
      ]);
      for (final item in rows) {
        expect(rankSearchSubjects(item.title, rows).first.id, item.id);
      }
    },
  );
}
