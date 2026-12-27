import 'dart:convert';

import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const route = {
    'url': 'https://media.example/six.mp4',
    'source': 'fixture',
    'available': true,
    'status': 'server_verified',
  };

  AnimeSubject show(String title, {String? original, String platform = 'TV'}) =>
      AnimeSubject.fromJson({
        'id': 101,
        'title': title,
        'originalTitle': original ?? title,
        'totalEpisodes': 15,
        'platform': platform,
        'source': 'bangumi',
      });

  AnimeEpisode slot({int? season, int number = 6, int local = 6}) =>
      AnimeEpisode.fromJson({
        'id': 103,
        'subjectId': 101,
        'number': number,
        'seasonNumber': season,
        'seasonEpisodeNumber': local,
        'title': '第$local集',
      });

  final calls = <Map<String, String>>[];
  setUp(calls.clear);
  Future<List<PlaybackLine>> lookup(
    AnimeSubject subject,
    AnimeEpisode episode,
    List<Map<String, Object>> rows, {
    bool expanded = false,
    String? receipt,
    List<Map<String, Object>>? fallback,
  }) {
    final repo = ZelunaBackendPlaybackRepository(
      baseUrl: 'https://backend.example',
      client: MockClient((request) async {
        calls.add(request.url.queryParameters);
        return http.Response(
          jsonEncode(calls.length == 2 && fallback != null ? fallback : rows),
          200,
          headers: {
            'content-type': 'application/json; charset=utf-8',
            'x-zeluna-season-number': ?receipt,
          },
        );
      }),
    );
    addTearDown(repo.dispose);
    return repo.linesForEpisodeMode(subject, episode, expandAll: expanded);
  }

  test(
    'an echoed request season cannot authorize a wrong-season row',
    () async {
      for (final expanded in [false, true]) {
        final lines = await lookup(
          show('作品'),
          slot(season: 1),
          [
            {...route, 'title': 'wrong', 'season_number': 2},
            {...route, 'title': 'right', 'season_number': '1'},
          ],
          expanded: expanded,
          receipt: '1',
        );
        expect(lines.map((line) => line.title), ['right']);
      }
    },
  );

  test(
    'a chapter label can prove a missing season only for that slot',
    () async {
      for (final (name, expected) in [
        ('S02E06', '2'),
        ('S０２E０６', '2'),
        ('S02E07', null),
        ('第二季的回忆', null),
        ('第二季 第６集', '2'),
      ]) {
        final ep = AnimeEpisode.fromJson({...slot().toJson(), 'title': name});
        final lines = await lookup(show('作品'), ep, [
          {...route, 'season_number': 1, 'title': 'first'},
          {...route, 'season_number': 2, 'title': 'later'},
        ]);
        expect(calls.last['season_number'], expected, reason: name);
        expect(
          lines.map((r) => r.title),
          expected == null ? ['first', 'later'] : ['later'],
          reason: name,
        );
      }
    },
  );

  test('conflicting title and season are removed before playback', () async {
    for (final expanded in [false, true]) {
      final lines = await lookup(show('作品'), slot(season: 1), [
        {...route, 'title': '第二季 线路甲'},
        {...route, 'title': 'S02E06', 'season_number': 1},
        {...route, 'title': 'S01E06', 'season_number': 1.5},
        {...route, 'title': 'S01E06', 'season_number': '1'},
        {...route, 'title': '第2期', 'season_number': 0},
        {...route, 'title': '源B-2'},
      ], expanded: expanded);
      expect(lines.map((r) => r.title), ['S01E06', '第2期', '源B-2']);
    }
  });

  test(
    'one clear catalogue season protects unnamed episode metadata',
    () async {
      for (final subject in [
        show('作品 第2季'),
        show('作品', original: 'Example Season 2'),
        show('作品 第２期'),
      ]) {
        final lines = await lookup(subject, slot(), [
          {...route, 'season_number': 1, 'title': 'wrong'},
          {...route, 'season_number': 2, 'title': 'right'},
        ]);
        expect(calls.last['season_number'], '2');
        expect(calls.last['episode'], '6');
        expect(lines.map((line) => line.title), ['right']);
      }
    },
  );

  test('unknown or conflicting names never imply season one', () async {
    for (final subject in [
      show('作品'),
      show('作品', original: '作品 Part 2'),
      show('作品 第二季', original: 'Example Season 3'),
    ]) {
      final lines = await lookup(subject, slot(), [
        {...route, 'season_number': 2},
      ]);
      expect(calls.last, isNot(contains('season_number')));
      expect(lines.single.available, isTrue);
    }
  });

  test(
    'structured episode season wins and retains global and local numbers',
    () async {
      final lines = await lookup(
        show('作品 第一季'),
        slot(season: 2, number: 27, local: 2),
        [
          {...route, 'season_number': 1, 'title': 'wrong'},
          {...route, 'season_number': '02', 'title': 'right'},
        ],
      );
      expect(calls.single['episode'], '27');
      expect(calls.single['season_episode'], '2');
      expect(calls.single['season_number'], '2');
      expect(lines.map((line) => line.title), ['right']);
    },
  );

  test('movie titles and bookkeeping seasons do not select a season', () async {
    final lines = await lookup(
      show('作品 第二季', platform: '剧场版'),
      slot(season: 1, number: 1, local: 1),
      [
        {...route, 'season_number': 2},
      ],
    );
    expect(calls.single, isNot(contains('season_number')));
    expect(lines.single.available, isTrue);
  });

  test('a relative retry filters the same source before recovery', () async {
    final lines = await lookup(
      show('作品'),
      slot(season: 2, number: 27, local: 2),
      [
        {
          'source': 'fixture',
          'diagnostic_status': 'matched_no_episode',
          'available': false,
        },
      ],
      fallback: [
        {...route, 'season_number': 1, 'title': 'wrong'},
        {...route, 'season_number': 2, 'title': 'right'},
        {...route, 'source': 'other', 'season_number': 2, 'title': 'other'},
      ],
    );
    expect(calls.map((call) => call['episode']), ['27', '2']);
    expect(calls.map((call) => call['season_number']), ['2', '2']);
    expect(lines.map((line) => line.title), ['right']);
  });

  test(
    'legacy unmarked lines survive but a mismatched probe is not sent',
    () async {
      final lines = await lookup(show('作品'), slot(season: 2), [
        {
          ...route,
          'status': 'client_probe_required',
          'available': false,
          'season_number': 1,
          'title': 'wrong',
        },
        {...route, 'title': 'legacy'},
      ]);
      expect(lines.map((line) => line.title), ['legacy']);
    },
  );
}
