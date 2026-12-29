import 'dart:convert';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/episode_matching.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Exercise the whole search -> detail -> episode -> media path. A missing
// result is insufficient evidence that no unrelated media was requested.
void main() {
  test('all compound Chinese season numbers through ninety-nine', () {
    const digits = '零一二三四五六七八九';
    for (var n = 1; n <= 99; n++) {
      final tens = n ~/ 10;
      final ones = n % 10;
      final label = [
        if (tens > 1) digits[tens],
        if (tens > 0) '十',
        if (ones > 0) digits[ones],
      ].join();
      expect(seasonNumberInLabel('第 $label 季'), n, reason: label);
    }
    expect(seasonNumberInLabel('第兩十二季'), 22);
    expect(seasonNumberInLabel('S０２E03'), 2);
    expect(seasonNumberInLabel('Season ３２'), 32);
    for (final text in [
      '第十十季',
      '第二十2季',
      '第一二季',
      '第0季',
      '第2部',
      '第2期',
      '第二話',
      '四季',
    ]) {
      expect(seasonNumberInLabel(text), isNull, reason: text);
    }
  });

  test('第2期 as an episode label still means episode two', () {
    final target = AnimeEpisode.fromJson({'number': 2, 'seasonNumber': 1});
    expect(matchingEpisodes(['第2期', '第3期'], target, (label) => label), ['第2期']);
  });

  test('wide episode digits outrank the order of labels', () {
    final target = AnimeEpisode.fromJson({'number': 2, 'seasonNumber': 2});
    expect(matchingEpisodes(['S０２E０２', 'S０２E０１'], target, (label) => label), [
      'S０２E０２',
    ]);
  });

  for (final format in ['json', 'xml']) {
    group('TVBox $format', () {
      for (final candidate in [
        '进击银河 / 番外 第二季',
        '进击银河 / 其他作品 第二季',
        '进击银河 第二季 / 进击银河 第三季',
        '进击银河 第二季 / 其他作品 第一季',
      ]) {
        test(
          'unrelated or conflicting alias cannot lend a season $candidate',
          () async {
            final result = await _resolve(
              format,
              title: candidate,
              season: 2,
              groups: ['第2集\$$_wrong#第3集\$$_wrong'],
            );
            expect(result.paths, isEmpty);
            expect(result.lines.where((l) => l.available), isEmpty);
          },
        );
      }
      test('misleading alias on detail cannot lend a season', () async {
        final result = await _resolve(
          format,
          title: '进击银河',
          detailId: 7,
          detailTitle: '进击银河 / 其他作品 第二季',
          season: 2,
          groups: ['第2集\$$_wrong'],
        );
        expect(result.paths, isEmpty);
        expect(result.lines.where((l) => l.available), isEmpty);
      });
      for (final candidate in ['进击银河 / 番外 第2部分', '进击银河 第3部分 / 进击银河 第2部分']) {
        test(
          'unrelated or conflicting alias cannot lend a part $candidate',
          () async {
            final result = await _resolve(
              format,
              title: candidate,
              partEpisode: 14,
              groups: ['第2集\$$_wrong#第3集\$$_wrong'],
            );
            expect(result.paths, isEmpty);
            expect(result.lines.where((l) => l.available), isEmpty);
          },
        );
      }
      test('matching season and matching part aliases are retained', () async {
        _expectEpisode(
          await _resolve(
            format,
            title: '进击银河 / 进击银河 第二季',
            season: 2,
            groups: ['第2集\$$_right#第3集\$$_wrong'],
          ),
        );
        _expectEpisode(
          await _resolve(
            format,
            title: '进击银河 / 进击银河 第2部分',
            partEpisode: 14,
            groups: ['第2集\$$_right#第3集\$$_wrong'],
          ),
        );
      });
      test(
        'empty middle slot cannot shift third chapter into second',
        () async {
          for (final blank in ['', '   ', '相遇\$']) {
            final result = await _resolve(
              format,
              groups: ['启程\$$_wrong#$blank#终章\$$_wrong'],
            );
            expect(result.paths, isEmpty, reason: blank);
            expect(result.lines.where((l) => l.available), isEmpty);
          }
          _expectEpisode(
            await _resolve(format, groups: ['第3集\$$_wrong##第2集\$$_right']),
          );
        },
      );
      test(
        'a named slot without a URL keeps the existing missing-episode status',
        () async {
          final result = await _resolve(format, groups: [r'第2集$']);
          expect(result.paths, isEmpty);
          expect(result.lines, isNotEmpty);
          expect(
            result.lines.map((line) => line.diagnosticStatus),
            everyElement(PlaybackDiscoveryStatus.matchedNoEpisode),
          );
        },
      );
      test(
        'rejects contradictory season groups before touching media',
        () async {
          _expectEpisode(
            await _resolve(
              format,
              title: '进击银河 第二季',
              season: 2,
              groups: ['第2集\$$_wrong', '第2集\$$_wrong', '第2集\$$_right'],
              groupNames: ['第一季', '第二季 / 第一季', '第二季'],
            ),
          );
        },
      );
      test(
        'an explicit first season cannot borrow S02E02 from the list',
        () async {
          for (final (title, group) in [('进击银河 第一季', '线路'), ('进击银河', '第一季')]) {
            final miss = await _resolve(
              format,
              title: title,
              groupNames: [group],
              groups: ['S02E02\$$_wrong'],
            );
            expect(miss.paths, isEmpty);
            expect(miss.lines.where((line) => line.available), isEmpty);
            _expectEpisode(
              await _resolve(
                format,
                title: title,
                groupNames: [group],
                groups: ['S02E02\$$_wrong#S01E02\$$_right'],
              ),
            );
          }
        },
      );
      test(
        'a labelled group can scope a local chapter without renumbering the work',
        () async {
          _expectEpisode(
            await _resolve(
              format,
              season: 2,
              groups: ['第2集\$$_right#第42集\$$_wrong'],
              groupNames: ['第二季'],
            ),
          );
        },
      );

      test(
        'provider names containing S-numbers preserve absolute numbering',
        () async {
          for (final name in ['备用S2', 'VIP S1', 'm3u8-s1', '线路S1']) {
            _expectEpisode(
              await _resolve(
                format,
                season: 2,
                groups: ['第2集\$$_wrong#第42集\$$_right'],
                groupNames: [name],
              ),
            );
          }
        },
      );

      test('split catalog proves which episode 13 before probing', () async {
        for (final start in [1, 13]) {
          for (final n in [13, 18, 25]) {
            final success = await _resolve(
              format,
              title: '进击银河 第２クール',
              partEpisode: n,
              groups: [
                [
                  for (var i = start; i < start + 13; i++)
                    '第$i集\$${i == start + n - 13 ? _right : _wrong}',
                ].join('#'),
              ],
            );
            _expectEpisode(success);
          }
        }
        final partial = await _resolve(
          format,
          title: '进击银河 第2部分',
          partEpisode: 13,
          groups: ['第13集\$$_wrong'],
        );
        expect(partial.paths, isEmpty);
        final conflict = await _resolve(
          format,
          title: '进击银河 第二季',
          partEpisode: 18,
          groups: ['第6集\$$_wrong'],
        );
        expect(conflict.paths, isEmpty);
        final bare = await _resolve(
          format,
          title: '进击银河',
          partEpisode: 18,
          groups: ['第6集\$$_wrong'],
        );
        expect(bare.paths, isEmpty);
      });
      for (final quick in [true, false]) {
        test(
          'matches traditional titles and skips share pages (quick=$quick)',
          () async {
            final result = await _resolve(
              format,
              title: '進擊・銀河',
              groups: [
                '第2集\$https://cdn.example.com/share/view',
                '第12集\$$_wrong#第02集\$$_right',
              ],
              quick: quick,
            );
            _expectEpisode(result);
          },
        );
      }

      test('a detail with the same ID may omit the search title', () async {
        final result = await _resolve(format, detailId: 7);
        _expectEpisode(result);
      });
      test('a detail without an ID must supply a matching title', () async {
        _expectEpisode(
          await _resolve(format, detailId: 0, detailTitle: '進擊銀河'),
        );
      });

      for (final (id, title) in [(8, '进击银河'), (7, '进击银河 第三季'), (0, '')]) {
        test(
          'unrelated or unidentified detail $id $title does not inherit the search hit',
          () async {
            final result = await _resolve(
              format,
              detailId: id,
              detailTitle: title,
            );
            expect(result.paths, isEmpty);
            expect(result.lines.where((line) => line.available), isEmpty);
          },
        );
      }

      for (final wrong in [
        '进击银河 第十九季',
        '进击银河 第二十季',
        '进击银河 第二十一季',
        '进击银河 第2期',
        '进击银河 シーズン2',
        '进击银河 第２季',
        '进击银河 第２期',
        '进击银河 シーズン２',
      ]) {
        test(
          'rejects conflicting work $wrong before any media request',
          () async {
            final result = await _resolve(format, title: wrong);
            expect(result.paths, isEmpty);
            expect(result.lines.where((line) => line.available), isEmpty);
          },
        );
      }
      for (final suffix in ['第三十二季', '第32期', 'シーズン32', '第３２期']) {
        test(
          'exact anime season $suffix uses its local ordinal but keeps the catalogue ID',
          () async {
            final result = await _resolve(
              format,
              title: '进击银河 $suffix',
              season: 32,
              groups: ['第42集\$$_wrong#第02集\$$_right'],
            );
            _expectEpisode(result);
          },
        );
      }
      test(
        'theatrical titles keep an explicit 第2期 as part of the name',
        () async {
          final result = await _resolve(
            format,
            movie: true,
            title: '进击银河 第2期',
            groups: ['正片\$$_right'],
          );
          _expectEpisode(result);
        },
      );
    });
  }
}

