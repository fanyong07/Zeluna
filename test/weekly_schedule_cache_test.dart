import 'dart:async';
import 'package:anime/src/catalog/catalog_controller.dart';
import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _subject = AnimeSubject.fromJson({'id': 1, 'title': '周表测试'});
final _otherSubject = AnimeSubject.fromJson({'id': 2, 'title': '更新节目'});
final _feed = AnimeHomeFeed(
  hero: _subject,
  recent: [],
  recommended: [],
  index: [],
  categories: [],
  tags: [],
);

class _MemoryCatalogStorage implements CacheStore {
  final values = <String, Object?>{};
  bool fail = false;
  @override
  Object? get(String key) => values[key];
  @override
  Future<void> put(String key, Object? value) async {
    if (fail) throw StateError('disk full');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

CatalogController _controller(
  CacheStore storage, {
  required CatalogScheduleLoader loadSchedule,
  DateTime Function()? now,
}) => CatalogController(
  storage: storage,
  publishSnapshot: (_) {},
  search: (_, _, _) async => [],
  loadHome: (_, _) async => [],
  loadDetail: (_, _) => throw UnimplementedError(),
  enrichDetail: (bundle, _) async => bundle,
  prefetchPlayback: (_, _) {},
  fallbackSeries: [],
  fallbackMovies: [],
  loadSchedule: loadSchedule,
  now: now ?? () => DateTime(2026, 8, 1, 12),
);
Future<void> _open(CatalogController c, [String account = 'one']) async {
  await c.loadForAccount(
    accountId: account,
    contextVersion: 1,
    services: const ExternalServiceSettings(),
    fallbackHomeFeed: _feed,
  );
}

class _PageController extends AnimeController {
  _PageController(this.catalog);
  final CatalogController catalog;
  @override
  Future<AnimeState> build() async => AnimeState(homeFeed: _feed);
  @override
  Future<Map<int, List<AnimeSubject>>> weeklySchedule() =>
      catalog.weeklySchedule();
}

void main() {
  test(
    'concurrent schedule reads share a request and persist valid results',
    () async {
      final storage = _MemoryCatalogStorage();
      final pending = Completer<Map<int, List<AnimeSubject>>>();
      var requests = 0;
      final controller = _controller(
        storage,
        loadSchedule: () {
          requests++;
          return pending.future;
        },
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );

      final first = controller.weeklySchedule();
      final second = controller.weeklySchedule();
      expect(requests, 1);
      pending.complete({
        2: [_subject],
      });
      expect((await first)[2]!.single.id, _subject.id);
      expect((await second)[2]!.single.id, _subject.id);
      await controller.settleWrites();
      expect(storage.values[CatalogController.scheduleCacheKey], isA<Map>());

      controller.dispose();
      final cached = _controller(
        storage,
        loadSchedule: () async => throw StateError('cache should be used'),
      );
      addTearDown(cached.dispose);
      await cached.loadForAccount(
        accountId: 'one',
        contextVersion: 1,
        services: const ExternalServiceSettings(),
        fallbackHomeFeed: _feed,
      );
      expect((await cached.weeklySchedule())[2]!.single.id, _subject.id);
      expect(requests, 1);
    },
  );

  test('failed schedule reads are not cached and can be retried', () async {
    final storage = _MemoryCatalogStorage();
    var requests = 0;
    final controller = _controller(
      storage,
      loadSchedule: () async {
        requests++;
        if (requests == 1) throw StateError('temporary calendar failure');
        return {
          3: [_otherSubject],
        };
      },
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(
      accountId: 'one',
      contextVersion: 1,
      services: const ExternalServiceSettings(),
      fallbackHomeFeed: _feed,
    );

    await expectLater(controller.weeklySchedule(), throwsStateError);
    expect(storage.values, isNot(contains(CatalogController.scheduleCacheKey)));
    expect((await controller.weeklySchedule())[3]!.single.id, _otherSubject.id);
    expect(requests, 2);
  });

  test(
    'empty and failed writes allow retry, fresh days are immutable and expire',
    () async {
      final storage = _MemoryCatalogStorage()..fail = true;
      var now = DateTime(2026, 8, 1, 23, 55);
      var calls = 0;
      final c = _controller(
        storage,
        now: () => now,
        loadSchedule: () async => ++calls == 1
            ? {}
            : {
                1: [_subject],
              },
      );
      addTearDown(c.dispose);
      await _open(c);
      expect(await c.weeklySchedule(), isEmpty);
      expect((await c.weeklySchedule())[1]!.single.id, 1);
      storage.fail = false;
      final days = await c.weeklySchedule();
      expect(() => days[1]!.clear(), throwsUnsupportedError);
      await c.weeklySchedule();
      expect(calls, 3);
      now = now.add(const Duration(minutes: 10));
      await c.weeklySchedule();
      expect(calls, 4);
      now = now.add(const Duration(hours: 1));
      await c.weeklySchedule();
      expect(calls, 5);
      await _open(c, 'two');
      await c.weeklySchedule();
      expect(calls, 5);
    },
  );
  test('service change discards late response', () async {
    final old = Completer<Map<int, List<AnimeSubject>>>();
    final c = _controller(
      _MemoryCatalogStorage(),
      loadSchedule: () => old.future,
    );
    addTearDown(c.dispose);
    await _open(c);
    final result = expectLater(c.weeklySchedule(), throwsStateError);
    await c.applyServices(
      const ExternalServiceSettings(
        playbackBackendEndpoint: 'https://example.test',
        playbackBackendSelfHosted: true,
      ),
      contextVersion: 1,
    );
    old.complete({
      1: [_subject],
    });
    await result;
  });
  for (final width in [430.0, 1200.0]) {
    testWidgets('schedule retries and bypasses cache once on refresh $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final today = DateTime.now().weekday % 7;
      final pending = Completer<Map<int, List<AnimeSubject>>>();
      var calls = 0;
      final c = _controller(
        _MemoryCatalogStorage(),
        loadSchedule: () async {
          if (++calls == 1) throw StateError('offline');
          if (calls == 2) {
            return {
              today: [_subject],
            };
          }
          return pending.future;
        },
      );
      addTearDown(c.dispose);
      await _open(c);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(() => _PageController(c)),
          ],
          child: const MaterialApp(home: SchedulePage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text(_subject.title), findsWidgets);
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byTooltip('刷新时间表').first);
        await tester.pump();
      }
      expect(calls, 3);
      expect(find.text(_subject.title), findsWidgets);
      pending.complete({
        today: [_otherSubject],
      });
      await tester.pumpAndSettle();
      expect(find.text(_otherSubject.title), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  }
}
