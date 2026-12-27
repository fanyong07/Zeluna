import 'dart:convert';

import 'package:anime/src/data/danmaku_repository.dart';
import 'package:anime/src/data/external_service_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _settings = ExternalServiceSettings();
final _series = AnimeSubject.fromJson({
  'id': 17,
  'title': '星海',
  'platform': 'TV',
  'totalEpisodes': 12,
});

AnimeEpisode _episode(
  int number, {
  String title = '',
  int? season,
  int? local,
}) => AnimeEpisode(
  id: number,
  subjectId: _series.id,
  number: number,
  title: title,
  airdate: null,
  duration: '',
  description: '',
  seasonNumber: season,
  seasonEpisodeNumber: local,
);

typedef _Row = Map<String, Object?>;

_Row _row(String label, int cid, {String? short, String? name}) => {
  'title': label,
  'cid': cid,
  'aid': cid + 900,
  'short_title': ?short,
  'long_title': ?name,
};

_Row _show(int id, String title, [String? original]) => {
  'season_id': id,
  'title': title,
  'org_title': ?original,
};

http.Response _json(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);

// Only the two remote services are fake. Match through the actual timeline,
// preview and subtitle APIs. A wrong CID appears in all three returned values.
class _Catalog {
  _Catalog(this.episodes, {this.search, this.detail, this.searchEnvelope}) {
    final client = MockClient(_respond);
    timeline = DanmakuRepository(
      client: client,
      officialClient: MockClient((_) async => _json({'comments': []})),
    );
    addTearDown(timeline.close);
    services = ExternalServiceRepository(client: client);
  }

  final Map<int, List<Object?>> episodes;
  final List<_Row>? search;
  final _Row? detail;
  final _Row? searchEnvelope;
  late final DanmakuRepository timeline;
  late final ExternalServiceRepository services;
  final reads = <int>[];
  final calls = <String>[];

  Future<http.Response> _respond(http.Request request) async {
    calls.add(request.url.path);
    final args = request.url.queryParameters;
    switch (request.url.path) {
      case '/x/web-interface/nav':
        return _json({'code': -101});
      case '/x/web-interface/search/type':
      case '/x/web-interface/wbi/search/type':
        return _json(
          searchEnvelope ??
              {
                'code': 0,
                'data': {
                  'result': search ?? [_show(1, _series.title)],
                },
              },
        );
      case '/pgc/view/web/season':
        final id = int.parse(args['season_id']!);
        return _json({
          'code': 0,
          'result': {'season_id': id, 'episodes': episodes[id], ...?detail},
        });
      case '/x/v1/dm/list.so':
        reads.add(int.parse(args['oid']!));
        return http.Response(
          '<i><d p="1,1,25,16777215,0,0,u,7">${args['oid']}</d></i>',
          200,
        );
      case '/x/player/v2':
        reads.add(int.parse(args['cid']!));
        return _json({
          'data': {
            'subtitle': {
              'subtitles': [
                {
                  'lan': 'zh-CN',
                  'subtitle_url': '//example.invalid/${args['cid']}.json',
                },
              ],
            },
          },
        });
      default:
        throw StateError(request.url.path);
    }
  }

  Future<void> expectMatch(
    AnimeEpisode episode,
    int? cid, {
    AnimeSubject? subject,
  }) async {
    final target = subject ?? _series;
    final live = await timeline.timelineForEpisode(target, episode, _settings);
    final preview = await services.matchDanmaku(target, episode, _settings);
    final tracks = await services.searchSubtitles(target, episode, _settings);
    expect((
      live.comments.singleOrNull?.text,
      preview.single.available ? preview.single.episodeId : null,
      tracks.single.available ? tracks.single.fileName : null,
    ), cid == null ? (null, null, null) : ('$cid', '$cid', '$cid.json'));
  }
}

Iterable<List<_Row>> _permutations(List<_Row> rows) sync* {
  if (rows.isEmpty) {
    yield [];
    return;
  }
  for (final row in rows) {
    for (final tail in _permutations(
      rows.where((r) => !identical(r, row)).toList(),
    )) {
      yield [row, ...tail];
    }
  }
}