const _right = 'https://cdn.example.com/episode.m3u8';
const _wrong = 'https://cdn.example.com/other.m3u8';
typedef _Result = ({List<PlaybackLine> lines, Set<String> paths});

void _expectEpisode(_Result result) {
  expect(result.paths, {'/episode.m3u8', '/segment.ts'});
  final line = result.lines.where((l) => l.available).single;
  expect(line.url, _right);
  expect(line.episodeId, 202);
}

Future<_Result> _resolve(
  String format, {
  String title = '进击银河',
  List<String> groups = const ['第2集\$$_right'],
  List<String> groupNames = const [],
  int? partEpisode,
  int? detailId,
  String detailTitle = '',
  int? season,
  bool movie = false,
  bool quick = false,
}) async {
  final engine = 'tvbox-$format-api';
  final type = movie ? RuleContentType.movie : RuleContentType.anime;
  const endpoint = 'https://api.example.com/catalog';
  final paths = <String>{};
  final client = MockClient((request) async {
    if (request.url.host == 'api.example.com') {
      final detail = request.url.queryParameters.containsKey('ids');
      final id = detail ? detailId : 7;
      final name = detail ? detailTitle : title;
      final episodes = detailId == null || detail ? groups : <String>[];
      final xml = format == 'xml';
      String groupName(int index) =>
          index < groupNames.length ? groupNames[index] : '';
      final downloads = [
        for (final (i, value) in episodes.indexed)
          '<dd flag="${groupName(i)}">$value</dd>',
      ];
      final body = xml
          ? '<rss><list><video><id>${id == 0 ? '' : id}</id><name>$name</name>'
                '<dl>${downloads.join()}</dl>'
                '</video></list></rss>'
          : jsonEncode({
              'list': [
                {
                  if (id != 0) 'vod_id': id,
                  if (name.isNotEmpty) 'vod_name': name,
                  'vod_play_from': groupNames.join(r'$$$'),
                  'vod_play_url': episodes.join(r'$$$'),
                },
              ],
            });
      return http.Response(
        body,
        200,
        headers: {'content-type': 'application/$format; charset=utf-8'},
      );
    }
    paths.add(request.url.path);
    if (request.url.path.endsWith('.m3u8')) {
      return http.Response(
        '#EXTM3U\n#EXTINF:10,\nsegment.ts\n#EXT-X-ENDLIST\n',
        200,
        headers: {'content-type': 'application/vnd.apple.mpegurl'},
      );
    }
    if (request.url.path != '/segment.ts') return http.Response('', 404);
    return http.Response.bytes(
      List.generate(376, (i) => i % 188 == 0 ? 0x47 : 0),
      206,
      headers: {'content-type': 'video/mp2t'},
    );
  });
  addTearDown(client.close);
  final resolver = RulePlaybackResolver(client: client);
  addTearDown(resolver.clearCaches);
  final lines = await resolver.resolveRule(
    rule: RulePlugin(
      id: 'custom:tvbox:$format',
      name: '目录',
      version: '1.0',
      source: RuleSourceKind.tvbox,
      contentType: type,
      engine: engine,
      updatedAt: DateTime(2026),
      qualityScore: 80,
      tags: const [],
      baseUrl: endpoint,
      searchUrl: endpoint,
      searchable: true,
      quickSearch: true,
      filterable: false,
      rawConfig: const {'searchAction': 'detail'},
      permissionManifest: RulePermissionManifest.untrusted(
        id: 'custom:tvbox:$format',
        name: '目录',
        version: '1.0',
        engine: engine,
        contentTypes: [type.name],
        pageDomains: const ['api.example.com'],
        mediaDomains: const ['cdn.example.com'],
        customReferer: true,
      ),
    ),
    subject: AnimeSubject.fromJson({
      'id': 11,
      'title': movie
          ? title
          : partEpisode != null
          ? '进击银河 第2部分'
          : '进击银河',
      if (partEpisode != null) 'originalTitle': '进击银河',
      'totalEpisodes': movie
          ? 1
          : partEpisode != null
          ? 13
          : 48,
      if (movie) 'platform': '剧场版',
    }),
    episode: AnimeEpisode.fromJson({
      'id': 202,
      'subjectId': 11,
      'number': partEpisode ?? (movie ? 1 : (season == null ? 2 : 42)),
      if (partEpisode != null) 'seasonEpisodeNumber': partEpisode - 12,
      'seasonNumber': ?season,
      if (season != null) 'seasonEpisodeNumber': 2,
    }),
    verifyPlayable: !quick,
  );
  return (lines: lines, paths: paths);
}
