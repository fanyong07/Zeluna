import 'package:anime/src/catalog/catalog_detail.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

const _film = AnimeSubject(
  id: 7,
  source: 'tmdb:movie:7',
  title: '作品七',
  originalTitle: 'Seven',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2024-05-01',
  platform: '电影',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 1,
);
const _episode = AnimeEpisode(
  id: 17,
  subjectId: 7,
  number: 1,
  title: '正片',
  airdate: null,
  duration: '01:47:00',
  description: '',
);

class _History extends AnimeController {
  _History(this.entry, this.result);
  final LibraryEntry entry;
  final Object result;
  @override
  int get accountContextVersion => 1;
  @override
  bool isAccountContextCurrent(int version) => version == 1;
  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
    history: [entry],
  );
  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    if (result is Exception) throw result;
    return result as AnimeDetailBundle;
  }
}

AnimeDetailBundle _detail(
  AnimeSubject s, [
  List<AnimeEpisode> episodes = const [_episode],
]) => AnimeDetailBundle(
  subject: s,
  episodes: episodes,
  characters: const [],
  staff: const [],
  recommendations: const [],
);

Future<PlaySessionRequest?> _tap(
  WidgetTester tester,
  AnimeSubject old,
  Object fresh,
) async {
  final entry = LibraryEntry(
    subject: old,
    episode: _episode,
    positionSeconds: 257,
    durationSeconds: 6420,
    updatedAt: DateTime.utc(2026, 9),
  );
  final owner = _History(entry, fresh);
  PlaySessionRequest? request;
  final router = GoRouter(
    routes: [
      GoRoute(path: '/', builder: (_, _) => const HistoryPage()),
      GoRoute(
        path: '/player',
        builder: (_, state) {
          request = state.extra! as PlaySessionRequest;
          return const Scaffold(body: Text('player'));
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => owner)],
      child: MaterialApp.router(routerConfig: router),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text(old.title).first);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(tester.takeException(), isNull);
  expect(entry.subject, same(old));
  return request;
}

void main() {
  for (final (name, old, fresh, expected) in [
    (
      'movie with new genre',
      _film,
      _detail(_film.copyWith(animation: true)),
      true,
    ),
    (
      'localized genre',
      _film,
      _detail(_film.copyWith(categories: const [AnimeCategory(name: '動畫')])),
      true,
    ),
    (
      'corrected remake',
      _film.copyWith(animation: true),
      _detail(_film.copyWith(animation: false)),
      false,
    ),
    ('sparse detail', _film.copyWith(animation: true), _detail(_film), true),
    ('offline', _film.copyWith(animation: true), Exception('offline'), true),
  ]) {
    testWidgets(
      'history resumes the selected film using the best classification ($name)',
      (tester) async {
        final request = await _tap(tester, old, fresh);
        expect(request?.episode, same(_episode));
        expect(request?.subject.identityKey, old.identityKey);
        expect(request?.inventoryScope?.$1, 1);
        expect(request?.forInventory((2, null)), isNull);
        expect(usesAnimationSources(request!.subject), expected);
        expect(request.resumePosition, const Duration(seconds: 257));
      },
    );
  }
  for (final (name, fresh) in [
    ('foreign work', _detail(_film.copyWith(source: 'tmdb:movie:8'))),
    ('duplicate', _detail(_film, [_episode, _episode])),
    ('invalid response', const CatalogDetailFormatException()),
    (
      'missing',
      _detail(_film, [
        AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'stableKey': null,
          'number': 2,
          'id': 18,
        }),
      ]),
    ),
  ]) {
    testWidgets('history refuses ambiguous playback ($name)', (tester) async {
      expect(await _tap(tester, _film, fresh), isNull);
    });
  }
}
