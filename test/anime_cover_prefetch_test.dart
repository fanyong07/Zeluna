import 'dart:async';
import 'package:anime/src/catalog/anime_cover_grid.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/anime_cover_prefetch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client extends AnimeController {
  @override
  bool hasActivePlayback = false;

  @override
  Future<AnimeState> build() async => const AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: AnimeSubject(
        id: 1,
        title: '作品',
        originalTitle: '',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '',
        platform: 'TV',
        language: '',
        region: '',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 10,
      ),
      recent: [],
      recommended: [],
      index: [],
      categories: [],
      tags: [],
    ),
  );

  void optOut() {
    state = AsyncData(
      state.requireValue.copyWith(
        homePreferences: const HomePreferences(preloadAnimeCovers: false),
      ),
    );
  }
}

void main() {
  testWidgets(
    'grid queues only the next unseen size, stops for scroll, player and opt-out',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      final client = _Client();
      final started = <String>[];
      final queue = AnimeCoverPrefetch(
        load: (url) async {
          started.add(url);
        },
        networkAllows: () async => true,
        busy: () => false,
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final subjects = List.generate(
        60,
        (i) => AnimeSubject(
          id: i + 1,
          title: '作品$i',
          originalTitle: '',
          summary: '',
          coverUrl: 'https://lain.bgm.tv/pic/cover/l/ab/xy/$i.jpg',
          bannerUrl: null,
          date: '2026',
          platform: 'TV',
          language: '',
          region: '',
          status: '',
          categories: [],
          tags: [],
          totalEpisodes: 10,
        ),
      );
      subjects[9] = subjects[9].copyWith(animation: false, source: 'tmdb');
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(() => client),
            animeCoverQueueProvider.overrideWithValue(queue),
          ],
          child: MaterialApp(
            home: Center(
              child: SizedBox(
                width: 320,
                height: 400,
                child: CustomScrollView(
                  controller: controller,
                  cacheExtent: 0,
                  slivers: [
                    AnimeCoverGrid(
                      subjects: subjects,
                      child: SliverGrid.builder(
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              mainAxisExtent: 100,
                            ),
                        itemCount: subjects.length,
                        itemBuilder: (_, _) => const SizedBox(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(started, [
        for (var i = 8; i < 16; i++)
          if (i != 9) 'https://lain.bgm.tv/r/200/pic/cover/l/ab/xy/$i.jpg',
      ]);
      started.clear();
      controller.jumpTo(300);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      controller.jumpTo(700);
      await tester.pump();
      client.hasActivePlayback = true;
      await tester.pump(const Duration(seconds: 1));
      expect(started, isEmpty);
      client.hasActivePlayback = false;
      controller.jumpTo(1200);
      await tester.pump();
      client.optOut();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(started, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'native cost check fails closed on unknown, restricted and unavailable networks',
    (tester) async {
      const channel = MethodChannel('app.anime.anime/network-status');
      final messenger = tester.binding.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final answer in [null, false, true]) {
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'canPrefetchArtwork');
          return answer;
        });
        expect(await animeCoverNetworkAllows(), answer == true);
      }
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => throw MissingPluginException(),
      );
      expect(await animeCoverNetworkAllows(), isFalse);
    },
  );
  testWidgets(
    'visible art has priority and prefetch takes at most two jobs and twelve different covers',
    (tester) async {
      var visible = true;
      final started = <String>[];
      final done = <Completer<void>>[];
      final queue = AnimeCoverPrefetch(
        busy: () => visible,
        networkAllows: () async => true,
        load: (url) {
          started.add(url);
          final wait = Completer<void>();
          done.add(wait);
          return wait.future;
        },
      );
      final owner = Object();
      const inputs = [
        'a',
        'b',
        'a',
        'c',
        'd',
        'e',
        'f',
        'g',
        'h',
        'i',
        'j',
        'k',
        'l',
        'm',
        'n',
      ];
      queue.schedule(owner, inputs, active: () => true);
      await tester.pump(const Duration(milliseconds: 450));
      expect(started, isEmpty);
      visible = false;
      await tester.pump(const Duration(milliseconds: 500));
      expect(started, ['a', 'b']);
      for (var i = 0; i < 12; i++) {
        expect(started.length - i, lessThanOrEqualTo(2));
        done[i].complete();
        await tester.pump();
      }
      expect(started, [
        'a',
        'b',
        'c',
        'd',
        'e',
        'f',
        'g',
        'h',
        'i',
        'j',
        'k',
        'l',
      ]);
      queue.cancel(owner);
    },
  );

  testWidgets(
    'fast scrolling, hidden pages and playback retire queued work even with late completions',
    (tester) async {
      var active = true;
      var allowed = false;
      final calls = <String>[];
      final old = Completer<void>();
      final queue = AnimeCoverPrefetch(
        busy: () => false,
        networkAllows: () async => allowed,
        load: (s) async {
          calls.add(s);
          await old.future;
        },
      );
      final owner = Object();
      void start(String group) => queue.schedule(
        owner,
        List.generate(9, (i) => '$group$i'),
        active: () => active,
      );
      start('metered');
      await tester.pump(const Duration(seconds: 1));
      expect(calls, isEmpty);
      allowed = true;
      start('scrolling');
      await tester.pump(const Duration(milliseconds: 80));
      start('first');
      await tester.pump(const Duration(milliseconds: 400));
      expect(calls, ['first0', 'first1']);
      start('replacement');
      await tester.pump(const Duration(milliseconds: 400));
      expect(calls, hasLength(2));
      active = false;
      old.complete();
      await tester.pump();
      expect(calls, hasLength(2));
      active = true;
      start('closed');
      queue.cancel(owner);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, hasLength(2));
    },
  );
}
