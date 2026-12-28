import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/episode_schedule_provider.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/episode_schedule.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

final _subject = AnimeSubject.fromJson({
  'id': 5,
  'title': '牧神记 伍',
  'source': 'bangumi',
  'platform': 'TV',
  'totalEpisodes': 26,
});

AnimeEpisode _ep(int local, String? date, {int season = 5, String? title}) =>
    AnimeEpisode(
      id: 1000 + local,
      subjectId: _subject.id,
      number: 104 + local,
      seasonNumber: season,
      seasonEpisodeNumber: local,
      title: title ?? '第$local集',
      airdate: date,
      duration: '',
      description: '',
    );

void main() {
  test(
    'two simultaneous estimates expire together and leave the next date intact',
    () {
      final rows = [
        _ep(1, '2027-01-03'),
        _ep(2, '2027-01-03'),
        _ep(3, '2027-01-10'),
      ];
      final schedule = EpisodeSchedule(_subject, rows, DateTime(2027, 1, 3));
      expect(schedule[rows.first], isNull);
      expect(schedule[rows[1]], isNull);
      expect(schedule.next?.episode, same(rows.last));
    },
  );

  test('missing and invalid dates stay selectable, as do movies', () {
    final now = DateTime(2026, 12, 29);
    for (final value in [
      null,
      '',
      '待定',
      '2027',
      '2027-02-29',
      '2027-01-03T24:30:00',
    ]) {
      final ep = _ep(1, value);
      expect(EpisodeSchedule(_subject, [ep], now)[ep], isNull);
    }
    final movie = _subject.copyWith(source: 'tmdb:movie');
    final ep = _ep(1, '2027-01-03');
    expect(EpisodeSchedule(movie, [ep], now)[ep], isNull);
    expect(EpisodeSchedule(_subject, [ep], now)[ep]?.label, '预计 2027年1月3日播出');
    expect(EpisodeSchedule(_subject, [ep], DateTime(2027, 1, 3))[ep], isNull);
  });

  test(
    'offset and local dates respect the exact release, even with reused ids',
    () {
      final premiere = DateTime.utc(2027, 1, 3, 3);
      final previous = _ep(1, '2025-01-01', season: 4);
      final future = _ep(1, '2027-01-03T11:00:00+08:00');
      final list = [future, previous];
      final schedule = EpisodeSchedule(
        _subject,
        list,
        premiere.subtract(const Duration(seconds: 1)),
      );
      expect(schedule[previous], isNull);
      expect(schedule[future]?.time, premiere.toLocal());
      expect(EpisodeSchedule(_subject, list, premiere)[future], isNull);
    },
  );

  testWidgets('TV stays playable before and after its estimated time', (
    tester,
  ) async {
    var now = DateTime(2027, 1, 3, 10, 59, 55);
    final future = _ep(12, '2027-01-03T11:00:00');
    final played = await _pump(
      tester,
      _subject.copyWith(source: 'tmdb:tv'),
      [future],
      platform: TargetPlatform.windows,
      clock: () => now,
    );
    expect(find.textContaining('暂未开播'), findsNothing);
    expect(find.textContaining('预计 2027年1月3日 11:00播出'), findsWidgets);
    expect(find.text('立即播放'), findsOneWidget);
    await tester.tap(find.widgetWithText(Tab, '选集'));
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('windowsEpisode-0'));
    expect(
      find.descendant(
        of: tile,
        matching: find.byIcon(Icons.play_arrow_rounded),
      ),
      findsOneWidget,
    );
    now = DateTime(2027, 1, 3, 11);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('立即播放'), findsOneWidget);
    expect(find.textContaining('预计 2027年1月3日'), findsNothing);
    expect(
      find.descendant(
        of: tile,
        matching: find.byIcon(Icons.play_arrow_rounded),
      ),
      findsOneWidget,
    );
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(played.last.episode, same(future));
    expect(played.last.episode.number, 116);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'resume advances the estimate without waiting for a page refresh',
    (tester) async {
      var now = DateTime(2026, 12, 29);
      await _pump(tester, _subject, [
        _ep(11, '2026-12-27'),
        _ep(12, '2027-01-03'),
        _ep(13, '2027-01-10'),
      ], clock: () => now);
      expect(find.textContaining('第 12 集预计 2027年1月3日'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      now = DateTime(2027, 1, 3);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.textContaining('第 12 集预计'), findsNothing);
      expect(find.textContaining('第 13 集预计 2027年1月10日'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'early episode plays by its exact identity despite a future date',
    (tester) async {
      final future = _ep(12, '2099-01-03', title: '已公布的分集标题');
      final played = await _pump(tester, _subject, [
        _ep(11, '2020-12-27'),
        future,
      ]);
      expect(find.textContaining('第 12 集预计 2099年1月3日'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, '选集'));
      await tester.pumpAndSettle();
      final schedule = find.descendant(
        of: find.byKey(const ValueKey('detailEpisodeGrid')),
        matching: find.textContaining('预计 2099年1月3日'),
      );
      await tester.ensureVisible(schedule);
      expect(find.text('已公布的分集标题'), findsOneWidget);
      await tester.tap(schedule);
      await tester.pumpAndSettle();
      expect(find.textContaining('暂未播出'), findsNothing);
      expect(played.last.episode, same(future));
      expect(played.last.episode.displayNumber, 12);
      expect(played.last.episode.number, 116);
      await tester.pumpWidget(const SizedBox());
    },
  );
}

Future<List<PlaySessionRequest>> _pump(
  WidgetTester tester,
  AnimeSubject subject,
  List<AnimeEpisode> episodes, {
  TargetPlatform platform = TargetPlatform.android,
  DateTime Function()? clock,
}) async {
  tester.view.physicalSize = platform == TargetPlatform.windows
      ? const Size(1280, 760)
      : const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final played = <PlaySessionRequest>[];
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => DetailPage(subject: subject),
      ),
      GoRoute(
        path: '/player',
        builder: (_, state) {
          played.add(state.extra! as PlaySessionRequest);
          return const Scaffold();
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        animeControllerProvider.overrideWith(() => _Controller(episodes)),
        if (clock != null) episodeClockProvider.overrideWithValue(clock),
      ],
      child: MaterialApp.router(
        theme: AnimeTheme.dark().copyWith(platform: platform),
        routerConfig: router,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return played;
}

class _Controller extends AnimeController {
  _Controller(this.episodes);
  final List<AnimeEpisode> episodes;

  @override
  Future<AnimeState> build() async => AnimeState(
    settings: const PlaybackSettings(rememberLine: false),
    homeFeed: AnimeHomeFeed(
      hero: _subject,
      recent: [_subject],
      recommended: [_subject],
      index: [_subject],
      categories: const [],
      tags: const [],
    ),
  );

  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async =>
      AnimeDetailBundle(
        subject: subject,
        episodes: episodes,
        characters: const [],
        staff: const [],
        recommendations: const [],
      );
}
