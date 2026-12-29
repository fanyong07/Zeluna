import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/episode_matching.dart';
import 'package:flutter_test/flutter_test.dart';

AnimeEpisode ep(
  int number, {
  int? season,
  int? local,
  int? id,
  String title = '',
}) => AnimeEpisode(
  id: id ?? (season ?? 0) * 1000 + number,
  subjectId: 12,
  number: number,
  seasonNumber: season,
  seasonEpisodeNumber: local,
  title: title,
  airdate: null,
  duration: '',
  description: '',
);

void main() {
  test('only a clear chapter can override order, never a year or quality', () {
    for (final (label, number) in <(String, int?)>[
      ('第 壹 拾 贰 話', 12),
      ('第 兩百 零三 集', 203),
      ('第一千二百三十四集', 1234),
      ('第三点五集', 0),
      ('第 廿三 集', 0),
      ('第壹佰貳集', 0),
      ('第一万集', 0),
      ('第1百话', 0),
      ('第1 2话', 0),
      ('第十一章', null),
      ('EP-03', 3),
      ('EP03. 站台', 3),
      ('S02E03. 站台', 3),
      ('03 站台', 3),
      ('【03】', 3),
      ('第3、4集', 0),
      ('第3，4话', 0),
      ('EP-3.5', 0),
      ('EP-3-4', 0),
      ('[03] EP04', 0),
      ('03 站台 第4集', 0),
      ('[1080P]', null),
      ('1080 高清', null),
      ('[2024] 夏天', null),
      ('2024 夏天', null),
      ('2025-10-08 第三話', 3),
      ('3月的狮子 第三話', 3),
    ]) {
      expect(episodeLabelNumber(label), number, reason: label);
    }
    final mixed = ['S01E-03', 'S02E:03', 'S03E：03'];
    expect(matchingEpisodes(mixed, ep(3), (s) => s), isEmpty);
    expect(matchingEpisodes(mixed, ep(27, season: 2, local: 3), (s) => s), [
      mixed[1],
    ]);
    for (final title in ['12 Angry Men', '007 皇家赌场', '1080 高清']) {
      final movie = [title];
      expect(matchingEpisodes(movie, ep(1), (s) => s, movie: true), movie);
    }
    expect(matchingEpisodes(['12 终点'], ep(12), (s) => s), ['12 终点']);
    expect(matchingEpisodes(['12 终点'], ep(1), (s) => s), isEmpty);
    expect(matchingEpisodes(['第12集'], ep(1), (s) => s, movie: true), isEmpty);
    final special = ep(2, title: 'OVA 02');
    expect(matchingEpisodes(['OVA-03', 'OVA-02'], special, (s) => s), [
      'OVA-02',
    ]);
    expect(
      matchingEpisodes(['OVA 02.5', '[02] OVA03'], special, (s) => s),
      isEmpty,
    );
    final rows = ['[02] OVA 02', '[03] OVA 03', '[02] 正片'];
    expect(matchingEpisodes(rows, special, (s) => s), [rows.first]);
    expect(matchingEpisodes(rows, ep(2), (s) => s), [rows.last]);
    expect(matchingEpisodes(['1080P'], ep(1), (s) => s, movie: true), [
      '1080P',
    ]);
  });

  test('catalogue gaps stay gaps across history, identity and navigation', () {
    final subject = AnimeSubject.fromJson({'id': 12, 'title': 'Two seasons'});
    final all = [
      for (var n = 1; n <= 8; n++)
        ep(n, season: n <= 4 ? 1 : 2, local: (n - 1) % 4 + 1),
    ];
    final entries = [
      for (final row in all)
        LibraryEntry(
          subject: subject,
          episode: row,
          updatedAt: DateTime.utc(2026),
        ),
    ];
    for (var mask = 0; mask < 256; mask++) {
      AnimeEpisode? at(int i) =>
          i < 0 || i >= all.length || mask & (1 << i) == 0 ? null : all[i];
      final rows = [for (var i = 7; i >= 0; i--) ?at(i)];
      final sequence = EpisodeSequence(rows);
      for (var i = 0; i < all.length; i++) {
        final restored = episodeToStart(rows, entries[i]);
        expect(restored, at(i));
        expect(sequence.previous(all[i]), restored == null ? null : at(i - 1));
        expect(sequence.next(all[i]), restored == null ? null : at(i + 1));
        final expected = restored == null ? isEmpty : [restored];
        expect(
          matchingEpisodes(rows, ep(i + 1), (row) => '[0${row.number}]'),
          expected,
        );
        expect(
          matchingEpisodes(
            rows,
            all[i],
            (row) => 'S${row.seasonNumber}E${row.displayNumber}',
          ),
          expected,
        );
      }
    }
  });

  test(
    'catalog order, interleaved seasons and specials never define neighbors',
    () {
      final a = ep(1, season: 1), b = ep(2, season: 1);
      final x = ep(1, season: 2), y = ep(2, season: 2);
      final special = ep(2, season: 2, title: 'OVA 2', id: 905);
      final catalog = [y, special, b, x, a];
      final sequence = EpisodeSequence(catalog);
      expect(sequence.next(x), y);
      expect(sequence.previous(y), x);
      expect(sequence.next(a), b);
      expect(sequence.previous(x), isNull);
      expect(sequence.next(special), isNull);
      expect(sequence.next(b), isNull);
      expect(episodeToStart(catalog), a);
      expect(catalog.first, y);
    },
  );
  test(
    'gaps, ambiguous numbers and unrelated subjects cannot be auto-opened',
    () {
      final a = ep(1), b = ep(2), c = ep(3);
      final other = AnimeEpisode.fromJson({...b.toJson(), 'subjectId': 23});
      expect(EpisodeSequence([a, c]).next(a), isNull);
      expect(EpisodeSequence([a, c]).previous(c), isNull);
      expect(EpisodeSequence([a, b, ep(2, id: 92)]).next(a), isNull);
      expect(EpisodeSequence([a, other]).next(a), isNull);
      expect(EpisodeSequence([a, b]).next(ep(1, id: 44)), isNull);
    },
  );
  test(
    'a consecutive global ordinal plus a local reset proves the next season',
    () {
      final last = ep(38, season: 1, local: 38);
      final first = ep(39, season: 2, local: 1);
      final next = ep(40, season: 2, local: 2);
      final sequence = EpisodeSequence([first, next, last]);
      expect(sequence.next(last), first);
      expect(sequence.previous(first), last);
      expect(sequence.next(first), next);
      expect(EpisodeSequence([last, next]).next(last), isNull);
    },
  );
  test(
    'history resumes the official replacement and never falls back on missing or ambiguous entries',
    () {
      final subject = AnimeSubject.fromJson({'id': 12, 'title': 'Season'});
      final last = ep(41, id: 10), replacement = ep(41, id: 777);
      final entry = LibraryEntry(
        subject: subject,
        episode: last,
        updatedAt: DateTime.utc(2026),
      );
      expect(episodeToStart([ep(39), ep(40)], entry), isNull);
      expect(episodeToStart([ep(39), replacement], entry), same(replacement));
      expect(episodeToStart([ep(39), replacement, ep(41)], entry), isNull);
      expect(episodeToStart([ep(39, title: '预告'), ep(40)])?.number, 40);
      expect(episodeToStart([ep(39, title: 'OVA 01')])?.number, 39);
    },
  );
  group('identity before position', () {
    test('only a feature can fill the single movie slot', () {
      List<String> film(String label) =>
          matchingEpisodes([label], ep(1, title: '正片'), (x) => x, movie: true);
      for (final label in ['全集', '电影合集', '合辑', '合輯', 'S02E01', '第二季 第1集']) {
        expect(film(label), isEmpty, reason: label);
      }
      for (final label in ['正片', '1080P', '第01集', '007 皇家赌场', '12 Angry Men']) {
        expect(film(label), [label]);
      }
    });

    test('a position cannot contradict an exact title or a mixed season', () {
      final target = ep(2, title: '归途');
      expect(matchingEpisodes(['归途', '终点'], target, (s) => s), isEmpty);
      expect(matchingEpisodes(['启航', '归途'], target, (s) => s), ['归途']);
      final second = ep(3, season: 2, local: 1);
      expect(
        matchingEpisodes(['启航', '过渡', '第二季 归途'], second, (s) => s),
        isEmpty,
      );
      expect(matchingEpisodes(['第二季 归途', '第二季 终点'], second, (s) => s), [
        '第二季 归途',
      ]);
    });

    test('chapter labels cannot donate missing episodes by position', () {
      for (final list in [
        ['第1集', '番组原名'],
        ['第1话', '第二点五话'],
        ['第1集', '第2.5集'],
        ['第一話', '第三話'],
        ['01', '2-3'],
        ['第1集', '第2集 第3集'],
        ['第1集', 'EP2.5'],
        ['第1话', 'S01E02-E03'],
        ['第1集', '第二至三集'],
        ['第一百二集', '第三集'],
      ]) {
        expect(
          matchingEpisodes(list, ep(2), (s) => s),
          isEmpty,
          reason: list.join('/'),
        );
      }
      expect(matchingEpisodes(['第十二集', '第二集', '第一集'], ep(1), (s) => s), [
        '第一集',
      ]);
      expect(matchingEpisodes(['第十集', '第十一集', '第一百零二集'], ep(102), (s) => s), [
        '第一百零二集',
      ]);
      expect(matchingEpisodes(['起程', '相遇'], ep(2), (s) => s), ['相遇']);
    });
    test('mixed season entries cannot choose a season by position', () {
      for (final labels in [
        ['S01E01', 'S02E01'],
        ['第一季 第1集', '第二季 第1集'],
      ]) {
        expect(matchingEpisodes(labels, ep(1), (s) => s), isEmpty);
        expect(matchingEpisodes(labels, ep(1, title: '第二季 第1集'), (s) => s), [
          labels.last,
        ]);
      }
    });
    test(
      'an explicit season uses its local episode and never the absolute alias',
      () {
        final target = ep(39, season: 2, local: 1);
        expect(
          matchingEpisodes(['S02E39', 'S02E01', 'S01E01'], target, (x) => x),
          ['S02E01'],
        );
        expect(matchingEpisodes(['S02E39'], target, (x) => x), isEmpty);
        expect(matchingEpisodes(['第39集', '第1集'], target, (x) => x), ['第39集']);
        expect(matchingEpisodes(['S02E01', '第39集'], target, (x) => x), [
          'S02E01',
        ]);
      },
    );
    test('missing global episode cannot silently restart another season', () {
      final target = ep(39, season: 2, local: 1);
      for (final labels in [
        ['第1集', '第38集', '第40集'],
        ['第1集', '第2集'],
        ['开端', '相遇'],
        ['S01E01', '第1集'],
      ]) {
        expect(
          matchingEpisodes(labels, target, (s) => s),
          isEmpty,
          reason: labels.join(','),
        );
      }
      final legacy = ep(27, local: 2);
      expect(
        matchingEpisodes(['第2集', '第26集', '第28集'], legacy, (s) => s),
        isEmpty,
      );
      expect(matchingEpisodes(['第2集', '第26集'], legacy, (s) => s), isEmpty);
      expect(matchingEpisodes(['第2集', '第1集'], legacy, (s) => s), ['第2集']);
      expect(
        matchingEpisodes(
          ['第1集', '第2集'],
          target,
          (s) => s,
          localNumbering: true,
        ),
        ['第1集'],
      );
      expect(matchingEpisodes(['S02E01', '第39集'], target, (s) => s), [
        'S02E01',
      ]);
    });
    test('a season label never borrows a different global ordinal', () {
      final target = ep(27, local: 2);
      List<String> match(List<String> labels) =>
          matchingEpisodes(labels, target, (x) => x, ordered: false);

      expect(match(['S02E27']), isEmpty);
      expect(match(['S02E27', 'S02E02']), ['S02E02']);
      expect(match(['第二季 第27集', '第二季 第2集']), ['第二季 第2集']);
      expect(match(['S02E27', '第2集']), ['第2集']);
      expect(match(['S02E02', '第27集']), ['第27集']);
      expect(match(['S02E27', 'S01E02']), isEmpty);
      expect(match(['第27集', '第2集']), ['第27集']);
    });
    test('a contradicting title cannot choose one season from several', () {
      for (final name in ['S02E09', '第二季 第９集']) {
        final target = ep(27, local: 2, title: name);
        List<String> lookup(List<String> rows) =>
            matchingEpisodes(rows, target, (label) => label);
        expect(lookup(['S01E02', 'S02E02']), isEmpty);
        expect(lookup(['S02E02']), isEmpty);
        expect(lookup(['S02E02', '第27集']), ['第27集']);
      }
      for (final season in [1, 2]) {
        final target = ep(27, local: 2, season: season, title: 'S02E09');
        expect(matchingEpisodes(['S01E02', 'S02E02'], target, (s) => s), [
          'S0${season}E02',
        ]);
      }
      final named = ep(27, local: 2, title: '第二季');
      expect(matchingEpisodes(['S01E02'], named, (s) => s), isEmpty);
    });
    test('one season can use global or local numbers in a named split', () {
      final selected = ep(13, season: 1, local: 1);
      List<String> slot(List<String> labels, {bool named = true}) =>
          matchingEpisodes(
            labels,
            selected,
            (x) => x,
            broadcast: (length: 13, named: named),
          );
      for (final start in [1, 13]) {
        final labels = [for (var i = 0; i < 13; i++) 'S01E${start + i}'];
        expect(slot(labels), [labels.first]);
      }
      expect(slot(['S01E01', 'S01E13']), isEmpty);
      expect(slot(['S01E01', 'S01E13'], named: false), ['S01E13']);
      expect(slot(['S02E01', 'S01E13', 'S01E14']), ['S01E13']);
      expect(slot(['S01E13', 'S01E26']), isEmpty);
      expect(slot(['S01E13']), isEmpty);
      expect(slot(['S01E01', 'S01E04']), ['S01E01']);
    });
    test('a split broadcast may reset within the same season', () {
      for (final start in [1, 13]) {
        final chapters = [for (var i = 0; i < 13; i++) 'S01E${start + i}'];
        expect(
          matchingEpisodes(
            chapters,
            ep(13, local: 1),
            (x) => x,
            broadcast: (length: 13, named: true),
          ),
          [chapters.first],
        );
      }
    });
    test('a special cannot open the corresponding regular episode', () {
      final target = ep(1, title: 'OVA 01');
      expect(matchingEpisodes(['第1集', 'OVA 01'], target, (x) => x), ['OVA 01']);
      expect(matchingEpisodes(['第1集', '第2集'], target, (x) => x), isEmpty);
    });
    test('a numbered trailer cannot be used to play a main episode', () {
      expect(
        matchingEpisodes(['第3集'], ep(3, title: '第3集 预告'), (x) => x),
        isEmpty,
      );
    });
  });
}
