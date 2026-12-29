import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/catalog/catalog_detail.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:anime/src/sources/media_library_adapter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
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

const _serverLine = PlaybackLine(
  id: 'ready',
  episodeId: 17,
  providerId: 'zeluna:fixture',
  providerName: 'Fixture',
  title: '正片',
  quality: '1080P',
  format: 'hls',
  url: 'https://example.test/episode.m3u8',
  available: true,
  serverVerified: true,
);
final _warmLine = _serverLine.withEvidence(outcome: ClientProbeOutcome.passed);

class _History extends AnimeController {
  _History(this.entry, this.result, this.preferred);
  final LibraryEntry entry;
  final Object result;
  final String? preferred;
  @override
  String? rememberedPlaybackProvider(AnimeSubject subject) => preferred;
  @override
  int get accountContextVersion => version;
  int version = 1;
  int clears = 0;
  bool failAfterQueue = false;
  LocalAccount? account;
  void changeRows() {
    state = AsyncData(
      state.requireValue.copyWith(
        history: [entry.copyWith(positionSeconds: 40)],
      ),
    );
  }

  @override
  Future<void> clearLibrary(String key) async {
    expect(key, 'history');
    clears++;
    if (failAfterQueue) throw const AccountException('操作已加入同步队列，本机暂未更新。');
  }

  @override
  bool isAccountContextCurrent(int version) => version == this.version;
  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: BangumiMetadataRepository().fallbackHomeFeed(),
    history: [entry],
    accountSession: LocalAccountSession(current: account),
  );
  @override
  Future<AnimeDetailBundle> detail(AnimeSubject subject) async {
    if (result is Exception) throw result;
    return result as AnimeDetailBundle;
  }

  @override
  PlaybackLine? prefetchedLineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    Duration minValidity = const Duration(seconds: 60),
  }) {
    expect(episode, same(_episode));
    expect(result, isNot(isA<ProvisionalCatalogDetail>()));
    expect(result, isA<AnimeDetailBundle>());
    return usesAnimationSources(subject) ? _warmLine : _serverLine;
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
  Object fresh, {
  MediaLibraryAdapter? library,
  String? preferred,
}) async {
  final adapter = library ?? MediaLibraryAdapter();
  if (library == null) {
    // The normal online lookup also checks for a private match.
    expect(await adapter.lookup(old, _episode).toList(), isEmpty);
  }
  final entry = LibraryEntry(
    subject: old,
    episode: _episode,
    positionSeconds: 257,
    durationSeconds: 6420,
    updatedAt: DateTime.utc(2026, 9),
  );
  final owner = _History(entry, fresh, preferred);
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
      overrides: [
        animeControllerProvider.overrideWith(() => owner),
        mediaLibraryAdapterProvider.overrideWithValue(adapter),
      ],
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
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final signedIn in [false, true]) {
    testWidgets(
      'history clear requires a current confirmation (signedIn=$signedIn)',
      (tester) async {
        final owner = _History(
          LibraryEntry(
            subject: _film,
            episode: _episode,
            updatedAt: DateTime.utc(2026),
          ),
          _detail(_film),
          null,
        );
        tester.view.physicalSize = signedIn
            ? const Size(360, 740)
            : const Size(1280, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        if (signedIn) {
          owner.account = LocalAccount.fromJson({
            'id': 'fixture',
            'authSource': 'cloud',
            'nickname': 'do-not-show',
          });
        }
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => owner)],
            child: const MaterialApp(home: HistoryPage()),
          ),
        );
        await tester.pumpAndSettle();
        for (final action in ['取消', '切换', '新记录', '确认']) {
          await tester.tap(find.byTooltip('清空历史').first);
          await tester.pumpAndSettle();
          expect(owner.clears, 0);
          expect(
            find.textContaining(signedIn ? '当前账号' : '本机游客'),
            findsOneWidget,
          );
          expect(
            find.textContaining('其他设备'),
            signedIn ? findsOneWidget : findsNothing,
          );
          expect(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('do-not-show'),
            ),
            findsNothing,
          );
          if (action == '新记录') owner.changeRows();
          if (action == '确认' && signedIn) owner.failAfterQueue = true;
          if (action == '切换') owner.version++;
          await tester.tap(find.text(action == '取消' ? '取消' : '确认清空'));
          await tester.pumpAndSettle();
          expect(owner.clears, action == '确认' ? 1 : 0);
          if (owner.failAfterQueue) {
            expect(find.textContaining('已加入同步队列'), findsOneWidget);
          }
        }
      },
    );
  }
  for (final preferred in [_warmLine.providerId, 'remembered-rule']) {
    testWidgets('history preserves the preferred provider $preferred', (
      tester,
    ) async {
      final request = await _tap(
        tester,
        _film,
        _detail(_film.copyWith(animation: true)),
        preferred: preferred,
      );
      expect(
        request!.initialLine,
        preferred == _warmLine.providerId ? same(_warmLine) : isNull,
      );
    });
  }

  for (final configured in [false, true]) {
    testWidgets(
      'history respects a possible private match (configured=$configured)',
      (tester) async {
        final library = MediaLibraryAdapter();
        if (configured) {
          expect(
            await library.saveLibrary(
              kind: MediaLibraryKind.webdav,
              name: 'Fixture',
              endpoint: 'https://example.invalid/',
              secret: '',
            ),
            isTrue,
          );
        }
        final request = await _tap(
          tester,
          _film,
          _detail(_film.copyWith(animation: true)),
          library: library,
        );
        expect(request!.initialLine, isNull);
        expect(request.resumePosition, const Duration(seconds: 257));
      },
    );
  }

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
    ('offline index', _film, CatalogOfflineDetail(_film), false),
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
        final warm = expected && fresh is AnimeDetailBundle;
        expect(request.initialLine, warm ? same(_warmLine) : isNull);
        expect(request.forInventory((1, Object()))?.initialLine, isNull);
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