void main() {
  test('all 120 catalogue orders request only the identified media', () async {
    var checked = 0;
    Future<void> scenario(
      String name,
      Map<int, List<_Row>> table,
      AnimeEpisode ep,
      int? expected, {
      List<_Row>? search,
    }) async {
      final catalog = _Catalog(table, search: search);
      await catalog.expectMatch(ep, expected);
      expect(
        catalog.reads,
        expected == null ? isEmpty : [expected, expected, expected],
        reason: '$name case $checked',
      );
      checked++;
    }

    for (final rows in _permutations([
      _row('1', 1),
      _row('3', 3),
      _row('4', 4),
      _row('5', 5),
    ])) {
      await scenario('gap', {1: rows}, _episode(2), null);
    }
    for (final rows in _permutations([
      _row('SP2', 32, short: '2'),
      _row('2.5', 25),
      _row('2', 42, name: '预告'),
      _row('2', 22),
    ])) {
      await scenario('mixed', {1: rows}, _episode(2), 22);
      await scenario('special', {1: rows}, _episode(2, title: 'SP2'), 32);
    }
    for (final rows in _permutations([
      _row('01', 1),
      _row('2', 2),
      _row('3', 3),
      _row('10', 10),
    ])) {
      await scenario('ordinary', {1: rows}, _episode(2), 2);
    }
    for (final hits in _permutations([
      _show(99, '其他作品'),
      _show(10, '星海'),
      _show(11, '星海 第一季'),
      _show(12, '星海 第二季'),
    ])) {
      await scenario(
        'season',
        {
          for (final id in [10, 11, 12, 99]) id: [_row('2', id * 10 + 2)],
        },
        _episode(27, season: 2, local: 2),
        122,
        search: hits,
      );
    }
    expect(checked, 120);
  });

  test(
    'standalone episode lookup keeps supporting transport callbacks',
    () async {
      final match = await resolveBilibiliEpisode(
        _series,
        _episode(1),
        [_show(1, '星海')],
        (_) async => _json({
          'code': 0,
          'result': {
            'season_id': 1,
            'episodes': [_row('1', 991)],
          },
        }),
      );
      expect(match?.cid, 991);
    },
  );

  test(
    'parallel subtitle and danmaku reads share the public page, never the selected episode',
    () async {
      final catalog = _Catalog({
        1: [_row('1', 101), _row('2', 102)],
      });
      final results = await (
        catalog.services.searchSubtitles(_series, _episode(1), _settings),
        catalog.services.matchDanmaku(_series, _episode(2), _settings),
        catalog.services.matchDanmaku(_series, _episode(1), _settings),
      ).wait;
      expect(results.$1.single.fileName, '101.json');
      expect(results.$2.single.episodeId, '102');
      expect(results.$3.single.episodeId, '101');
      int count(String path) =>
          catalog.calls.where((item) => item == path).length;
      expect(count('/x/web-interface/search/type'), 1);
      expect(count('/pgc/view/web/season'), 1);
      await catalog.services.matchDanmaku(_series, _episode(1), _settings);
      expect(count('/pgc/view/web/season'), 2);
    },
  );

  test(
    'split broadcast catalogs can be numbered absolutely or locally',
    () async {
      final subject = AnimeSubject.fromJson({
        ..._series.toJson(),
        'title': '星海 第2部分',
        'totalEpisodes': 13,
      });
      for (final start in [1, 13]) {
        for (final number in [13, 18, 25]) {
          final rows = [
            for (var i = 0; i < 13; i++) _row('${i + start}', 213 + i),
          ];
          await _Catalog({2: rows}, search: [_show(2, '星海 第2部分')]).expectMatch(
            _episode(number, local: number - 12),
            200 + number,
            subject: subject,
          );
        }
      }
      await _Catalog(
        {
          2: [_row('13', 213)],
        },
        search: [_show(2, '星海 第2部分')],
      ).expectMatch(_episode(25, local: 13), null, subject: subject);
    },
  );

  test(
    'wide and decorated numeric fields must agree before a CID lookup',
    () async {
      final ep = _episode(27, season: 2, local: 2);
      for (final title in ['２', '第２話', 'EP2', '2.0']) {
        await _Catalog(
          {
            1: [_row(title, 202, short: '３')],
          },
          search: [_show(1, '星海 第二季')],
        ).expectMatch(ep, null);
        await _Catalog(
          {
            1: [_row(title, 202, short: '２７')],
          },
          search: [_show(1, '星海 第二季')],
        ).expectMatch(ep, 202);
      }
      await _Catalog(
        {
          1: [_row('S01E02', 102, short: '27')],
        },
        search: [_show(1, '星海 第二季')],
      ).expectMatch(ep, null);
    },
  );

  test(
    'conflicting target seasons do not pick the first translation',
    () async {
      final subject = AnimeSubject.fromJson({
        ..._series.toJson(),
        'title': '星海 第二季',
        'originalTitle': 'Galaxy Season 3',
      });
      await _Catalog(
        {
          1: [_row('2', 202)],
        },
        search: [_show(1, '星海 第二季')],
      ).expectMatch(_episode(2), null, subject: subject);
      await _Catalog(
        {
          1: [_row('2', 202)],
        },
        search: [_show(1, '星海 第二季')],
      ).expectMatch(_episode(27, season: 2, local: 2, title: 'S03E02'), null);
    },
  );

  test('a split broadcast is independent of season and translation', () async {
    final subject = AnimeSubject.fromJson({
      ..._series.toJson(),
      'title': '星海 第2部分',
      'originalTitle': 'Galaxy',
      'totalEpisodes': 13,
    });
    final ep = _episode(18, local: 6);
    for (final suffix in ['第2部分', '第２クール', 'Part 2', 'Cour 2']) {
      await _Catalog(
        {
          2: [_row('6', 206)],
        },
        search: [
          _show(1, '星海 第二季', 'Galaxy'),
          _show(2, '星海 $suffix', 'Galaxy'),
          _show(3, '星海 第1部分', 'Galaxy'),
        ],
      ).expectMatch(ep, 206, subject: subject);
    }
    await _Catalog(
      {
        1: [_row('18', 118)],
      },
      search: [_show(1, '星海 第1部分', 'Galaxy')],
    ).expectMatch(ep, null, subject: subject);
    await _Catalog(
      {
        2: [_row('6', 206)],
      },
      search: [_show(2, '星海 第2部分')],
      detail: {'title': '星海 第1部分', 'org_title': 'Galaxy'},
    ).expectMatch(ep, null, subject: subject);
    await _Catalog(
      {
        1: [_row('18', 118)],
      },
      search: [_show(1, '星海', 'Galaxy')],
    ).expectMatch(ep, 118, subject: subject);
  });

  test('missing middle episode never borrows the following episode', () async {
    final catalog = _Catalog({
      1: [_row('1', 101), _row('3', 103)],
    });
    await catalog.expectMatch(_episode(2), null);
  });

  test(
    'numbered specials, trailers, compilations and fractional extras are not main episodes',
    () async {
      final rows = [
        _row('2.5', 25),
        _row('SP2', 32, short: '2'),
        _row('2', 42, name: '预告'),
        _row('2', 52, name: '全集'),
        _row('正片', 22, short: '第 ２ 话'),
      ];
      for (final order in [rows, rows.reversed.toList()]) {
        final catalog = _Catalog({1: order});
        await catalog.expectMatch(_episode(2), 22);
        await catalog.expectMatch(_episode(2, title: '特别篇 2'), 32);
      }
    },
  );

  test(
    'the requested season wins over an empty original and a bare series title in either order',
    () async {
      final shows = [
        _show(99, '其他作品'),
        _show(10, '星海'),
        _show(11, '<em>星海</em> 第一季'),
        _show(12, '星海 第二季'),
      ];
      for (final order in [shows, shows.reversed.toList()]) {
        final catalog = _Catalog({
          for (final id in [10, 11, 12, 99]) id: [_row('2', id * 10 + 2)],
        }, search: order);
        await catalog.expectMatch(_episode(27, season: 2, local: 2), 122);
      }
    },
  );

  test(
    'season-local numbers require season evidence; the same ordinal can have a different meaning',
    () async {
      final episode = _episode(27, season: 2, local: 2);
      final rows = [_row('27', 227), _row('2', 202)];
      await _Catalog(
        {1: rows},
        search: [_show(1, '星海 S02')],
      ).expectMatch(episode, 202);
      await _Catalog(
        {1: rows},
        detail: {'title': '星海 第二季'},
      ).expectMatch(episode, 202);
      await _Catalog({1: rows}).expectMatch(episode, 227);
      await _Catalog({
        1: [_row('2', 102)],
      }).expectMatch(episode, null);
      await _Catalog({
        1: [_row('S02E02', 202)],
      }).expectMatch(episode, 202);
    },
  );

  test(
    'the season response cannot silently redirect to another season or provider ID',
    () async {
      for (final detail in [
        {'title': '星海 第一季'},
        {'org_title': '星海 Season 3'},
        {'season_id': 9},
        {'season_id': 0},
        {'title': '其他作品 第二季'},
      ]) {
        final catalog = _Catalog(
          {
            1: [_row('1', 11)],
          },
          search: [_show(1, '星海 第2季')],
          detail: detail,
        );
        await catalog.expectMatch(_episode(13, season: 2, local: 1), null);
      }
    },
  );

  test(
    'only films can use an unnumbered main feature, never a trailer or compilation',
    () async {
      final film = AnimeSubject.fromJson({
        ..._series.toJson(),
        'platform': '电影',
        'totalEpisodes': 1,
      });
      final trailer = _row('预告', 12);
      final feature = _row('正片', 13);
      final compilation = _row('全集', 14);
      final episode = _episode(1);
      for (final rows in [
        [trailer, feature, compilation],
        [feature, trailer],
        [feature],
      ]) {
        await _Catalog({1: rows}).expectMatch(episode, 13, subject: film);
      }
      for (final rows in [
        [trailer],
        [compilation],
        [feature, _row('正片', 15)],
        [_row('SP1', 19)],
        [_row('2.5', 25)],
      ]) {
        await _Catalog({1: rows}).expectMatch(episode, null, subject: film);
      }
      await _Catalog({
        1: [feature],
      }).expectMatch(episode, null);
    },
  );

  test(
    'do not truncate fractional labels, IDs or trust a misleading short title',
    () async {
      for (final wrong in [
        _row('2.5', 25, short: '2'),
        _row('第2.5话', 26, short: '第2集'),
        _row('2', 22)..['cid'] = 22.9,
        _row('PV2', 29, short: '2'),
      ]) {
        await _Catalog({
          1: [wrong],
        }).expectMatch(_episode(2), null);
      }
      await _Catalog({
        1: [_row('2.0', 22)],
      }).expectMatch(_episode(2), 22);
    },
  );

  test(
    'full-width sequel names and localized edition suffixes retain the series identity',
    () async {
      final subject = AnimeSubject.fromJson({
        ..._series.toJson(),
        'title': '星海 第二季',
        'originalTitle': 'Galaxy 第２期',
      });
      final catalog = _Catalog(
        {
          1: [_row('第2集', 202)],
        },
        search: [_show(1, '<em>星海</em> 第２季（中文配音）', 'Galaxy Season 2')],
        detail: {'title': '星海 第2季（中文配音）'},
      );
      await catalog.expectMatch(_episode(2), 202, subject: subject);
    },
  );

  test(
    'duplicate identical IDs are harmless, different matches are ambiguous regardless of order',
    () async {
      final a = _row('1', 11), b = _row('1', 22);
      final first = _show(1, '星海'), second = _show(2, '星海');
      await _Catalog(
        {
          1: [a, a],
        },
        search: [first, first],
      ).expectMatch(_episode(1), 11);
      for (final order in [
        [a, b],
        [b, a],
      ]) {
        await _Catalog({1: order}).expectMatch(_episode(1), null);
      }
      for (final hits in [
        [first, second],
        [second, first],
        [_show(1, '星海外传')],
        [_show(1, '完全不同', '')],
      ]) {
        await _Catalog({
          1: [a],
          2: [b],
        }, search: hits).expectMatch(_episode(1), null);
      }
    },
  );

  test(
    'rejected or malformed search payloads cannot attach stale tracks',
    () async {
      for (final reply in [
        {
          'code': -412,
          'data': {
            'result': [_show(1, '星海')],
          },
        },
        {'code': 0, 'data': false},
        {
          'code': 0,
          'data': {
            'result': [false, null],
          },
        },
      ]) {
        await _Catalog({
          1: [_row('1', 11)],
        }, searchEnvelope: reply).expectMatch(_episode(1), null);
      }
    },
  );

  test(
    'manual season and number override automatic season inference but never switch to a special',
    () async {
      final catalog = _Catalog(
        {
          77: [_row('SP4', 40), _row('4', 44), _row('S03E01', 41)],
        },
        detail: {'title': '另一个名字 第三季'},
      );
      Future<String?> load(int number) async {
        final result = await catalog.timeline.loadManualTimeline(
          subject: _series,
          episode: _episode(27, season: 2, local: 2),
          settings: _settings,
          keyword: '手动',
          bilibiliSeasonId: 77,
          episodeNumber: number,
        );
        return result.comments.singleOrNull?.text;
      }

      expect(await load(4), '44');
      expect(await load(2), isNull);
      expect(await load(1), '41');
    },
  );

  test(
    'same ordinal in simultaneous and cached seasons keeps two timelines',
    () async {
      final catalog = _Catalog(
        {
          1: [_row('1', 11)],
          2: [_row('1', 21)],
        },
        search: [_show(1, '星海 第一季'), _show(2, '星海 第二季')],
      );
      Future<String> load(int season) async =>
          (await catalog.timeline.timelineForEpisode(
            _series,
            _episode(1, season: season),
            _settings,
          )).comments.single.text;
      expect(await Future.wait([load(1), load(2)]), ['11', '21']);
      expect(await Future.wait([load(2), load(1)]), ['21', '11']);
    },
  );

  test(
    'a part-local number by itself does not prove the season in a bare catalog',
    () async {
      final episode = _episode(27, local: 2);
      await _Catalog({
        1: [_row('2', 12)],
      }).expectMatch(episode, null);
      await _Catalog({
        1: [_row('27', 127)],
      }).expectMatch(episode, 127);
    },
  );

  test(
    'paired numeric fields may describe the same episode, unrelated ordinals remain ambiguous',
    () async {
      final ep = _episode(27, season: 2, local: 2);
      for (final fields in [('27', '2'), ('2', '27')]) {
        final catalog = _Catalog(
          {
            1: [_row(fields.$1, 202, short: fields.$2)],
          },
          search: [_show(1, '星海 第二季')],
        );
        await catalog.expectMatch(ep, 202);
      }
      await _Catalog(
        {
          1: [_row('2', 203, short: '3')],
        },
        search: [_show(1, '星海 第二季')],
      ).expectMatch(ep, null);
    },
  );

  test('conflicting seasons attached to one search ID are not proof', () async {
    final names = [_show(1, '星海 第1季'), _show(1, '星海 第2季')];
    for (final hits in [names, names.reversed.toList()]) {
      final catalog = _Catalog({
        1: [_row('2', 12)],
      }, search: hits);
      await catalog.expectMatch(_episode(2, season: 2), null);
    }
  });

  test(
    'an explicit episode season label is not implicitly season one',
    () async {
      final catalog = _Catalog(
        {
          1: [_row('2', 12)],
          2: [_row('2', 22)],
        },
        search: [_show(1, '星海 第一季'), _show(2, '星海 第二季')],
      );
      await catalog.expectMatch(_episode(2, title: 'S02E02'), 22);
    },
  );
}
