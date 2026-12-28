import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_prefetch_cache.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/reviewed_hls.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/skip/episode_skip_resolver.dart';
import 'package:anime/src/player/subtitles/subtitle_store.dart';
import 'package:anime/src/player/video/native_video_controller.dart' as owned;
import 'package:anime/src/player/video/media_transport_failure.dart';
import 'package:anime/src/shared_ui/app_design.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../integration_test/support/isolated_player_environment.dart';

// Runs the real page, stream subscriptions, event ownership, timer and open
// paths. Only the platform engine/video texture and account persistence are
// isolated. Engine commands (not reducer output) are the regression oracle.
void main() {
  setUp(LocalRouteRanker.instance.resetForTesting);
  tearDown(LocalRouteRanker.instance.resetForTesting);
  for (final (count, start) in [(12, 1), (500, 275), (12, 12)]) {
    testWidgets(
      'portrait strip browses all $count episodes starting at $start without opening media',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final episodes = [
          for (int i = 1; i <= count; i++)
            AnimeEpisode(
              id: -9001 - i,
              subjectId: playerTestSubject.id,
              number: i,
              title: '测试 $i',
              airdate: null,
              duration: '180',
              description: '',
            ),
        ];
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
          initialEpisode: episodes[start - 1],
          initialLine: account.lineFor(episodes[start - 1]),
          viewport: const Size(390, 844),
          theme: ThemeData.dark().copyWith(platform: TargetPlatform.android),
        );
        account.episodeRequests.clear();
        final strip = find.descendant(
          of: find.byKey(const ValueKey('portraitPlayerDetails')),
          matching: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
        );
        await tester.ensureVisible(strip);
        await tester.pump();
        Finder card(int n) => find
            .descendant(
              of: strip,
              matching: find.text(episodes[n - 1].displayTitle),
            )
            .hitTestable();
        expect(card(start), findsWidgets);
        final scroll = tester
            .state<ScrollableState>(
              find.descendant(of: strip, matching: find.byType(Scrollable)),
            )
            .position;
        if (count == 12) {
          for (final direction in [-1, 1, -1]) {
            for (var i = 0; i < 8; i++) {
              await tester.drag(strip, Offset(direction * 260, 0));
              await tester.pump(const Duration(milliseconds: 80));
            }
            expect(card(direction < 0 ? count : 1), findsWidgets);
          }
        } else {
          expect(scroll.pixels, greaterThan(0));
          expect(card(1), findsNothing);
          expect(find.text(episodes.last.displayTitle), findsNothing);
          scroll.jumpTo(scroll.maxScrollExtent);
          await tester.pump();
        }
        final target = start == count ? 1 : count;
        if (target == 1) scroll.jumpTo(0);
        await tester.pump(const Duration(seconds: 1));
        expect(card(target), findsWidgets);
        expect(account.episodeRequests, isEmpty);
        expect(fixture.engine.opens, hasLength(1));
        await tester.tap(card(target).last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(account.episodeRequests, [episodes[target - 1].id]);
        expect(fixture.engine.opens, hasLength(2));
        expect(fixture.engine.opens.last.uri, contains('/episode-$target-'));
        expect(card(target), findsWidgets);
        expect(find.text('$target/$count'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
  for (final portrait in [false, true]) {
    testWidgets(
      'a future estimate keeps the next episode selectable (portrait=$portrait)',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final future = AnimeEpisode.fromJson({
          ...playerTestSecondEpisode.toJson(),
          'airdate': '2099-01-03T11:00:00',
        });
        final fixture = await _mount(
          tester,
          account: account,
          episodes: [playerTestEpisode, future],
          viewport: portrait ? const Size(390, 844) : const Size(1280, 800),
          theme: ThemeData.dark().copyWith(
            platform: portrait
                ? TargetPlatform.android
                : TargetPlatform.windows,
          ),
        );
        final engine = fixture.engine;
        account.episodeRequests.clear();
        final tile = find.textContaining(portrait ? '预计 2099年1月3日' : '预计 1/3');
        await tester.ensureVisible(tile);
        if (!portrait) {
          expect(
            tester
                .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
                .onNextEpisode,
            isNotNull,
          );
        }
        await tester.tap(tile);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(account.episodeRequests, contains(future.id));
        expect(engine.opens, hasLength(2));
        expect(engine.opens.last.uri, contains('/episode-2-'));
      },
    );
  }
  for (final mode in ['continuous', 'gap', 'offline']) {
    testWidgets('natural playback follows consecutive episodes only ($mode)', (
      tester,
    ) async {
      const third = AnimeEpisode(
        id: -9004,
        subjectId: -9001,
        number: 3,
        title: 'Third',
        airdate: null,
        duration: '180',
        description: '',
      );
      final account = _SequenceAccount(online: mode != 'offline');
      final fixture = await _mount(
        tester,
        account: account,
        episodes: [
          playerTestEpisode,
          third,
          if (mode != 'gap') playerTestSecondEpisode,
        ],
      );
      final engine = fixture.engine;
      account.episodeRequests.clear();
      final expected = [
        playerTestEpisode,
        if (mode == 'continuous') ...[playerTestSecondEpisode, third],
      ];
      for (final (index, episode) in expected.indexed) {
        if (index > 0) {
          expect(
            engine.opens.last.uri,
            contains('/episode-${episode.number}-'),
          );
          engine.startFollowingEpisode();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
        }
        expect(account.lastDecodedEpisode, episode.id);
        engine.progress(engine.state.duration);
        await tester.pump(const Duration(seconds: 1));
        engine.finish();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump();
      }
      expect(account.completed, expected.map((e) => e.id));
      expect(account.episodeRequests, expected.skip(1).map((e) => e.id));
      expect(engine.opens, hasLength(expected.length));
      expect(account.firstFrames, expected.length);
    });
  }

  testWidgets(
    'volume shortcuts, mute and direct adjustment share one remembered level',
    (tester) async {
      final fixture = await _mount(tester);
      PlayerBottomBar bar() => tester.widget(find.byType(PlayerBottomBar));
      Future<void> check(double volume) async {
        await tester.pump();
        expect(fixture.engine.state.volume, volume);
        expect(bar().volume, volume);
        expect(bar().muted, volume == 0);
      }

      bar().onVolumeChanged(197);
      await check(197);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await check(0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await check(200);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await check(192);
      bar().onVolumeChanged(3);
      await check(3);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await check(0);
      await bar().onMute();
      await check(3);
      bar().onVolumeChanged(0);
      await check(0);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await check(3);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  for (final fails in [false, true]) {
    testWidgets(
      'late empty lookup stop cannot fail the reopened episode (error=$fails)',
      (tester) async {
        final account = _PauseAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          subject: playerTestSubject.copyWith(source: 'direct'),
          episodes: const [playerTestEpisode, playerTestSecondEpisode],
        );
        final engine = fixture.engine;
        final switching = engine.pendingStop = Completer<void>();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump();
        expect(engine.pendingStop, isNull);

        final oldStop = engine.pendingStop = Completer<void>();
        switching.complete();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
        expect(account.episodeRequests.last, playerTestSecondEpisode.id);
        expect(engine.pendingStop, isNull);
        await tester.tap(find.byTooltip('上一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
        expect(engine.opens, hasLength(2));

        if (fails) {
          oldStop.completeError(StateError('stale stop'));
        } else {
          oldStop.complete();
        }
        await tester.pump();
        await engine.play();
        await tester.pump();
        await _expectReadyPlayback(tester, fixture);
      },
    );
  }

  for (final crossSeason in [false, true]) {
    testWidgets(
      crossSeason
          ? 'danmaku drafts stay with the season even with a reused episode key'
          : 'unsent danmaku stays with its episode until account change',
      (tester) async {
        final account = _PostingAccount();
        const episodes = [playerTestEpisode, playerTestSecondEpisode];
        await _mount(
          tester,
          account: account,
          episodes: crossSeason
              ? [
                  for (final episode in episodes)
                    AnimeEpisode.fromJson({
                      ...episode.toJson(),
                      'stableKey': 'reused',
                      'seasonNumber': episode.number,
                      'seasonEpisodeNumber': 1,
                    }),
                ]
              : episodes,
        );
        TextEditingController input() => tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .danmakuInput;
        Future<void> select(String label) async {
          await tester.tap(find.byTooltip(label).hitTestable());
          await tester.pump(const Duration(milliseconds: 150));
        }

        input().text = 'draft for first';
        await select('下一集');
        expect(input().text, isEmpty);
        input().text = 'draft for second';
        await select('上一集');
        expect(input().text, 'draft for first');
        account.refresh('account');
        await tester.pump();
        await tester.pump();
        expect(input().text, isEmpty);
        await select('下一集');
        expect(input().text, isEmpty);
        expect(account.sent, isEmpty);
      },
    );
  }

  for (final change in ['episode', 'return', 'account', 'line']) {
    testWidgets('pending danmaku stays with its visit across $change', (
      tester,
    ) async {
      final account = _PostingAccount();
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      PlayerDanmakuLayers layer() =>
          tester.widget(find.byType(PlayerDanmakuLayers));
      final send = tester
          .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
          .onSendDanmaku;
      send('pending');
      await tester.pump();
      expect(account.sent, [playerTestEpisode.id]);
      expect(layer().localComments.single.text, 'pending');
      if (change == 'account') {
        account.refresh('account');
      } else if (change == 'line') {
        await tester.tap(find.textContaining('线路 ('));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('Backup fixture'));
        await tester.pump();
        await tester.pump();
        expect(fixture.engine.opens.last.uri, Media(_backup.url!).uri);
      } else {
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 150));
        if (change == 'return') {
          await tester.tap(find.byTooltip('上一集').hitTestable());
        }
      }
      await tester.pump(const Duration(milliseconds: 150));
      final retained = change == 'line';
      account.reply.complete(
        const DanmakuComment(
          id: 'reply',
          provider: 'Zeluna',
          time: Duration(seconds: 15),
          mode: DanmakuMode.scroll,
          color: 0xffffff,
          text: 'published',
          isMine: true,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(layer().remoteComments.any((c) => c.id == 'reply'), retained);
      expect(layer().localComments.isNotEmpty, retained);
      if (!retained) {
        send('obsolete');
        expect(account.sent, [playerTestEpisode.id]);
      }
    });
  }

  testWidgets(
    'same-episode empty danmaku can be reloaded once from the open panel',
    (tester) async {
      final account = _RefreshAccount();
      await _mount(tester, account: account);
      account.enableDanmaku();
      await tester.pump();
      await tester.tap(find.byTooltip('弹幕设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final refresh = find.byKey(const ValueKey('reloadDanmaku'));
      await tester.ensureVisible(refresh);
      await tester.pump();
      expect(find.text('本集暂无弹幕'), findsOneWidget);
      expect(account.calls, [(playerTestEpisode.id, false)]);
      await tester.tap(refresh);
      await tester.pump();
      await tester.tap(refresh);
      await tester.pump();
      expect(account.calls, [
        (playerTestEpisode.id, false),
        (playerTestEpisode.id, true),
      ]);
      expect(find.text('刷新中'), findsOneWidget);
      account.ready.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('已加载 90 条弹幕'), findsOneWidget);
      final layer = tester.widget<PlayerDanmakuLayers>(
        find.byType(PlayerDanmakuLayers),
      );
      expect(layer.remoteComments.first.text, '自动弹幕第1集');
    },
  );

  for (final reopen in [true, false]) {
    testWidgets(
      'expired player panel callbacks leave a ${reopen ? 'reopened' : 'different'} drawer alone',
      (tester) async {
        final fixture = await _mount(tester);
        Future<void> settlePanel() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();
        }

        final layer = find.byType(PlayerPanelDismissLayer);
        final settings = find.byTooltip('播放设置');
        await tester.tap(settings);
        await settlePanel();
        final oldClose = tester
            .widget<PlayerPanelDismissLayer>(layer)
            .onDismiss;
        final oldBack = tester
            .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
            .onBack;
        oldClose();
        await settlePanel();
        expect(layer, findsNothing);
        await tester.tap(reopen ? settings : find.byTooltip('字幕'));
        await settlePanel();
        final active = find.byKey(
          ValueKey('player-panel-${reopen ? 'settings' : 'subtitle'}'),
        );
        expect(active, findsOneWidget);
        oldClose();
        oldBack();
        await settlePanel();
        expect(active, findsOneWidget);
        expect(layer, findsOneWidget);
        tester.widget<PlayerPanelDismissLayer>(layer).onDismiss();
        await settlePanel();
        expect(layer, findsNothing);
        expect(fixture.engine.opens, hasLength(1));
      },
    );
  }
  testWidgets('track updates only refresh an open subtitle panel', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    final previous = debugOnRebuildDirtyWidget;
    var pageBuilds = 0;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previous?.call(element, builtOnce);
      if (element.widget is PlayerPage) pageBuilds++;
    };
    final publishTrack = fixture.engine.publishTrack;

    try {
      // media-kit deduplicates equal IDs, even if a title has changed.
      publishTrack('1', 'early label');
      await tester.pump();
      publishTrack('1', 'first track');
      await tester.pump();
      await tester.pump();
    } finally {
      debugOnRebuildDirtyWidget = previous;
    }
    expect(pageBuilds, 0);
    await tester.tap(find.byTooltip('字幕'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('first track'), findsOneWidget);
    publishTrack('2', 'current track');
    await tester.pump();
    await tester.pump();
    expect(find.text('current track'), findsOneWidget);
    expect(find.text('first track'), findsNothing);
  });
  for (final change in ['rules', 'account', 'tab', 'draft']) {
    testWidgets('line panel respects later changes to $change', (tester) async {
      final account = _RotatingAccount();
      final fixture = await _mount(
        tester,
        account: account,
        subject: change == 'tab'
            ? playerTestSubject.copyWith(source: 'direct')
            : null,
      );
      tester
          .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
          .onLinePanel();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final panel = find.byType(PlaybackSourcePanel);
      Future<void> tab(String title) async {
        await tester.tap(find.byKey(ValueKey('playbackSourceMode:$title')));
        await tester.pump();
      }

      final result = account.quickResult = Completer<List<PlaybackLine>>();
      if (change == 'rules' || change == 'account') {
        final request = tester.widget<PlaybackSourcePanel>(panel).onSearch();
        await tester.pump();
        account.refresh(change);
        await tester.pump();
        await tester.pump();
        final calls = account.expandedRequests;
        result.complete([_primary]);
        await tester.pump();
        await request;
        expect(account.expandedRequests, calls);
      } else {
        if (change == 'tab') {
          await tab('搜索');
          await tester.tap(find.text('搜索全部线路'));
          await tester.pump();
        }
        await tab('直链');
        final field = find.byKey(const ValueKey('lineNetworkUrl'));
        const draft = 'https://draft.example/sample.mp4';
        await tester.enterText(field, draft);
        await tester.pump();
        if (change == 'draft') {
          account.refresh('account');
        }
        result.complete([_primary]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        if (change == 'draft') {
          expect(find.text(draft), findsNothing);
        } else {
          expect(find.text(draft), findsOneWidget);
        }
      }
      expect(fixture.engine.opens, hasLength(1));
    });
  }

  testWidgets(
    'a closed line drawer cannot search or replace playback on a reopened drawer',
    (tester) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(online: true, quick: [_primary, _backup]),
        subject: playerTestSubject.copyWith(source: 'direct'),
      );
      Future<void> toggle() async {
        tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .onLinePanel();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }

      await toggle();
      final panel = find.byType(PlaybackSourcePanel);
      final old = tester.widget<PlaybackSourcePanel>(panel);
      await toggle();
      await toggle();
      final count = fixture.account.episodeRequests.length;
      final stale = old.onSearch();
      old.onReportAd!(_primary);
      await tester.pump();
      expect(fixture.account.episodeRequests, hasLength(count));
      await stale;
      expect(fixture.engine.opens, hasLength(1));
      expect(panel, findsOneWidget);
      final current = tester.widget<PlaybackSourcePanel>(panel).onSearch();
      await tester.pump();
      expect(fixture.account.episodeRequests, hasLength(count + 1));
      await current;
    },
  );
  testWidgets(
    'the first moving clock requests video proof without waiting for a poll',
    (tester) async {
      final reading = Completer<bool>();
      var probes = 0;
      final fixture = await _mount(
        tester,
        reachFirstFrame: false,
        readDecodedFrame: () {
          probes++;
          return reading.future;
        },
      );
      expect(probes, 0);
      for (var ms = 10; ms <= 80; ms += 10) {
        fixture.engine.progress(Duration(milliseconds: ms));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(probes, 1);
      expect(fixture.account.firstFrames, 0);
      reading.complete(true);
      await tester.pump();
      expect(fixture.account.firstFrames, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(probes, 1);
    },
  );

  testWidgets(
    'two quick next taps select two episodes without seeking or toggling fullscreen',
    (tester) async {
      const third = AnimeEpisode(
        id: -9004,
        subjectId: -9001,
        number: 3,
        title: 'Third',
        airdate: null,
        duration: '180',
        description: '',
      );
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        viewport: defaultTargetPlatform == TargetPlatform.android
            ? const Size(390, 844)
            : const Size(1280, 800),
        episodes: const [playerTestEpisode, playerTestSecondEpisode, third],
      );
      account.quickResult = Completer();
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump(const Duration(milliseconds: 140));
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        account.episodeRequests,
        containsAllInOrder([playerTestSecondEpisode.id, third.id]),
      );
      expect(fixture.engine.seeks, isEmpty);
      expect(find.byTooltip('退出全屏'), findsNothing);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );
  for (final disposeInBurst in [false, true]) {
    testWidgets(
      '20 rapid episode taps keep each selection and only resolve the settled request (dispose=$disposeInBurst)',
      (tester) async {
        final account = _PauseAccount(online: true);
        await _mount(
          tester,
          account: account,
          episodes: const [
            playerTestEpisode,
            playerTestSecondEpisode,
            AnimeEpisode(
              id: -9004,
              subjectId: -9001,
              number: 3,
              title: 'Third',
              airdate: null,
              duration: '180',
              description: '',
            ),
          ],
        );
        account.quickResult = Completer();
        account.episodeRequests.clear();
        for (var i = 0; i < 20; i++) {
          final action = (i % 4 < 2) ? '下一集' : '上一集';
          await tester.tap(find.byTooltip(action).hitTestable());
          await tester.pump(const Duration(milliseconds: 135));
        }
        if (disposeInBurst) await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 420));
        await tester.pump();
        expect(account.episodeRequests, [
          playerTestSecondEpisode.id,
          -9004,
          if (!disposeInBurst) playerTestEpisode.id,
        ]);
      },
    );
  }

  testWidgets(
    'cold open is kept, automatic skip is once per episode, rewind exposes only the contextual pill',
    (tester) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(introStartSeconds: 20, introSeconds: 50),
      );
      final pill = find.byKey(const ValueKey('playerSkipSegmentPill'));
      expect(find.byKey(const ValueKey('playerQuickSkipIntro')), findsNothing);
      expect(find.text('+85s'), findsNothing);
      expect(pill, findsNothing);
      expect(fixture.engine.seeks, isEmpty);
      fixture.engine.progress(const Duration(seconds: 20));
      await tester.pump();
      await tester.pump();
      expect(fixture.engine.seeks, [const Duration(seconds: 50)]);
      fixture.engine.progress(const Duration(seconds: 25));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(pill, findsOneWidget);
      expect(find.text('跳过片头 → 00:50'), findsOneWidget);
      expect(fixture.engine.seeks, hasLength(1));
      await tester.tap(pill);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(fixture.engine.seeks, [
        const Duration(seconds: 50),
        const Duration(seconds: 50),
      ]);
      expect(pill, findsNothing);
    },
  );
  testWidgets(
    'online ED with 15 seconds of post-credits seeks rather than switching episodes',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
        skipPayload:
            '{"found":true,"segments":[{"type":"ed","start":80,"end":165}]}',
      );
      fixture.engine.progress(const Duration(seconds: 100));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(fixture.engine.seeks, isEmpty);
      final pill = find.byKey(const ValueKey('playerSkipSegmentPill'));
      expect(find.text('跳过片尾 → 02:45'), findsOneWidget);
      await tester.tap(pill);
      await tester.pump();
      expect(fixture.engine.seeks, [const Duration(seconds: 165)]);
      expect(
        account.episodeRequests,
        isNot(contains(playerTestSecondEpisode.id)),
      );
    },
  );
  testWidgets(
    'recognized OP and ED follow their own switches; only an intentional replay can revisit OP',
    (tester) async {
      final account = _PauseAccount(
        online: true,
        autoSkipOp: true,
        autoSkipEd: true,
      );
      final fixture = await _mount(
        tester,
        account: account,
        skipPayload:
            '{"found":true,"segments":[{"type":"op","start":24,"end":64},{"type":"ed","start":100,"end":160}]}',
      );
      expect(fixture.engine.seeks, isEmpty);
      for (final t in [24, 30, 100]) {
        fixture.engine.progress(Duration(seconds: t));
        await tester.pump();
        await tester.pump();
      }
      expect(fixture.engine.seeks, [
        const Duration(seconds: 64),
        const Duration(seconds: 160),
      ]);
    },
  );
  testWidgets(
    'hidden chrome still offers terminal ED; ignore applies only to this episode and type',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
        skipPayload:
            '{"found":true,"segments":[{"type":"recap","start":18,"end":38},{"type":"ed","start":115,"end":178}]}',
      );
      fixture.engine.progress(const Duration(seconds: 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byTooltip('本集忽略前情'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('playerSkipSegmentPill')), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('playerGestureSurface'))),
      );
      await tester.pump();
      fixture.engine.progress(const Duration(seconds: 115));
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byTooltip('播放设置').hitTestable(), findsNothing);
      await mouse.removePointer();
      expect(find.text('跳过片尾 · 下一集').hitTestable(), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('playerSkipSegmentPill')));
      await tester.pump();
      await tester.pump();
      expect(account.episodeRequests, contains(playerTestSecondEpisode.id));
    },
  );
  testWidgets('a resume beyond the intro is never replaced by an OP seek', (
    tester,
  ) async {
    const resume = Duration(seconds: 90);
    final fixture = await _mount(
      tester,
      account: _PauseAccount(introSeconds: 30),
      resumePosition: resume,
    );
    fixture.engine.progress(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 1));
    expect(fixture.engine.seeks, contains(resume));
    expect(fixture.engine.seeks, isNot(contains(const Duration(seconds: 30))));
  });

  for (final (change, crossesThreshold) in [
    ('none', true),
    ('none', false),
    ('account', false),
    ('offline account', false),
    ('rules', false),
  ]) {
    testWidgets(
      change == 'none'
          ? 'Bangumi write at ${crossesThreshold ? '85%' : 'end'} does not block the next episode'
          : 'Bangumi and auto-next respect the original open across $change',
      (tester) async {
        final subject = AnimeSubject.fromJson({'id': 41, 'title': '进度同步'});
        final episode = AnimeEpisode.fromJson({
          'id': 72,
          'number': 1,
          'subjectId': 41,
        });
        final next = AnimeEpisode.fromJson({
          'id': 73,
          'number': 2,
          'subjectId': 41,
        });
        final line = PlaybackLine(
          id: 'sync-primary',
          episodeId: 72,
          providerId: _primary.providerId,
          providerName: _primary.providerName,
          title: _primary.title,
          quality: _primary.quality,
          format: _primary.format,
          url: _primary.url,
          available: true,
          clientVerified: true,
        );
        final response = Completer<http.Response>();
        final writes = <String>[];
        final repository = BangumiMetadataRepository(
          accessCredentialProvider: () async =>
              const BangumiAccessCredential(token: 'player-test'),
          client: MockClient((req) async {
            expect(req.method, 'PUT');
            writes.add(req.url.path);
            return response.future;
          }),
        );
        final account = _RotatingAccount(
          online: change != 'offline account',
          quick: [line],
          outroSeconds: change == 'none' ? 1 : 0,
          syncProgress: true,
        );
        final fixture = await _mount(
          tester,
          account: account,
          subject: subject,
          episodes: [episode, next],
          initialLine: line,
          bangumi: repository,
        );
        fixture.engine.progress(
          const Duration(seconds: 152),
        ); // 152 / 180 < 85%
        await tester.pump();
        expect(writes, isEmpty);
        if (change != 'none') {
          account.refresh(change == 'offline account' ? 'account' : change);
          await tester.pump();
          expect(fixture.engine.opens, hasLength(1));
          expect(fixture.engine.state.playing, isTrue);
        }
        if (crossesThreshold) {
          fixture.engine.progress(const Duration(seconds: 153));
          await tester.pump();
          expect(writes, ['/v0/users/-/collections/-/episodes/72']);
        }
        fixture.engine.finish();
        await tester.pump();
        await tester.pump();
        if (change == 'account' || change == 'offline account') {
          expect(writes, isEmpty);
          expect(account.episodeRequests, isNot(contains(next.id)));
        } else {
          expect(writes, ['/v0/users/-/collections/-/episodes/72']);
          expect(account.episodeRequests, contains(next.id));
        }
        response.complete(http.Response('', 204));
        await tester.pump();
      },
    );
  }

  for (final online in [true, false]) {
    testWidgets(
      'natural EOF retires late errors and timeline (online=$online)',
      (tester) async {
        final fixture = await _mount(
          tester,
          account: _PauseAccount(online: online, quick: [_primary, _backup]),
        );
        final engine = fixture.engine;
        engine.progress(engine.state.duration);
        await tester.pump(const Duration(seconds: 1));
        engine.finish();
        await tester.pump();
        engine.progress(const Duration(seconds: 28));
        engine.fail('late error from the completed open');
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(engine.opens, hasLength(1));
        expect(find.text('0:28 / 3:00'), findsNothing);
        // A new Play after the terminal frame is a fresh attempt.
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        await tester.pump();
        expect(engine.opens, hasLength(2));
        expect(engine.opens.last.uri, engine.opens.first.uri);
        expect(engine.state.playing, isTrue);
        expect(engine.seeks, isNot(contains(engine.state.duration)));
      },
    );
  }

  testWidgets('a late playing event cannot reverse manual pause', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    _pauseCommand(tester)();
    await tester.pump();
    await fixture.engine.play();
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.state.playing, isFalse);
    expect(find.byTooltip('播放'), findsWidgets);
    expect(fixture.engine.opens, hasLength(1));
  });

  testWidgets(
    'silent premature EOF recovers the same episode and preserves its position',
    (tester) async {
      final account = _PauseAccount(online: true, outroSeconds: 1);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      fixture.engine.progress(const Duration(seconds: 70));
      fixture.engine.buffered(const Duration(seconds: 71));
      await tester.pump();
      fixture.engine.finish();
      await tester.pump();
      await tester.pump();
      expect(
        account.episodeRequests,
        isNot(contains(playerTestSecondEpisode.id)),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(fixture.engine.opens.length, greaterThan(1));
      expect(fixture.engine.opens.last.uri, fixture.engine.opens.first.uri);
      fixture.engine.progress(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.seeks, contains(const Duration(seconds: 70)));
    },
  );

  for (final lateError in [false, true]) {
    testWidgets(
      'Pause wins over a queued ${lateError ? "truncated" : "end"} signal',
      (tester) async {
        final account = _PauseAccount(online: true, outroSeconds: 1);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: const [playerTestEpisode, playerTestSecondEpisode],
        );
        final time = Duration(seconds: lateError ? 71 : 178);
        final pause = _pauseCommand(tester);
        fixture.engine.progress(time);
        fixture.engine.buffered(time);
        await tester.pump();
        pause();
        fixture.engine.finish();
        await tester.pump();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect(
          account.episodeRequests,
          isNot(contains(playerTestSecondEpisode.id)),
        );
        expect(fixture.engine.opens, hasLength(1));
        expect(fixture.engine.state.playing, isFalse);
        expect(find.textContaining('播放中断'), findsNothing);
      },
    );
  }

  for (final sleepAtEnd in [false, true]) {
    testWidgets('ED: ${sleepAtEnd ? '睡眠定时优先于自动下一集' : '跨过阈值才切换到正确的下一集'}', (
      tester,
    ) async {
      final account = _PauseAccount(online: true, outroSeconds: 20);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      if (sleepAtEnd) {
        await tester.tap(find.byTooltip('播放设置'));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        tester
            .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
            .sleepTimer!
            .setEndOfEpisode();
        await tester.pump();
        expect(
          find.byKey(const ValueKey('playerSleepTimerBadge')),
          findsOneWidget,
        );
      }
      fixture.engine.progress(const Duration(seconds: 159));
      await tester.pump();
      expect(fixture.engine.state.playing, isTrue);
      expect(
        account.episodeRequests,
        isNot(contains(playerTestSecondEpisode.id)),
      );
      fixture.engine.progress(const Duration(seconds: 160));
      await tester.pump();
      await tester.pump();
      if (sleepAtEnd) {
        expect(fixture.engine.state.playing, isFalse);
        expect(
          find.byKey(const ValueKey('playerSleepTimerBadge')),
          findsNothing,
        );
        fixture.engine.finish();
        await tester.pump();
        expect(
          account.episodeRequests,
          isNot(contains(playerTestSecondEpisode.id)),
        );
      } else {
        expect(account.episodeRequests, contains(playerTestSecondEpisode.id));
      }
    });
  }

  testWidgets(
    'Android PiP removes player chrome and drawers without reopening the decoder',
    (tester) async {
      const channel = MethodChannel('app.anime.anime/pip');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final fixture = await _mount(tester, viewport: const Size(390, 844));
      expect(find.byKey(const ValueKey('playerPipButton')), findsOneWidget);
      Future<void> change(bool active) async {
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall('onPipChanged', active)),
          (_) {},
        );
        await tester.pump();
      }

      await tester.tap(find.byTooltip('播放设置'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await change(true);
      expect(find.byType(PlaybackSettingsView), findsNothing);
      expect(find.byType(PlayerBottomBar), findsNothing);
      expect(find.byKey(const ValueKey('playerPipButton')), findsNothing);
      expect(find.byType(Video), findsOneWidget);
      expect(find.byType(PlayerDanmakuLayers), findsOneWidget);
      await change(false);
      expect(find.byType(PlayerBottomBar), findsOneWidget);
      expect(fixture.engine.opens, hasLength(1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'mobile progress ticks rebuild canvas, not page and route lists',
    (tester) async {
      final fixture = await _mount(tester, viewport: const Size(390, 844));
      final builds = <String, int>{};
      final previousCallback = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        previousCallback?.call(element, builtOnce);
        final name = element.widget.runtimeType.toString();
        builds.update(name, (value) => value + 1, ifAbsent: () => 1);
      };
      try {
        for (var tick = 1; tick <= 30; tick++) {
          fixture.engine.progress(Duration(milliseconds: 15000 + tick * 50));
          fixture.engine.buffered(Duration(milliseconds: 45000 + tick * 100));
          await tester.pump(const Duration(milliseconds: 50));
        }
      } finally {
        debugOnRebuildDirtyWidget = previousCallback;
      }
      // Real page and native event guard, no substituted progress widget.
      expect(builds['_PlayerCanvas'] ?? 0, greaterThanOrEqualTo(29));
      expect(builds['_PlayerHeader'] ?? 0, 0, reason: '$builds');
      expect(builds['PlayerGestureSurface'] ?? 0, 0, reason: '$builds');
      expect(
        tester
            .widget<PlayerGestureSurface>(find.byType(PlayerGestureSurface))
            .position,
        const Duration(milliseconds: 16500),
      );
      expect(builds['Video'] ?? 0, 0, reason: '$builds');
      expect(builds['_MobilePlayerControls'] ?? 0, 0, reason: '$builds');
      expect(builds['DanmakuQuickSwitch'] ?? 0, 0, reason: '$builds');
      expect(builds['_BufferedSeekBar'] ?? 0, greaterThanOrEqualTo(29));
      expect(builds['PlayerPage'] ?? 0, 0, reason: '$builds');
      expect(builds['_ResponsivePlayerLayout'] ?? 0, 0, reason: '$builds');
      expect(builds['_PortraitPlayerDetails'] ?? 0, 0, reason: '$builds');
      expect(builds['PortraitPlaybackLineList'] ?? 0, 0, reason: '$builds');
      expect(find.text('0:16 / 3:00'), findsWidgets);
      expect(fixture.engine.opens, hasLength(1));
    },
  );

  testWidgets('timeline ticks reuse the header and input callbacks', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    PlayerBottomBar bar() => tester.widget(find.byType(PlayerBottomBar));
    Widget subtitle() =>
        tester.widget(find.byKey(const ValueKey('playerSubtitles')));
    final first = bar();
    final headerButton = subtitle();
    final playButton = _pauseCommand(tester);
    for (var second = 16; second <= 45; second++) {
      fixture.engine.progress(Duration(seconds: second));
      await tester.pump();
      await tester.pump();
      expect(bar().position, Duration(seconds: second));
      expect(subtitle(), same(headerButton));
      expect(bar().onSendDanmaku, same(first.onSendDanmaku));
      expect(bar().onFullscreen, same(first.onFullscreen));
      expect(_pauseCommand(tester), same(playButton));
    }
    _pauseCommand(tester)();
    await tester.pump();
    expect(bar().playing, isFalse);
  });

  testWidgets(
    'a pending background lookup cannot cover a prefetched first frame',
    (tester) async {
      final account = _PauseAccount(online: true)
        ..quickResult = Completer<List<PlaybackLine>>();
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
        viewport: const Size(390, 844),
      );
      PlayerBottomBar bar() => tester.widget(find.byType(PlayerBottomBar));
      expect(bar().loadingLine, isTrue);
      expect(account.episodeRequests, [playerTestEpisode.id]);
      fixture.engine.progress(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(account.firstFrames, 1);
      expect(account.expanded.hasListener, isTrue);
      expect(find.text('正在查找可播放线路…'), findsNothing);
      expect(bar().loadingLine, isFalse);
      account.quickResult!.complete([_primary, _backup]);
      await tester.pump();
      expect(fixture.engine.opens, hasLength(1));
      expect(fixture.engine.state.playing, isTrue);
    },
  );

  testWidgets(
    'first frame fills the full inventory without replacing healthy playback',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(tester, account: account);
      expect(account.expanded.hasListener, isTrue);
      final opens = fixture.engine.opens.length;
      final originalUri = fixture.engine.opens.last.uri;
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [_primary, _backup],
          completedRules: 1,
          totalRules: 1,
          phase: PlaybackLineLookupPhase.complete,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(fixture.engine.opens, hasLength(opens));
      expect(fixture.engine.opens.last.uri, originalUri);
      expect(fixture.engine.state.playing, isTrue);
    },
  );

  for (final change in ['account', 'rules']) {
    testWidgets(
      'only the current viewer can warm the next episode after $change',
      (tester) async {
        final account = _RotatingAccount(rememberLine: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: const [playerTestEpisode, playerTestSecondEpisode],
        );
        account.refresh(change);
        await tester.pump();
        await tester.pump();
        fixture.engine.buffered(fixture.engine.state.duration);
        fixture.engine.progress(const Duration(seconds: 30));
        await tester.pump();
        await tester.pump(const Duration(seconds: 15));
        expect(
          account.warmed,
          change == 'account' ? isEmpty : [playerTestSecondEpisode.id],
        );
        expect(fixture.engine.opens, hasLength(1));
      },
    );
  }

  for (final change in ['account', 'rules', 'cache', 'paused']) {
    testWidgets('active inventory after $change change', (tester) async {
      final account = _RotatingAccount(
        rememberLine: change == 'account',
        quick: const [_primary, _backup],
      );
      final fixture = await _mount(tester, account: account);
      final engine = fixture.engine;
      if (change == 'paused') _pauseCommand(tester)();
      account.refresh(change);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      expect(engine.opens, hasLength(1));
      expect(engine.state.playing, change != 'paused');
      expect(account.episodeRequests, hasLength(1));
      engine.fail('active line ended after settings change');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      if (change == 'paused') {
        expect(engine.opens, hasLength(1));
        expect(engine.state.playing, isFalse);
      } else {
        final fresh = account.lineFor(playerTestEpisode);
        expect(engine.opens, hasLength(2));
        expect(
          engine.opens.last.uri,
          change == 'cache' ? _backup.url : fresh.url,
        );
      }
    });
  }

  for (final change in ['account', 'rules']) {
    testWidgets('first frame after a dispatched open crosses $change', (
      tester,
    ) async {
      var ready = false;
      final account = _RotatingAccount();
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
        readDecodedFrame: () async => ready,
      );
      expect(account.firstFrames, 0);
      account.refresh(change);
      await tester.pump();
      ready = true;
      fixture.engine.progress(const Duration(seconds: 15));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      expect(fixture.engine.opens, hasLength(1));
      expect(fixture.engine.state.playing, isTrue);
      expect(account.firstFrames, change == 'account' ? 0 : 1);
    });
  }

  for (final manual in [false, true]) {
    testWidgets('source revision retires a pending probe, manual=$manual', (
      tester,
    ) async {
      final old = Completer<List<PlaybackLine>>();
      final account = _RotatingAccount()
        ..verification = Completer<PlaybackLine>()
        ..quickResult = old;
      final fixture = await _mount(
        tester,
        account: account,
        initialLine: _unverifiedBackup,
        reachFirstFrame: false,
      );
      if (manual) {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pump();
      }
      final probe = account.lastVerificationToken!;
      account.quickResult = null;
      for (var i = 0; i < 12; i++) {
        account.refresh('rules');
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(probe.isCancelled, isTrue);
      expect(account.episodeRequests, hasLength(1));
      old.complete([_backup]);
      account.verification!.complete(_backup);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(account.episodeRequests, hasLength(manual ? 1 : 2));
      if (manual) {
        expect(fixture.engine.opens, isEmpty);
      } else {
        expect(fixture.engine.opens.single.uri, Media(_primary.url!).uri);
      }
    });
  }

  testWidgets('stale lookup cannot start verification before page rebuild', (
    tester,
  ) async {
    final old = Completer<List<PlaybackLine>>();
    final account = _RotatingAccount()..quickResult = old;
    final fixture = await _mount(
      tester,
      account: account,
      initialLine: null,
      reachFirstFrame: false,
    );
    account.quickResult = null;
    account.refresh('account');
    old.complete([_unverifiedBackup]);
    await tester.idle();
    expect(account.inventoryChecks, 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(fixture.engine.opens.single.uri, Media(_primary.url!).uri);
  });

  testWidgets('retired native preparation cannot dispatch a media request', (
    tester,
  ) async {
    final delayed = Completer<void>();
    var preparations = 0;
    final account = _RotatingAccount()..quickResult = Completer();
    account.quickResult!.complete([_backup]);
    final fixture = await _mount(
      tester,
      account: account,
      initialLine: null,
      reachFirstFrame: false,
      prepareMedia:
          (
            resource, {
            required headers,
            format = '',
            publicHttpOnly = false,
            onFailure,
          }) async {
            if (preparations++ == 0) await delayed.future;
            return Media(resource, httpHeaders: headers);
          },
    );
    expect(preparations, 1);
    account.quickResult = null;
    account.refresh('account');
    await tester.pump();
    delayed.complete();
    await tester.pump();
    expect(fixture.engine.opens, isEmpty);
    await tester.pump(const Duration(milliseconds: 300));
    expect(fixture.engine.opens.single.uri, Media(_primary.url!).uri);
  });

  for (final mode in [
    'rejected',
    'late retry',
    'late rejection',
    'retired open',
  ]) {
    testWidgets('a removed request cannot trap automatic recovery: $mode', (
      tester,
    ) async {
      final spare = PlaybackLine(
        id: _unverifiedBackup.id,
        episodeId: _unverifiedBackup.episodeId,
        providerId: _unverifiedBackup.providerId,
        providerName: _unverifiedBackup.providerName,
        title: _unverifiedBackup.title,
        quality: 'Original',
        format: 'avi',
        url: 'http://127.0.0.1:1/different.avi',
        available: true,
        serverVerified: true,
        requiresClientProbe: true,
        cacheState: 'stale',
      );
      final first = Completer<PlaybackLine>();
      final calls = <String?>[];
      final account = _PauseAccount(online: true, autoSwitch: true)
        ..verification = first
        ..quickResult = Completer<List<PlaybackLine>>()
        ..onCheck = (line) async {
          calls.add(line.url);
          if (calls.length == 1) return first.future;
          // Bound the old retry loop so a regression fails without hanging.
          return line.withEvidence(
            outcome: line.url == spare.url
                ? ClientProbeOutcome.passed
                : ClientProbeOutcome.retryable,
          );
        };
      const at = Duration(seconds: 43);
      final fixture = await _mount(
        tester,
        account: account,
        initialLine: _unverifiedBackup,
        resumePosition: at,
        reachFirstFrame: false,
      );
      final retired = mode == 'retired open';
      final failed = mode == 'rejected';
      account.quickResult!.complete(retired ? [_backup] : []);
      await tester.pump();
      if (!retired) {
        expect(account.expanded.hasListener, isTrue);
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [failed ? _unverifiedBackup : _backup, spare],
            completedRules: 1,
            totalRules: 1,
            phase: PlaybackLineLookupPhase.complete,
          ),
        );
        await tester.pump();
        expect(fixture.engine.opens, isEmpty);
      }
      first.complete(
        _unverifiedBackup.withEvidence(
          outcome: mode == 'late retry'
              ? ClientProbeOutcome.retryable
              : ClientProbeOutcome.rejected,
          sourceErrorCategory: mode == 'late retry'
              ? 'hls_segment_failed'
              : 'http_404',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(calls, [_unverifiedBackup.url, if (failed) spare.url]);
      expect(fixture.engine.opens.single.uri, failed ? spare.url : _backup.url);
      if (!retired) {
        expect(fixture.engine.state.playlist.medias.single.start, at);
      }
    });
  }

  for (final mode in [
    'promotion',
    'clean first',
    'changed URL',
    'changed headers',
    'no failure',
    'no reason',
    'withdrawn',
    'disabled',
    'paused',
    'resume',
    'manual',
    'burned in only',
    'needs reserve',
    'other episode',
  ]) {
    testWidgets('expanded stale startup before dispatch ($mode)', (
      tester,
    ) async {
      PlaybackLine row(String id, {bool changed = false}) => PlaybackLine(
        id: id,
        episodeId: id == 'promo' && mode == 'other episode'
            ? playerTestSecondEpisode.id
            : playerTestEpisode.id,
        providerId: id,
        providerName: id,
        title: id,
        quality: '1080P',
        format: 'hls',
        url:
            'https://$id.example/${changed && mode == 'changed URL' ? 'new' : 'film'}.m3u8',
        headers: changed && mode == 'changed headers'
            ? const {'Referer': 'https://other.example/'}
            : const {},
        available: true,
        serverVerified: true,
        cacheState: 'stale',
        clientVerified: id != _backup.id,
      );
      final stale = row(_backup.id);
      final promo = row('promo').withEvidence(
        captionEvidence: RouteAdRisk.promotion,
        startupProfile: mode == 'needs reserve'
            ? PlaybackStartupProfile.hlsLargeOpening
            : null,
      );
      final clean = row('clean');
      final burned = row(
        'burned',
      ).withEvidence(captionEvidence: RouteAdRisk.burnedIn);
      final gate = Completer<PlaybackLine>();
      final account = _PauseAccount(
        online: true,
        quick: const [],
        autoSwitch: mode != 'disabled',
      )..verification = gate;
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(
          source: 'tmdb:movie:157336',
          animation: false,
        ),
        initialLine: null,
        reachFirstFrame: false,
        resumePosition: mode == 'resume' ? const Duration(seconds: 43) : null,
      );
      Future<void> publish(int done, List<PlaybackLine> lines) async {
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: lines,
            withdrawn: done == 1 && mode == 'withdrawn' ? [stale] : const [],
            completedRules: done,
            totalRules: 4,
            phase: done == 0
                ? PlaybackLineLookupPhase.discovery
                : PlaybackLineLookupPhase.verification,
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      // Stale open at +2548 ms. Its scan fails at +2926 ms, then a
      // verified fallback arrives at +4407 ms while the forced check hangs.
      await publish(0, [stale]);
      await tester.pump(const Duration(milliseconds: 1999));
      expect(account.blockedVerifications, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(account.blockedVerifications, 1);
      final original = account.lastVerificationToken!;
      if (mode == 'manual') {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pump();
        expect(account.blockedVerifications, 2);
      } else if (mode == 'paused') {
        // Before dispatch the play button is Resume. The sleep timer
        // issues a real Pause command even before the first frame.
        await tester.tap(find.byTooltip('播放设置'));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        tester
            .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
            .sleepTimer!
            .onTriggered();
      }
      await tester.pump(Duration(milliseconds: mode == 'paused' ? 28 : 378));
      final evidence = [
        if (mode == 'no failure')
          stale
        else if (mode != 'withdrawn')
          row(_backup.id, changed: true).withEvidence(
            outcome: ClientProbeOutcome.retryable,
            diagnosticStatus: PlaybackDiscoveryStatus.clientProbeRequired,
            sourceErrorCategory: mode == 'no reason'
                ? ''
                : 'hls_segment_failed',
          ),
      ];
      await publish(1, evidence);
      expect(fixture.engine.opens, isEmpty);
      await tester.pump(const Duration(milliseconds: 1481));
      await publish(2, [
        ...evidence,
        if (mode == 'burned in only' || mode == 'clean first') burned,
        if (mode != 'burned in only') promo,
        if (mode == 'clean first') clean,
      ]);
      final winner = mode == 'clean first'
          ? clean
          : mode == 'promotion'
          ? promo
          : null;
      expect(
        original.isCancelled,
        winner != null || mode == 'paused' || mode == 'manual',
      );
      final opens = fixture.engine.opens;
      expect(opens.map((m) => m.uri), [if (winner != null) winner.url]);
      if (mode == 'promotion') {
        await tester.pump(const Duration(milliseconds: 69));
        await publish(3, [...evidence, promo, burned]);
      }
      gate.complete(stale.withEvidence(outcome: ClientProbeOutcome.passed));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(opens.map((m) => m.uri), [
        if (mode != 'paused') (winner ?? stale).url,
      ]);
    });
  }

  testWidgets('quick local verification replaces a pending unchecked startup', (
    tester,
  ) async {
    final account = _PauseAccount(online: true)
      ..verification = Completer<PlaybackLine>()
      ..quickResult = Completer<List<PlaybackLine>>();
    final fixture = await _mount(
      tester,
      account: account,
      initialLine: _unverifiedBackup,
      reachFirstFrame: false,
    );
    expect(account.blockedVerifications, 1);
    final initialToken = account.lastVerificationToken!;
    account.quickResult!.complete([_backup]);
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.opens.single.uri, _backup.url);
    expect(initialToken.isCancelled, isTrue);
    account.verification!.complete(_unverifiedBackup);
    await tester.pump();
    expect(fixture.engine.opens, hasLength(1));
    await _expectReadyPlayback(tester, fixture);
  });

  for (final width in [320.0, 390.0, 412.0]) {
    testWidgets(
      'portrait loading status leaves the timeline clear at $width',
      (tester) async {
        final account = _PauseAccount(online: true)
          ..verification = Completer<PlaybackLine>()
          ..quickResult = Completer<List<PlaybackLine>>();
        await _mount(
          tester,
          account: account,
          initialLine: _unverifiedBackup,
          viewport: Size(width, 844),
          reachFirstFrame: false,
        );
        final label = find.textContaining(RegExp('正在连接|正在查找可播放'));
        final clock = find.textContaining(RegExp(r'^0:00 / '));
        expect(label, findsOneWidget);
        expect(clock, findsOneWidget);
        expect(
          tester.getBottomLeft(label).dy,
          lessThan(tester.getTopLeft(clock).dy),
          reason: 'The status must fit between title and time controls.',
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  for (final autoSwitch in [false, true]) {
    testWidgets('quick verified alternative obeys auto-switch $autoSwitch', (
      tester,
    ) async {
      final account = _PauseAccount(online: true, autoSwitch: autoSwitch)
        ..verification = Completer<PlaybackLine>()
        ..quickResult = Completer<List<PlaybackLine>>();
      final fixture = await _mount(
        tester,
        account: account,
        initialLine: _unverifiedBackup,
        reachFirstFrame: false,
      );
      final initialToken = account.lastVerificationToken!;
      account.quickResult!.complete([_primary]);
      await tester.pump();
      await tester.pump();
      expect(fixture.engine.opens, hasLength(autoSwitch ? 1 : 0));
      expect(initialToken.isCancelled, autoSwitch);
      account.verification!.complete(_backup);
      await tester.pump();
      await tester.pump();
      expect(fixture.engine.opens, hasLength(1));
      expect(
        fixture.engine.opens.single.uri,
        Media(autoSwitch ? _primary.url! : _backup.url!).uri,
      );
      await _expectReadyPlayback(tester, fixture);
    });
  }

  testWidgets('manual reload owns startup over an older quick result', (
    tester,
  ) async {
    final account = _PauseAccount(online: true)
      ..verification = Completer<PlaybackLine>()
      ..quickResult = Completer<List<PlaybackLine>>();
    final fixture = await _mount(
      tester,
      account: account,
      initialLine: _unverifiedBackup,
      reachFirstFrame: false,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pump();
    expect(account.blockedVerifications, 2);
    account.quickResult!.complete([_primary]);
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.opens, isEmpty);
    account.verification!.complete(_backup);
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.opens.single.uri, _backup.url);
    await _expectReadyPlayback(tester, fixture);
  });

  testWidgets(
    'cancelled open verification never opens the unchecked original',
    (tester) async {
      final account = _PauseAccount(online: true, quick: [_unverifiedBackup]);
      final fixture = await _mount(tester, account: account);
      account.verification = Completer<PlaybackLine>();
      fixture.engine.fail('verify backup before opening it');
      await tester.pump();
      expect(account.blockedVerifications, 1);
      account.lastVerificationToken!.cancel();
      account.verification!.complete(_unverifiedBackup);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.opens, hasLength(1));
    },
  );

  testWidgets('missing opening respects disabled automatic switching', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(
        online: true,
        autoSwitch: false,
        quick: [_primary, _backup],
      ),
      reachFirstFrame: false,
    );
    fixture.native.onTransportFailure!(
      const MediaTransportFailure(
        MediaTransportFailureKind.connection,
        manifest: false,
        openingMissing: true,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.state.playing, isFalse);
    expect(fixture.account.firstFrames, 0);
    expect(find.textContaining('片头加载失败'), findsWidgets);
  });

  for (final mode in [
    'failed',
    'blocked',
    'opening',
    'transient',
    'paused',
    'unknown',
    'retired error',
  ]) {
    testWidgets(
      'confirmed pre-frame transport failure demotes one route ($mode)',
      (tester) async {
        PlaybackLine route(String name) => PlaybackLine(
          id: name,
          episodeId: -9002,
          providerId: name,
          providerName: name,
          title: name,
          quality: '1080p',
          format: 'mp4',
          animeMirror: true,
          url: 'https://a.byteimg.com/${Uri.encodeComponent(name)}.mp4',
          available: true,
          serverVerified: true,
          clientVerified: true,
        );
        final main = route('源A-4');
        final spare = route('源A-2');
        final fixture = await _mount(
          tester,
          initialLine: main,
          account: _PauseAccount(online: true, quick: [main, spare]),
          reachFirstFrame: false,
        );
        final ranker = LocalRouteRanker.instance;
        expect(ranker.recentlyInterrupted(main), isFalse);
        if (mode == 'paused') {
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
        }
        if (mode != 'retired error') {
          await tester.pump(const Duration(milliseconds: 751));
        }
        fixture.native.onTransportFailure!(
          MediaTransportFailure(
            mode == 'unknown'
                ? MediaTransportFailureKind.unknown
                : MediaTransportFailureKind.connection,
            manifest: false,
            segmentBlocked: mode == 'blocked',
            openingMissing: mode == 'opening',
          ),
        );
        if (mode == 'failed' ||
            mode == 'unknown' ||
            mode == 'paused' ||
            mode == 'retired error') {
          fixture.engine.fail('transport ended before the first frame');
        } else if (mode == 'transient') {
          fixture.engine.progress(const Duration(milliseconds: 800));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        final didFail =
            mode == 'blocked' || mode == 'failed' || mode == 'opening';
        expect(ranker.recentlyInterrupted(main), didFail);
        expect(ranker.recentlyInterrupted(spare), isFalse);
        expect(ranker.isAdDemoted(main), isFalse);
        if (didFail) expect(fixture.engine.opens.last.uri, spare.url);
        if (mode == 'retired error') expect(fixture.engine.opens, hasLength(1));
      },
    );
  }

  for (final mode in [
    'peer',
    'last resort',
    'single source',
    'disabled',
    'resume',
    'non-animation',
    'manual',
    'paused',
    'early finish',
  ]) {
    testWidgets('episode length during expanded startup ($mode)', (
      tester,
    ) async {
      PlaybackLine row(String id, double seconds, {bool blocked = false}) =>
          PlaybackLine(
            id: id,
            providerName: id,
            providerId: 'rule:$id',
            episodeId: playerTestEpisode.id,
            title: id,
            format: 'HLS',
            quality: 'Original',
            queryLocation: 'local',
            url: 'https://$id.example.test/source.m3u8',
            available: true,
            clientVerified: true,
            captionAdRisk: blocked,
            latency: Duration(milliseconds: id == 'long' ? 2804 : 3020),
            vodSeconds: seconds,
          );
      final original = row('long', 6739.983);
      final sibling = row('normal', 1715.559);
      final account = _PauseAccount(
        online: true,
        autoSwitch: mode != 'disabled',
        quick: const [],
      );
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(
          source: 'integration',
          animation: mode != 'non-animation',
        ),
        initialLine: null,
        reachFirstFrame: false,
        resumePosition: mode == 'resume' ? const Duration(minutes: 2) : null,
      );
      Future<void> publish({bool ready = false, bool finish = false}) async {
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [
              original,
              if (mode != 'single source') ...[
                row('one', 1643.750, blocked: true),
                row('two', 1713.133, blocked: true),
                row('three', 1679, blocked: true),
                row('other', 2147.283, blocked: true),
              ],
              if (ready) sibling,
            ],
            completedRules: finish ? 8 : 4,
            totalRules: 8,
            phase: finish
                ? PlaybackLineLookupPhase.complete
                : PlaybackLineLookupPhase.discovery,
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      await publish();
      final opened = fixture.engine.opens;
      if (const [
        'disabled',
        'single source',
        'resume',
        'non-animation',
      ].contains(mode)) {
        expect(opened.single.uri, original.url);
        await publish(ready: true);
        expect(opened.single.uri, original.url);
        return;
      }
      expect(opened, isEmpty);
      if (mode == 'manual') {
        await tester.tap(find.byTooltip('线路').first);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byKey(const ValueKey('long')));
        await tester.pump(const Duration(milliseconds: 400));
        await publish(ready: true);
        await tester.pump(LocalRouteRanker.alternativeWait);
        expect(opened.single.uri, original.url);
        return;
      }
      await tester.pump(const Duration(milliseconds: 1186));
      if (mode == 'early finish') {
        await publish(finish: true);
        expect(opened.single.uri, original.url);
      } else if (mode == 'last resort') {
        await publish();
        await tester.pump(const Duration(milliseconds: 813));
        expect(opened, isEmpty);
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(opened.single.uri, original.url);
      } else {
        await publish(ready: true);
        expect(opened.single.uri, sibling.url);
        if (mode == 'paused') {
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
          await publish(finish: true);
        }
      }
      await tester.pump(LocalRouteRanker.alternativeWait);
      expect(opened, hasLength(1));
      if (mode == 'paused') expect(fixture.engine.state.playing, isFalse);
    });
  }

  for (final mode in [
    'late arrival',
    'while probing',
    'paused',
    'picture',
    'changed rules',
    'two fail',
    'aliases',
    'terminal then verified',
    'terminal then refreshed',
    'transient reserve',
    'timeout',
  ]) {
    testWidgets('silent backup retries only distinct requests ($mode)', (
      tester,
    ) async {
      PlaybackLine line(String id, [String? file]) => PlaybackLine(
        id: id,
        episodeId: -9002,
        providerId: 'remote:$id',
        animeMirror: true,
        providerName: id,
        title: id,
        quality: 'Original',
        format: 'mp4',
        url: 'https://a.byteimg.com/${file ?? id}.mp4',
        available: true,
        serverVerified: true,
      );
      final primary = line('main');
      final first = line('one');
      final second = line('two');
      final pending = Completer<PlaybackLine>();
      addTearDown(() {
        if (!pending.isCompleted) pending.complete(first);
      });
      final checked = <String>[];
      final account = _PauseAccount(online: true, quick: const [])
        ..onCheck = (line) async {
          checked.add(line.id);
          if (line.id == first.id) return pending.future;
          return mode == 'two fail'
              ? line
              : line.withEvidence(outcome: ClientProbeOutcome.passed);
        };
      final fixture = await _mount(
        tester,
        initialLine: null,
        account: account,
        reachFirstFrame: false,
      );
      Future<void> publish([bool more = false]) async {
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [
              primary,
              first,
              line('same-file', 'one'),
              if (more && mode != 'aliases') ...[second, line('three')],
            ],
            completedRules: more ? 4 : 1,
            totalRules: 12,
            phase: PlaybackLineLookupPhase.verification,
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      await publish();
      expect(fixture.engine.opens.single.uri, primary.url);
      await tester.pump(const Duration(milliseconds: 1250));
      expect(checked, ['one']);
      final terminal = mode.startsWith('terminal');
      if (terminal || mode == 'transient reserve') {
        final result = first.withEvidence(
          outcome: terminal
              ? ClientProbeOutcome.rejected
              : ClientProbeOutcome.retryable,
          sourceErrorCategory: terminal ? 'http_404' : 'http_503',
        );
        // Mirror the discovery wrapper's URL-less rejection receipt.
        expect(rememberPlaybackRejection(first, result), terminal);
        pending.complete(result);
        await tester.pump();
        await publish(); // Same server claim and a differently labelled alias.
        fixture.native.onTransportFailure!(
          const MediaTransportFailure(
            MediaTransportFailureKind.connection,
            manifest: false,
            segmentBlocked: true,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(checked, ['one']);
        if (!terminal) {
          expect(fixture.engine.opens.last.uri, first.url);
          return;
        }
        expect(fixture.engine.opens.single.uri, primary.url);
        final replacement = mode.endsWith('verified')
            ? first.withEvidence(outcome: ClientProbeOutcome.passed)
            : line('one', 'fresh');
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [primary, replacement],
            completedRules: 12,
            totalRules: 12,
            phase: PlaybackLineLookupPhase.complete,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(checked, ['one']);
        expect(fixture.engine.opens.map((media) => media.uri), [
          primary.url,
          replacement.url,
        ]);
        return;
      }
      if (mode == 'while probing' || mode == 'timeout') {
        await publish(true);
        expect(checked, ['one']);
      }
      if (mode == 'paused') await tester.sendKeyEvent(LogicalKeyboardKey.space);
      if (mode == 'changed rules') account.playbackCacheScope = Object();
      if (mode == 'picture') {
        fixture.engine.progress(const Duration(milliseconds: 600));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(account.firstFrames, 1);
      }
      if (mode == 'timeout') {
        await tester.pump(const Duration(seconds: 7));
      } else {
        pending.complete(first);
        await tester.pump();
      }
      if (mode != 'while probing' && mode != 'timeout') {
        await tester.pump(const Duration(milliseconds: 166));
        await publish(true);
      }
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await publish(true);
      }
      await tester.pump(const Duration(milliseconds: 2550));
      await tester.pump();
      final move = const {
        'late arrival',
        'while probing',
        'timeout',
      }.contains(mode);
      expect(checked, ['one', if (move || mode == 'two fail') 'two']);
      expect(fixture.engine.opens.map((media) => Uri.parse(media.uri).path), [
        '/main.mp4',
        if (move) '/two.mp4',
      ]);
      if (move) expect(fixture.engine.opens.last.uri, second.url);
    });
  }

  for (final mode in [
    'silent',
    'late',
    'late with picture',
    'lookup',
    'lookup late',
    'lookup after picture',
    'lookup while paused',
    'lookup checked',
    'lookup changed',
    'lookup old rules',
    'lookup checked old rules',
    'lookup changed rules during probe',
    'scan first',
    'scan late',
    'scan changed',
    'scan picture',
    'scan paused',
    'scan only',
    'scan verified',
    'scan old rules',
    'client checked',
    'picture',
    'paused',
    'disabled',
    'hung',
    'changed',
  ]) {
    testWidgets('silent public start verifies a real spare once ($mode)', (
      tester,
    ) async {
      final scanning = mode.startsWith('scan');
      final primary = PlaybackLine(
        id: 'remote',
        episodeId: -9002,
        providerId: 'backend:remote',
        providerName: 'Remote',
        title: 'Remote',
        quality: 'Original',
        format: 'mp4',
        url: 'https://video.example/test.mp4',
        available: true,
        serverVerified: mode != 'client checked',
        publicHttpOnly: mode == 'client checked',
        clientVerified: !scanning,
      );
      PlaybackLine spare({bool checked = false, bool changed = false}) =>
          PlaybackLine(
            id: _backup.id,
            episodeId: -9002,
            providerId: 'backend:reserve',
            providerName: 'Spare',
            title: 'Spare',
            quality: 'Original',
            format: 'mp4',
            url: changed
                ? 'https://spare.example/wrong.mp4'
                : 'https://spare.example/test.mp4',
            available: true,
            serverVerified: true,
            clientVerified: checked,
          );
      final lookingUp = mode.startsWith('lookup');
      final account = _PauseAccount(
        online: true,
        autoSwitch: mode != 'disabled',
        quick: scanning ? const [] : [primary, if (!lookingUp) spare()],
      );
      if (lookingUp) account.pendingBackup = Completer();
      final fixture = await _mount(
        tester,
        initialLine: scanning ? null : primary,
        account: account,
        reachFirstFrame: false,
      );
      void publish({bool withSpare = false}) {
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [
              primary,
              if (withSpare) spare(checked: mode == 'scan verified'),
            ],
            completedRules: withSpare ? 4 : 1,
            totalRules: 12,
            phase: PlaybackLineLookupPhase.verification,
          ),
        );
      }

      if (scanning) {
        expect(account.expanded.hasListener, isTrue);
        publish();
        await tester.pump();
        await tester.pump();
        expect(fixture.engine.opens.single.uri, primary.url);
      }
      final gate = account.verification = Completer<PlaybackLine>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete(spare());
      });
      await tester.pump(const Duration(milliseconds: 900));
      expect(account.blockedVerifications, 0);
      await tester.pump(const Duration(milliseconds: 400));
      if (scanning) {
        expect(account.backupRequests, 0);
        if (mode == 'scan paused') {
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
        }
        if (mode == 'scan picture') {
          fixture.engine.progress(const Duration(milliseconds: 600));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(account.firstFrames, 1);
        }
        if (mode == 'scan old rules') account.playbackCacheScope = Object();
        if (mode != 'scan first') {
          await tester.pump(const Duration(milliseconds: 2700));
        }
        expect(account.blockedVerifications, 0);
        publish(withSpare: mode != 'scan only');
        await tester.pump();
        if (mode != 'scan verified') {
          // A repeated inventory update is not a new discovery.
          publish(withSpare: mode != 'scan only');
          await tester.pump();
        }
      }
      if (lookingUp) {
        expect(account.backupRequests, 1);
        expect(account.blockedVerifications, 0);
        if (mode == 'lookup while paused') {
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
        }
        if (mode == 'lookup after picture') {
          fixture.engine.progress(const Duration(milliseconds: 600));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(account.firstFrames, 1);
        }
        if (mode == 'lookup late') {
          await tester.pump(const Duration(milliseconds: 3000));
        }
        if (mode.endsWith('old rules')) account.playbackCacheScope = Object();
        account.pendingBackup!.complete([
          spare(checked: mode.startsWith('lookup checked')),
        ]);
        await tester.pump();
      }
      final expectedChecks =
          const {
            'disabled',
            'lookup while paused',
            'lookup after picture',
            'lookup checked',
            'lookup old rules',
            'lookup checked old rules',
            'scan verified',
            'scan old rules',
            'scan only',
            'scan paused',
            'scan picture',
          }.contains(mode)
          ? 0
          : 1;
      expect(account.blockedVerifications, expectedChecks);
      expect(fixture.engine.opens.first.uri, primary.url);
      if (mode != 'scan verified') expect(fixture.engine.opens, hasLength(1));
      if (mode == 'paused') {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(account.lastVerificationToken?.isCancelled, isTrue);
      }
      if (mode.startsWith('late')) {
        // 4.3 s to a verified spare, after the 3.5 s silent-open check.
        await tester.pump(const Duration(milliseconds: 3000));
        expect(fixture.engine.opens, hasLength(1));
      }
      if (mode == 'picture' || mode == 'late with picture') {
        fixture.engine.progress(const Duration(milliseconds: 600));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(account.firstFrames, 1);
      }
      if (mode == 'lookup changed rules during probe') {
        account.playbackCacheScope = Object();
      }
      if (mode != 'hung') {
        gate.complete(spare(checked: true, changed: mode.endsWith('changed')));
        await tester.pump();
      }
      await tester.pump(
        Duration(milliseconds: mode.startsWith('late') ? 300 : 2600),
      );
      await tester.pump();
      expect(account.blockedVerifications, expectedChecks);
      if (lookingUp) expect(account.backupRequests, 1);
      final shouldMove = const {
        'silent',
        'late',
        'lookup',
        'lookup late',
        'lookup checked',
        'scan first',
        'scan late',
        'scan verified',
        'client checked',
      }.contains(mode);
      expect(fixture.engine.opens.length, shouldMove ? 2 : 1);
      if (shouldMove) {
        expect(fixture.engine.opens.last.uri, spare().url);
        await _expectReadyPlayback(tester, fixture);
      }
      if (mode == 'paused') expect(fixture.engine.state.playing, isFalse);
    });
  }

  testWidgets(
    'stalled first open prepares one backup before the hard deadline',
    (tester) async {
      final account = _PauseAccount(online: true)..startupBackups = [_backup];
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(account.backupRequests, 0);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(account.backupRequests, 1);
      expect(fixture.engine.opens, hasLength(2));
      expect(fixture.engine.opens.last.uri, _backup.url);
      await _expectReadyPlayback(tester, fixture);
    },
  );

  for (final mode in ['paused', 'disabled', 'offline', 'empty']) {
    testWidgets('startup backup lookup respects $mode and never loops', (
      tester,
    ) async {
      final account = _PauseAccount(
        online: mode != 'offline',
        autoSwitch: mode != 'disabled',
      );
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
      );
      if (mode == 'paused') {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
      }
      for (var i = 0; i < 11; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(account.backupRequests, mode == 'empty' ? 1 : 0);
      expect(fixture.engine.opens, hasLength(1));
    });
  }

  for (final start in [Duration.zero, const Duration(seconds: 45)]) {
    testWidgets('audio-only startup cannot move backup resume past $start', (
      tester,
    ) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(online: true, quick: [_primary, _backup]),
        reachFirstFrame: false,
        resumePosition: start,
        readDecodedFrame: () async => false,
      );
      await tester.pump(const Duration(milliseconds: 400));
      fixture.engine.progress(start + const Duration(seconds: 17));
      await tester.pump(const Duration(seconds: 1));
      expect(fixture.account.firstFrames, 0);
      fixture.engine.seeks.clear();
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.tls,
        manifest: false,
      );
      fixture.native.onTransportFailure!(failure);
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fixture.engine.opens.last.uri, _backup.url);
      expect(
        fixture.engine.state.playlist.medias.single.start,
        start > Duration.zero ? start : null,
      );
      expect(fixture.engine.seeks, isEmpty);
      if (start > Duration.zero) {
        fixture.engine.progress(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 1));
        expect(fixture.engine.seeks, [start]);
      }
    });
  }

  testWidgets('retired startup cannot keep playing after a terminal failure', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(autoSwitch: false),
      reachFirstFrame: false,
      readDecodedFrame: () async => false,
    );
    fixture.engine.progress(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 26));
    await tester.pump();
    expect(fixture.account.firstFrames, 0);
    expect(fixture.engine.state.playing, isFalse);
    expect(fixture.engine.opens, hasLength(1));
  });

  testWidgets('a brief frame on the only route cannot renew retries forever', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    fixture.engine.fail('first interruption');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(fixture.engine.opens, hasLength(2));
    fixture.engine.progress(const Duration(seconds: 16));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(fixture.native.hasDecodedFrame, isTrue);
    fixture.engine.fail('same interruption immediately after first frame');
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(fixture.engine.opens, hasLength(2));
    expect(fixture.engine.state.playing, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pump();
    expect(fixture.engine.opens, hasLength(3));
  });

  for (final scanning in [false, true]) {
    testWidgets(
      'failed verification respects disabled switching (scan: $scanning)',
      (tester) async {
        final account = _PauseAccount(online: true, autoSwitch: false)
          ..verification = Completer<PlaybackLine>()
          ..quickResult = Completer<List<PlaybackLine>>();
        final fixture = await _mount(
          tester,
          account: account,
          initialLine: _unverifiedBackup,
          reachFirstFrame: false,
        );
        // An inventory scan can already be running when verification fails.
        account.quickResult!.complete(scanning ? [] : [_primary]);
        await tester.pump();
        expect(account.expanded.hasListener, scanning);
        account.verification!.completeError(TimeoutException('verification'));
        await tester.pump();
        expect(account.expanded.hasListener, scanning);
        if (scanning) {
          account.expanded.add(
            const PlaybackLineLookupUpdate(
              lines: [_primary],
              completedRules: 1,
              totalRules: 1,
              phase: PlaybackLineLookupPhase.complete,
            ),
          );
        }
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.takeException(), isNull);
        expect(fixture.engine.opens, isEmpty);
        expect(find.byType(CircularProgressIndicator), findsNothing);
      },
    );
  }

  testWidgets(
    'hung startup verifier switches once and ignores its late result',
    (tester) async {
      final account = _PauseAccount(online: true)
        ..verification = Completer<PlaybackLine>()
        ..quickResult = Completer<List<PlaybackLine>>();
      final fixture = await _mount(
        tester,
        account: account,
        initialLine: _unverifiedBackup,
        reachFirstFrame: false,
        resumePosition: const Duration(seconds: 34),
      );
      await tester.pump(const Duration(seconds: 13));
      expect(account.lastVerificationToken!.isCancelled, isTrue);
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [_primary],
          completedRules: 1,
          totalRules: 1,
          phase: PlaybackLineLookupPhase.complete,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fixture.engine.opens.single.uri, Media(_primary.url!).uri);
      expect(fixture.engine.seeks, [const Duration(seconds: 34)]);
      account.verification!.complete(_backup);
      account.quickResult!.complete([_primary]);
      await tester.pump();
      expect(fixture.engine.opens, hasLength(1));
    },
  );

  testWidgets('late completion after terminal open timeout may not unpause', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(autoSwitch: false),
    );
    final gate = fixture.engine.delayNextOpen();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pump();
    expect(fixture.engine.blockedOpens, 1);
    final plays = fixture.engine.playingEffects;
    await tester.pump(const Duration(seconds: 26));
    await tester.pump();
    gate.complete();
    await tester.pump();
    expect(fixture.engine.playingEffects, plays);
    expect(fixture.engine.state.playing, isFalse);
  });

  testWidgets(
    'exhausted scan showing only the failed route ends the searching state',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
      );
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.tls,
        manifest: false,
      );
      fixture.native.onTransportFailure!(failure);
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      expect(find.textContaining('正在后台搜索备用线路'), findsOneWidget);
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [_primary],
          completedRules: 1,
          totalRules: 1,
          phase: PlaybackLineLookupPhase.complete,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(fixture.engine.opens, hasLength(1));
      expect(find.textContaining('正在后台搜索备用线路'), findsNothing);
      expect(find.textContaining('没有其他可用线路'), findsOneWidget);
    },
  );

  testWidgets(
    'a scan error ends the searching state even before the stream closes',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
      );
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.tls,
        manifest: false,
      );
      fixture.native.onTransportFailure!(failure);
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      expect(find.textContaining('正在后台搜索备用线路'), findsOneWidget);
      account.expanded.addError(TimeoutException('lookup'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(fixture.engine.opens, hasLength(1));
      expect(find.textContaining('正在后台搜索备用线路'), findsNothing);
      expect(find.textContaining('重新搜索线路'), findsOneWidget);
    },
  );

  testWidgets(
    'audio without an image prepares one backup without interrupting startup',
    (tester) async {
      final account = _PauseAccount(online: true)..startupBackups = [_backup];
      final fixture = await _mount(
        tester,
        account: account,
        reachFirstFrame: false,
        readDecodedFrame: () async => false,
      );
      for (var i = 1; i <= 9; i++) {
        fixture.engine.progress(Duration(seconds: i));
        fixture.engine.buffered(Duration(seconds: i + 3));
        await tester.pump(const Duration(seconds: 1));
      }
      expect(fixture.engine.opens, hasLength(1));
      expect(account.backupRequests, 1);
      expect(fixture.account.firstFrames, 0);
    },
  );

  testWidgets('a seek target alone cannot certify the newly opened picture', (
    tester,
  ) async {
    const target = Duration(seconds: 21);
    final fixture = await _mount(
      tester,
      resumePosition: target,
      reachFirstFrame: false,
    );
    await tester.pump(const Duration(seconds: 1));
    expect(fixture.engine.state.position, target);
    expect(fixture.account.firstFrames, 0);
    fixture.engine.advanceIfPlaying(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(fixture.account.firstFrames, 1);
  });

  testWidgets(
    'a prepared URL cannot cross a scope change while stop is pending',
    (tester) async {
      final account = _PauseAccount(online: true, rememberLine: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      account.prepareTransition(account.lineFor(playerTestSecondEpisode), null);
      account.episodeRequests.clear();
      final stop = fixture.engine.pendingStop = Completer<void>();
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump();
      expect(fixture.engine.opens, hasLength(1));
      account.playbackCacheScope = Object();
      account.warmup = null;
      stop.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(fixture.engine.opens, hasLength(1));
      expect(account.episodeRequests, [playerTestSecondEpisode.id]);
    },
  );

  for (final valid in [false, true]) {
    testWidgets('manual reviewed media protects progress, valid=$valid', (
      tester,
    ) async {
      final reviewed = _backup.withEvidence(
        format: 'HLS',
        reviewedHls: ReviewedHls.byContent(
          'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199',
        ),
        vodSeconds: 6739.983,
      );
      final item = playerTestSubject.copyWith(
        source: valid ? 'tmdb:movie:568160' : 'tmdb:movie:615453',
      );
      expect(
        item.identityKey,
        valid ? 'tmdb:movie:568160' : 'tmdb:movie:615453',
      );
      final account = _PauseAccount(
        online: true,
        quick: [_primary, reviewed],
        rememberLine: true,
      );
      final fixture = await _mount(tester, account: account, subject: item);
      fixture.engine.progress(const Duration(seconds: 13));
      await tester.pump();
      await tester.tap(find.byTooltip('Primary fixture').first);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('pause-backup')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(fixture.engine.opens.last.uri, reviewed.url);
      fixture.engine.setDuration(const Duration(milliseconds: 6739983));
      fixture.engine.progress(const Duration(seconds: 14));
      await tester.pump(const Duration(milliseconds: 300));
      fixture.engine.advanceIfPlaying(const Duration(milliseconds: 200));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(fixture.native.hasDecodedFrame, isTrue);
      fixture.engine.progress(const Duration(seconds: 6200));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      if (valid) {
        expect(
          account.latestPosition,
          greaterThan(const Duration(seconds: 6000)),
        );
      } else {
        expect(account.latestPosition, lessThan(const Duration(seconds: 15)));
      }
      fixture.engine.finish();
      await tester.pump();
      await tester.pump();
      if (!valid) {
        expect(account.latestPosition, lessThan(const Duration(seconds: 15)));
      }
    });
  }

  for (final (kind, manual) in [
    ('feature', false),
    ('feature', true),
    ('episode', false),
    ('episode', true),
  ]) {
    testWidgets('different $kind discovered at decode, manual=$manual', (
      tester,
    ) async {
      final movie = kind == 'feature';
      final wrong = _backup.withEvidence(
        catalogRuntime: movie ? '02:12:00' : '00:20:26',
      );
      final account = _PauseAccount(online: true, quick: [wrong, _primary]);
      final fixture = await _mount(
        tester,
        subject: playerTestSubject.copyWith(
          source: movie ? 'tmdb:movie:496243' : 'bangumi',
        ),
        account: account,
        initialLine: manual ? _primary : wrong,
        reachFirstFrame: manual,
      );
      if (manual) {
        await tester.tap(find.byTooltip('Primary fixture').first);
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byKey(const ValueKey('pause-backup')));
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(fixture.engine.opens.last.uri, wrong.url);
      fixture.engine.setDuration(
        movie
            ? const Duration(milliseconds: 6698162)
            : const Duration(seconds: 6739),
      );
      fixture.engine.progress(const Duration(seconds: 2));
      if (manual) {
        await tester.pump(const Duration(milliseconds: 300));
        fixture.engine.advanceIfPlaying(const Duration(milliseconds: 200));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(
        fixture.engine.opens.last.uri,
        manual ? wrong.url : Media(_primary.url!).uri,
      );
      // Recommendation credit is per episode, including manual switches.
      expect(account.firstFrames, manual ? 1 : 0);
      expect(fixture.engine.opens, hasLength(2));
      if (manual) {
        expect(fixture.engine.state.playing, isTrue);
        expect(fixture.native.hasDecodedFrame, isTrue);
      } else {
        expect(fixture.engine.seeks, isEmpty);
      }
    });
  }

  for (final mode in ['namesake', 'full', 'live', 'unknown', 'local']) {
    testWidgets('decoder checks catalogue before first-frame credit: $mode', (
      tester,
    ) async {
      final line = PlaybackLine(
        id: 'test-$mode',
        episodeId: playerTestEpisode.id,
        providerId: 'integration:first',
        providerName: 'test',
        title: 'test',
        quality: '',
        format: 'mp4',
        available: true,
        serverVerified: true,
        isLive: mode == 'live',
        url: mode == 'local'
            ? 'file:///sample.mp4'
            : 'https://sample.example/test.mp4',
        catalogRuntime: switch (mode) {
          'unknown' => '24:00',
          'full' => '00:03:00',
          _ => '00:45:00',
        },
      );
      final account = _PauseAccount(
        online: mode != 'local',
        quick: [line, _backup],
      );
      final fixture = await _mount(
        tester,
        account: account,
        initialLine: line,
        reachFirstFrame: false,
      );
      fixture.engine.progress(const Duration(seconds: 2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      final wrong = mode == 'namesake';
      expect(account.firstFrames, wrong ? 0 : 1);
      if (wrong) {
        expect(fixture.engine.opens.last.uri, _backup.url);
        expect(fixture.engine.seeks, isEmpty);
      }
    });
  }

  for (final mode in ['enabled', 'disabled', 'reload', 'single']) {
    testWidgets('transition open failure respects $mode recovery', (
      tester,
    ) async {
      final account = _PauseAccount(
        online: true,
        rememberLine: true,
        autoSwitch: mode != 'disabled',
      );
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      final primary = account.lineFor(playerTestSecondEpisode);
      final backup = account.lineFor(playerTestSecondEpisode, backup: true);
      account.prepareTransition(primary, mode == 'single' ? null : backup);
      final gate = mode == 'reload' ? fixture.engine.delayNextOpen() : null;
      fixture.engine.failNextOpen = gate == null;
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump();
      await tester.pump();
      if (gate != null) {
        expect(fixture.engine.blockedOpens, 1);
        fixture.engine.failNextOpen = true;
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pump();
        gate.complete();
        await tester.pump();
        await tester.pump();
      }
      final beforeRetry = fixture.engine.opens.skip(1).map((e) => e.uri);
      expect(beforeRetry, [
        primary.url,
        if (mode == 'reload') primary.url,
        if (mode == 'enabled' || mode == 'reload') backup.url,
      ]);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pump();
      expect(fixture.engine.opens.skip(1).map((e) => e.uri), [
        primary.url,
        if (mode == 'reload' || mode == 'single') primary.url,
        if (mode == 'enabled' || mode == 'reload') backup.url,
      ]);
      if (mode == 'disabled') {
        expect(fixture.engine.state.playing, isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pump();
        expect(fixture.engine.opens.last.uri, primary.url);
      }
      await _expectReadyPlayback(tester, fixture);
    });
  }

  testWidgets(
    'empty quick refresh keeps a verified transition backup through startup',
    (tester) async {
      final account = _PauseAccount(online: true, rememberLine: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      final primary = account.lineFor(playerTestSecondEpisode);
      final backup = account.lineFor(playerTestSecondEpisode, backup: true);
      account.prepareTransition(primary, backup);
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump();
      await tester.pump();
      expect(fixture.engine.opens.last.uri, primary.url);
      await tester.pump(const Duration(seconds: 11));
      await tester.pump();
      expect(fixture.engine.opens.last.uri, backup.url);
    },
  );

  testWidgets('startup deadline switches to a ready backup without retrying', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
      reachFirstFrame: false,
    );
    for (var second = 0; second < 9; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump();
    expect(fixture.engine.opens, hasLength(2));
    expect(fixture.engine.opens.last.uri, _backup.url);
    await _expectReadyPlayback(tester, fixture);
  });

  for (final mode in ['ready', 'single', 'disabled']) {
    testWidgets('native startup failure respects $mode backup policy', (
      tester,
    ) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(
          online: true,
          autoSwitch: mode != 'disabled',
          quick: [_primary, if (mode != 'single') _backup],
        ),
        reachFirstFrame: false,
      );
      fixture.engine.failNextOpen = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(fixture.engine.opens, hasLength(3));
      expect(
        fixture.engine.opens.last.uri,
        mode == 'ready' ? _backup.url : Media(_primary.url!).uri,
      );
    });
  }

  for (final mode in [
    'decoded',
    'disabled',
    'no frame',
    'scope changed',
    'denied on leave',
    'denied on return',
    'expired',
    'next episode failed',
    'both episodes failed',
  ]) {
    testWidgets(
      'returning to an episode reuses only its own safe route: $mode',
      (tester) async {
        final mirror =
            mode == 'next episode failed' || mode == 'both episodes failed';
        PlaybackLine played(int episodeId) => PlaybackLine(
          id: 'played',
          episodeId: episodeId,
          providerId: mirror ? '源C-2' : 'integration:played',
          animeMirror: mirror,
          clientVerified: mirror,
          providerName: 'First provider',
          title: 'First',
          quality: 'Original',
          format: mirror ? 'mp4' : 'hls',
          url: mirror
              ? 'https://a.byteimg.com/return-$episodeId.mp4'
              : 'https://played.example/ep1.m3u8',
          available: true,
          serverVerified: true,
          expiresAt: mode == 'expired'
              ? DateTime.now().add(const Duration(seconds: 24))
              : null,
        );
        final route = played(playerTestEpisode.id);
        final account = _PauseAccount(
          online: true,
          rememberLine: mode != 'disabled',
          quick: [route],
        );
        final fixture = await _mount(
          tester,
          account: account,
          subject: mirror
              ? playerTestSubject.copyWith(
                  source: 'integration',
                  animation: true,
                )
              : null,
          episodes: const [playerTestEpisode, playerTestSecondEpisode],
          initialLine: route,
          reachFirstFrame: mode != 'no frame',
        );
        account.denyReturn = mode == 'denied on leave';
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 150));
        account.quickResult = Completer();
        account.denyReturn = mode == 'denied on return';
        if (mirror) {
          final ranker = LocalRouteRanker.instance;
          if (mode == 'both episodes failed') ranker.recordInterruption(route);
          ranker.recordInterruption(played(playerTestSecondEpisode.id));
        }
        if (mode == 'scope changed') account.playbackCacheScope = Object();
        await tester.tap(find.byTooltip('上一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump();
        if (mode == 'decoded' || mode == 'next episode failed') {
          expect(fixture.engine.opens, hasLength(2));
          expect(fixture.engine.opens.last.uri, route.url);
        } else {
          expect(fixture.engine.opens, hasLength(1));
        }
      },
    );
  }

  testWidgets(
    'repeated startup TLS failures switch without reopening bad line',
    (tester) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(online: true, quick: [_primary, _backup]),
        reachFirstFrame: false,
      );
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.tls,
        manifest: false,
      );
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      expect(fixture.engine.opens, hasLength(1));
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(fixture.engine.opens, hasLength(2));
      expect(fixture.engine.opens.last.uri, _backup.url);
      expect(
        fixture.engine.opens.where(
          (open) => open.uri == fixture.engine.opens.first.uri,
        ),
        hasLength(1),
      );
      await _expectReadyPlayback(tester, fixture);
    },
  );

  testWidgets('isolated media failure does not interrupt decoded playback', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
    );
    for (var i = 0; i < 3; i++) {
      fixture.native.onTransportFailure!(
        const MediaTransportFailure(
          MediaTransportFailureKind.tls,
          manifest: false,
        ),
      );
    }
    await tester.pump();
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.state.playing, isTrue);
  });

  testWidgets('startup transport errors preserve explicit pause intent', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
      reachFirstFrame: false,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      fixture.native.onTransportFailure!(
        const MediaTransportFailure(
          MediaTransportFailureKind.tls,
          manifest: false,
        ),
      );
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.state.playing, isFalse);
  });

  testWidgets('first online failure searches a backup during current retry', (
    tester,
  ) async {
    final account = _PauseAccount(online: true);
    final fixture = await _mount(tester, account: account);
    fixture.engine.fail('current source stalls without a ready backup');
    await tester.pump();
    expect(
      account.expanded.hasListener,
      isTrue,
      reason:
          'A single failed route must not block discovery until retry fails',
    );
    account.expanded.add(
      const PlaybackLineLookupUpdate(
        lines: [_primary],
        completedRules: 0,
        totalRules: 1,
        phase: PlaybackLineLookupPhase.discovery,
      ),
    );
    await tester.pump();
    expect(
      fixture.engine.opens,
      hasLength(1),
      reason: 'Inventory echo is not a backup and must not restart the failure',
    );
    account.expanded.add(
      const PlaybackLineLookupUpdate(
        lines: [_backup],
        completedRules: 1,
        totalRules: 1,
        phase: PlaybackLineLookupPhase.complete,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(fixture.engine.opens.last.uri, _backup.url);
    expect(fixture.engine.opens, hasLength(2));
    await _expectReadyPlayback(tester, fixture);
  });

  testWidgets('lost video output cannot hold a destroyed paused picture', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    expect(fixture.native.hasDecodedFrame, isTrue);
    final outputFailed = fixture.native.onSurfaceUnavailable!;
    outputFailed(0);
    await tester.pump();
    expect(fixture.engine.state.playing, isTrue);
    expect(find.byType(Video), findsOneWidget);

    outputFailed(1);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(fixture.engine.state.playing, isFalse);
    expect(fixture.engine.opens, hasLength(1));
    expect(find.byType(Video), findsNothing);
    expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
  });

  testWidgets('paused page ignores late current-media error retry', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    // Use the real focused player shortcut, avoiding pointer gesture ambiguity.
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fixture.engine.state.playing, isFalse);
    expect(fixture.engine.pauseCalls, 1);
    final opens = fixture.engine.opens.length;
    final plays = fixture.engine.playCalls;
    final pausedPosition = fixture.engine.state.position;

    fixture.engine.fail('deterministic current-media failure');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();

    expect(
      fixture.engine.opens.length,
      opens,
      reason: 'A late error must not dispatch open(play:true) after UI pause',
    );
    expect(fixture.engine.playCalls, plays);
    expect(fixture.engine.state.playing, isFalse);
    expect(
      fixture.engine.state.position,
      pausedPosition,
      reason: 'Stopping a paused decoder destroys its displayed timestamp',
    );
    expect(
      find.byType(Video),
      findsOneWidget,
      reason: 'The paused picture must remain mounted until manual resume',
    );
    expect(find.textContaining('当前线路播放中断'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.opens.length, opens + 1);
    fixture.engine.progress(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 500));
    expect(fixture.engine.seeks, contains(pausedPosition));
    fixture.engine.progress(pausedPosition + const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 600));
    fixture.engine.fail('genuine decoder failure after the manual resume');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(
      fixture.engine.opens.length,
      opens + 2,
      reason: 'An error while paused cannot spend the playing retry',
    );
  });

  testWidgets(
    'playing intent retries and manual resume and reload remain allowed',
    (tester) async {
      final fixture = await _mount(tester);
      fixture.engine.fail('playing-intent failure');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(fixture.engine.opens, hasLength(2));
      expect(fixture.engine.opens.last.play, isFalse);
      expect(
        fixture.engine.state.playing,
        isTrue,
        reason: 'A safe paused open must still actually start playing',
      );
      fixture.engine.progress(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fixture.engine.state.playing, isFalse);
      fixture.engine.fail('paused error before manual resume');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fixture.engine.opens, hasLength(3));
      expect(fixture.engine.state.playing, isTrue);
      fixture.engine.progress(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fixture.engine.state.playing, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.pump();
      expect(fixture.engine.opens, hasLength(4));
      expect(fixture.engine.state.playing, isTrue);
      fixture.engine.progress(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 300));
      fixture.engine.advanceIfPlaying(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      fixture.engine.fail('manual reload restores playing recovery intent');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.opens, hasLength(5));
    },
  );

  testWidgets('visible Pause action cancels an already queued retry', (
    tester,
  ) async {
    final fixture = await _mount(tester);
    // Capture the actual rendered Pause command before the asynchronous failure.
    // A command the user chose as Pause must not become Resume after an error.
    final pause = _pauseCommand(tester);
    fixture.engine.fail('error racing with explicit Pause input');
    await tester.pump();
    pause();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(fixture.engine.pauseCalls, 1);
    expect(fixture.engine.opens, hasLength(1));
    expect(fixture.engine.state.playing, isFalse);
  });

  testWidgets(
    'paused intent blocks immediate automatic switch with a ready backup',
    (tester) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(online: true, quick: [_primary, _backup]),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(fixture.engine.state.playing, isFalse);
      fixture.engine.fail('paused current media has a verified backup');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.opens, hasLength(1));
      expect(fixture.engine.state.playing, isFalse);
    },
  );

  testWidgets(
    'automatic verification completed after Pause does not open backup',
    (tester) async {
      final account = _PauseAccount(online: true, quick: [_unverifiedBackup]);
      final fixture = await _mount(tester, account: account);
      final pause = _pauseCommand(tester);
      account.verification = Completer<PlaybackLine>();
      fixture.engine.fail('playing failure starts automatic verification');
      await tester.pump();
      expect(account.blockedVerifications, 1);
      expect(fixture.engine.opens, hasLength(1));
      pause();
      await tester.pump();
      account.verification!.complete(_backup);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.opens, hasLength(1));
      expect(fixture.engine.state.playing, isFalse);
    },
  );

  testWidgets(
    'expanded result after Pause updates inventory without autoplay',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(tester, account: account);
      final pause = _pauseCommand(tester);
      fixture.engine.failNextOpen = true;
      fixture.engine.fail('first failure queues retry');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(account.expanded.hasListener, isTrue);
      expect(fixture.engine.opens, hasLength(2));
      pause();
      await tester.pump();
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [_primary, _backup],
          completedRules: 1,
          totalRules: 1,
          phase: PlaybackLineLookupPhase.complete,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fixture.engine.opens, hasLength(2));
      expect(fixture.engine.state.playing, isFalse);
    },
  );

  testWidgets('manual line selection after Pause opens chosen line', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fixture.engine.state.playing, isFalse);
    await tester.tap(find.byTooltip('Primary fixture').first);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('pause-backup')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(fixture.engine.opens, hasLength(2));
    expect(fixture.engine.opens.last.uri, _backup.url);
    expect(fixture.engine.state.playing, isTrue);
  });

  testWidgets('R1 manual Play takes over pending automatic verification', (
    tester,
  ) async {
    final account = _PauseAccount(online: true, quick: [_unverifiedBackup]);
    final fixture = await _mount(tester, account: account);
    account.verification = Completer<PlaybackLine>();
    fixture.engine.fail('automatic backup verification');
    await tester.pump();
    expect(account.blockedVerifications, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    account.verification!.complete(_backup);
    await tester.pump();
    await tester.pump();
    expect(
      fixture.engine.opens.last.uri,
      _backup.url,
      reason: 'Play must open the requested backup, not play the old media',
    );
    expect(fixture.engine.opens, hasLength(2));
    await _expectReadyPlayback(tester, fixture);
  });

  testWidgets(
    'a late failed open cannot replace a new recovery from discovery',
    (tester) async {
      PlaybackLine route(String id) => PlaybackLine(
        id: id,
        episodeId: _primary.episodeId,
        providerId: 'integration:$id',
        providerName: id,
        title: id,
        quality: 'Original',
        format: 'avi',
        url: 'http://127.0.0.1:1/$id.avi',
        available: true,
        clientVerified: true,
      );
      final account = _PauseAccount(
        online: true,
        autoSwitch: true,
        quick: [_primary, _backup],
      );
      final fixture = await _mount(tester, account: account);
      final engine = fixture.engine;
      const at = Duration(seconds: 43);
      engine.progress(at);
      await tester.pump();
      final gate = engine.delayNextOpen();
      try {
        engine.fail('start automatic recovery');
        await tester.pump();
        expect(engine.blockedOpens, 1);
        expect(engine.opens.last.uri, _backup.url);
        const fail = MediaTransportFailure(
          MediaTransportFailureKind.http,
          manifest: false,
          status: 502,
        );
        // The second automatic switch is queued until the first open unwinds.
        fixture.native.onTransportFailure!(fail);
        fixture.native.onTransportFailure!(fail);
        await tester.pump();
        expect(account.expanded.hasListener, isTrue);
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [_primary, _backup, route('ready'), route('other')],
            completedRules: 1,
            totalRules: 1,
            phase: PlaybackLineLookupPhase.complete,
          ),
        );
        await tester.pump();
      } finally {
        gate.complete();
      }
      await tester.pump();
      await tester.pump();
      expect(engine.opens, hasLength(3));
      expect(engine.opens.last.uri, route('ready').url);
      expect(engine.state.playlist.medias.single.start, at);
    },
  );

  testWidgets('R1 manual Play replaces pending automatic native open', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
    );
    final gate = fixture.engine.delayNextOpen();
    fixture.engine.fail('automatic backup open');
    await tester.pump();
    expect(fixture.engine.blockedOpens, 1);
    expect(fixture.engine.appliedOpenUris, [fixture.engine.opens.first.uri]);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(
      fixture.engine.opens,
      hasLength(3),
      reason: 'Manual Play must own a new valid open, serial and event guard',
    );
    expect(fixture.engine.opens.last.uri, _backup.url);
    await _expectReadyPlayback(tester, fixture);
  });

  testWidgets('R2 Pause prevents delayed native open from ever unpausing', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
    );
    final pause = _pauseCommand(tester);
    final gate = fixture.engine.delayNextOpen();
    fixture.engine.fail('automatic backup open before Pause');
    await tester.pump();
    expect(fixture.engine.blockedOpens, 1);
    expect(
      fixture.engine.appliedOpenUris,
      [fixture.engine.opens.first.uri],
      reason: 'The gate is before the engine side effect, not just its return',
    );
    final playingEffects = fixture.engine.playingEffects;
    pause();
    await tester.pump();
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      fixture.engine.playingEffects,
      playingEffects,
      reason: 'Even a transient native unpause after Pause is forbidden',
    );
    expect(fixture.engine.state.playing, isFalse);
    final position = fixture.engine.state.position;
    fixture.engine.advanceIfPlaying(const Duration(seconds: 1));
    expect(fixture.engine.state.position, position);
  });

  testWidgets('R3 paused expanded scan can recover after manual resume fails', (
    tester,
  ) async {
    final account = _PauseAccount(online: true);
    final fixture = await _mount(tester, account: account);
    final pause = _pauseCommand(tester);
    fixture.engine.failNextOpen = true;
    fixture.engine.fail('first failure queues retry');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(account.expanded.hasListener, isTrue);
    expect(fixture.engine.opens, hasLength(2));
    pause();
    await tester.pump();
    fixture.engine.failNextOpen = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fixture.engine.opens, hasLength(3));
    account.expanded.add(
      const PlaybackLineLookupUpdate(
        lines: [_primary, _backup],
        completedRules: 1,
        totalRules: 1,
        phase: PlaybackLineLookupPhase.complete,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(
      fixture.engine.opens,
      hasLength(4),
      reason: 'The current playing recovery must be allowed to consume B',
    );
    expect(fixture.engine.opens.last.uri, _backup.url);
    await _expectReadyPlayback(tester, fixture);
  });
  testWidgets('R3 paused expanded scan can recover after manual reload fails', (
    tester,
  ) async {
    final account = _PauseAccount(online: true);
    final fixture = await _mount(tester, account: account);
    final pause = _pauseCommand(tester);
    fixture.engine.failNextOpen = true;
    fixture.engine.fail('first failure queues retry');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(account.expanded.hasListener, isTrue);
    expect(fixture.engine.opens, hasLength(2));
    pause();
    await tester.pump();
    fixture.engine.failNextOpen = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pump();
    expect(fixture.engine.opens, hasLength(3));
    account.expanded.add(
      const PlaybackLineLookupUpdate(
        lines: [_primary, _backup],
        completedRules: 1,
        totalRules: 1,
        phase: PlaybackLineLookupPhase.complete,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(
      fixture.engine.opens,
      hasLength(4),
      reason: 'The current playing recovery must be allowed to consume B',
    );
    expect(fixture.engine.opens.last.uri, _backup.url);
    await _expectReadyPlayback(tester, fixture);
  });

  testWidgets(
    'normal initial playback and paused seek retain valid ownership',
    (tester) async {
      final fixture = await _mount(tester);
      expect(fixture.engine.state.playing, isTrue);
      final opens = fixture.engine.opens.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      final playingEffects = fixture.engine.playingEffects;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        fixture.engine.state.position,
        greaterThan(const Duration(seconds: 15)),
      );
      expect(fixture.engine.state.playing, isFalse);
      expect(fixture.engine.playingEffects, playingEffects);
      expect(fixture.engine.opens, hasLength(opens));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(
        fixture.engine.opens,
        hasLength(opens),
        reason: 'A valid paused media resumes directly, without reopening',
      );
      expect(fixture.engine.state.playing, isTrue);
    },
  );

  testWidgets(
    'R3 old expanded result cannot replace a newer manual selection',
    (tester) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(tester, account: account);
      final pause = _pauseCommand(tester);
      fixture.engine.failNextOpen = true;
      fixture.engine.fail('retry exhaustion starts a scan');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(account.expanded.hasListener, isTrue);
      pause();
      await tester.pump();
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [_primary, _backup],
          completedRules: 1,
          totalRules: 2,
          phase: PlaybackLineLookupPhase.verification,
        ),
      );
      await tester.pump();
      expect(fixture.engine.opens, hasLength(2));
      await tester.tap(find.byTooltip('Primary fixture').first);
      await tester.pump(const Duration(milliseconds: 400));
      final gate = fixture.engine.delayNextOpen();
      await tester.tap(find.byKey(const ValueKey('pause-backup')));
      await tester.pump();
      expect(fixture.engine.blockedOpens, 1);
      final opens = fixture.engine.opens.length;
      account.expanded.add(
        PlaybackLineLookupUpdate(
          lines: [
            _primary,
            _backup,
            const PlaybackLine(
              id: 'pause-stale-result',
              episodeId: -9002,
              providerId: 'integration:stale',
              providerName: 'Stale result',
              title: 'Stale result',
              quality: 'Original',
              format: 'avi',
              available: true,
              clientVerified: true,
              url: 'http://127.0.0.1:1/stale-result.avi',
            ),
          ],
          completedRules: 2,
          totalRules: 2,
          phase: PlaybackLineLookupPhase.complete,
        ),
      );
      await tester.pump();
      expect(fixture.engine.opens, hasLength(opens));
      gate.complete();
      await tester.pump();
      expect(fixture.engine.opens.last.uri, _backup.url);
      await _expectReadyPlayback(tester, fixture);
    },
  );

  for (final changeLine in [false, true]) {
    testWidgets(
      'queued native seeks respect media ownership (changeLine=$changeLine)',
      (tester) async {
        final fixture = await _mount(
          tester,
          nativeLock: true,
          account: _PauseAccount(online: true, quick: [_primary, _backup]),
        );
        final engine = fixture.engine;
        engine.buffered(engine.state.duration);
        if (!changeLine) _pauseCommand(tester)();
        await tester.pump();
        final held = Completer<void>();
        final blocker = NativePlayer.lock.synchronized(() => held.future);
        try {
          for (var i = 0; i < 3; i++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          }
          await tester.pump();
          expect(engine.seeks, isEmpty);
          expect(engine.state.position, const Duration(seconds: 15));
          if (changeLine) {
            await tester.tap(find.byTooltip('Primary fixture').first);
            await tester.pump(const Duration(milliseconds: 400));
            await tester.tap(find.byKey(const ValueKey('pause-backup')));
            await tester.pump();
          }
        } finally {
          held.complete();
          await blocker;
        }
        await tester.pump();
        await tester.pump();
        if (changeLine) {
          expect(engine.seeks, isEmpty);
          expect(engine.opens.last.uri, _backup.url);
        } else {
          expect(engine.seeks, [const Duration(seconds: 45)]);
          expect(engine.state.playing, isFalse);
        }
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );
  }

  testWidgets(
    'native lock discards a queued pause overtaken by Play',
    (tester) async {
      final fixture = await _mount(tester, nativeLock: true);
      final held = Completer<void>();
      final blocker = NativePlayer.lock.synchronized(() => held.future);
      final pauses = fixture.engine.pauseCalls;
      try {
        _pauseCommand(tester)();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
      } finally {
        held.complete();
        await blocker;
      }
      await tester.pump();
      expect(fixture.engine.pauseCalls, pauses);
      expect(fixture.engine.state.playing, isTrue);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  for (final interrupt in ['Pause', 'manual selection']) {
    testWidgets(
      'R2 native lock queued resume loses permission after $interrupt',
      (tester) async {
        final fixture = await _mount(
          tester,
          nativeLock: true,
          account: _PauseAccount(online: true, quick: [_primary, _backup]),
        );
        final pause = _pauseCommand(tester);
        pause();
        await tester.pump();
        expect(fixture.engine.state.playing, isFalse);
        final held = Completer<void>();
        var entered = false;
        final blocker = NativePlayer.lock.synchronized(() async {
          entered = true;
          await held.future;
        });
        await tester.pump();
        expect(entered, isTrue);
        final plays = fixture.engine.playCalls;
        final effects = fixture.engine.playingEffects;
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(
          fixture.engine.playingEffects,
          effects,
          reason: 'The real media-kit lock is held before the play side effect',
        );
        if (interrupt == 'Pause') {
          pause();
        } else {
          await tester.tap(find.byTooltip('Primary fixture').first);
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(find.byKey(const ValueKey('pause-backup')));
        }
        await tester.pump();
        held.complete();
        await blocker;
        await tester.pump();
        await tester.pump();
        if (interrupt == 'Pause') {
          expect(
            fixture.engine.playingEffects,
            effects,
            reason:
                'A queued native play must be discarded, not play then pause',
          );
          expect(fixture.engine.playCalls, plays);
          expect(fixture.engine.state.playing, isFalse);
        } else {
          expect(
            fixture.engine.playingEffects,
            effects + 1,
            reason:
                'Only the latest selected media may receive play permission',
          );
          expect(fixture.engine.playCalls, plays + 1);
          expect(fixture.engine.opens.last.uri, _backup.url);
          await _expectReadyPlayback(tester, fixture);
        }
      },
    );
  }

  testWidgets('R2 native lock queued automatic play is revoked by Pause', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      nativeLock: true,
      account: _PauseAccount(online: true, quick: [_primary, _backup]),
    );
    final pause = _pauseCommand(tester);
    final held = Completer<void>();
    Future<void>? blocker;
    var entered = false;
    fixture.engine.afterNextOpen = () {
      blocker = NativePlayer.lock.synchronized(() async {
        entered = true;
        await held.future;
      });
    };
    final effects = fixture.engine.playingEffects;
    fixture.engine.fail('automatic backup opens paused before lock contention');
    await tester.pump();
    expect(entered, isTrue);
    expect(
      fixture.engine.appliedOpenUris.last,
      _backup.url,
      reason: 'The native open already finished; only the play is queued',
    );
    expect(fixture.engine.state.playing, isFalse);
    expect(fixture.engine.playingEffects, effects);
    pause();
    await tester.pump();
    held.complete();
    await blocker;
    await tester.pump();
    await tester.pump();
    expect(
      fixture.engine.playingEffects,
      effects,
      reason: 'Open completion must not enqueue irrevocable native play',
    );
    expect(fixture.engine.state.playing, isFalse);
    final opens = fixture.engine.opens.length;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(fixture.engine.opens, hasLength(opens + 1));
    await _expectReadyPlayback(tester, fixture);
  });
  testWidgets(
    'player header settings icon stays visible white in light mode and settings drawer stays dark cinema themed',
    (tester) async {
      await _mount(
        tester,
        viewport: const Size(1280, 720),
        theme: AnimeTheme.light(),
        reachFirstFrame: false,
      );

      final settingsButton = find.byTooltip('播放设置');
      expect(settingsButton, findsOneWidget);
      final icon = tester.widget<Icon>(
        find.descendant(of: settingsButton, matching: find.byType(Icon)),
      );
      expect(icon.color, AppColors.theaterInk);

      // Reveal desktop hover chrome over the header bar, then tap 播放设置.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(settingsButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(settingsButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final titleFinder = find.text('播放设置');
      expect(titleFinder, findsOneWidget);
      final drawerTheme = Theme.of(tester.element(titleFinder));
      expect(
        drawerTheme.brightness,
        Brightness.dark,
        reason:
            'Player settings drawer must stay dark cinema themed even in Light Mode',
      );
    },
  );
  testWidgets(
    'portrait player playback line tiles inherit dark theater theme and bright names in Light Mode',
    (tester) async {
      await _mount(
        tester,
        viewport: const Size(390, 844),
        theme: AnimeTheme.light(),
        reachFirstFrame: false,
      );

      final lineNameFinder = find.byKey(
        const ValueKey('line-name-pause-primary'),
      );
      await tester.scrollUntilVisible(
        lineNameFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(lineNameFinder, findsOneWidget);
      final tileTheme = Theme.of(tester.element(lineNameFinder));
      expect(tileTheme.brightness, Brightness.dark);
      final titleWidget = tester.widget<Text>(lineNameFinder);
      expect(titleWidget.style?.color, AppColors.theaterInk);
    },
  );
  testWidgets('a matching server row cannot hide a checked recovery route', (
    tester,
  ) async {
    const serverOnly = PlaybackLine(
      id: 'listed',
      episodeId: -9002,
      providerId: 'integration:listed',
      providerName: 'Listed',
      title: 'Listed',
      quality: 'Original',
      format: 'avi',
      url: 'http://127.0.0.1:1/listed.avi',
      available: true,
      serverVerified: true,
      vodSeconds: 1800,
    );
    final fixture = await _mount(
      tester,
      account: _PauseAccount(
        online: true,
        autoSwitch: true,
        quick: [_primary, serverOnly, _backup],
      ),
    );
    final engine = fixture.engine;
    const at = Duration(seconds: 43);
    engine.setDuration(const Duration(minutes: 30));
    engine.progress(at);
    engine.buffered(at + const Duration(milliseconds: 192));
    await tester.pump();
    const fail = MediaTransportFailure(
      MediaTransportFailureKind.http,
      manifest: false,
      status: 502,
    );
    fixture.native.onTransportFailure!(fail);
    fixture.native.onTransportFailure!(fail);
    engine.setBuffering(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(engine.opens, hasLength(1));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 650));
    }
    expect(engine.opens, hasLength(2));
    expect(engine.opens.last.uri, _backup.url);
    expect(engine.state.playlist.medias.single.start, at);
  });

  for (final mode in [
    'exhausted',
    'blocked',
    'one failure',
    'not starved',
    'control error',
    'recovered',
    'paused',
    'disabled',
    'no backup',
    'seek',
    'near end',
  ]) {
    testWidgets('a decoded stream with failed media reads: $mode', (
      tester,
    ) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(
          online: true,
          autoSwitch: mode != 'disabled',
          quick: [_primary, if (mode != 'no backup') _backup],
        ),
      );
      final engine = fixture.engine;
      final at = Duration(seconds: mode == 'near end' ? 179 : 43);
      engine.progress(at);
      engine.buffered(
        mode == 'not starved'
            ? const Duration(seconds: 75)
            : at + const Duration(milliseconds: 192),
      );
      await tester.pump();
      final fail = MediaTransportFailure(
        MediaTransportFailureKind.http,
        manifest: mode == 'control error',
        status: mode == 'blocked' ? 429 : 502,
        segmentBlocked: mode == 'blocked',
      );
      fixture.native.onTransportFailure!(fail);
      if (mode != 'one failure' && mode != 'blocked') {
        fixture.native.onTransportFailure!(fail);
      }
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(
        engine.opens,
        hasLength(1),
        reason: 'decoded playback still owns its frames',
      );
      engine.setBuffering(true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(
        engine.opens,
        hasLength(1),
        reason: 'a single buffering sample is inconclusive',
      );
      if (mode == 'paused') {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
      } else if (mode == 'recovered') {
        engine.setBuffering(false);
        engine.buffered(const Duration(seconds: 78));
        engine.progress(const Duration(seconds: 52));
      } else if (mode == 'seek') {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      }
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 650));
      }
      await tester.pump();
      if (mode == 'exhausted' || mode == 'blocked') {
        expect(engine.opens, hasLength(2));
        expect(engine.opens.last.uri, _backup.url);
        expect(engine.state.playlist.medias.single.start, at);
        // An engine that ignores Media.start still has to be corrected
        // after its first nonzero clock sample.
        engine.progress(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 550));
        expect(
          engine.seeks,
          contains(at),
          reason: 'return to the actual decoded position',
        );
      } else {
        expect(engine.opens, hasLength(1));
      }
    });
  }
  for (final mode in [
    'empty',
    'progress',
    'pause',
    'seek',
    'ordinary',
    'safer sibling',
    'no reserve',
  ]) {
    testWidgets(
      'native packet starvation: $mode',
      (tester) async {
        final lines = <PlaybackLine>[];
        final account = _PauseAccount(online: true, quick: lines);
        final primary = account.lineFor(playerTestEpisode);
        final backup = account.lineFor(playerTestEpisode, backup: true);
        lines.addAll([primary, if (mode != 'no reserve') backup]);
        if (mode == 'safer sibling') {
          // An exact runtime wins the ordinary fallback ranking but this
          // rendition has a known slow start. The other spare remains ready.
          lines.add(
            PlaybackLine(
              id: 'heavy',
              providerId: 'integration:heavy',
              episodeId: primary.episodeId,
              providerName: 'Heavy',
              title: primary.title,
              quality: primary.quality,
              format: 'hls',
              url: Uri.parse(backup.url!).resolve('heavy.m3u8').toString(),
              clientVerified: true,
              available: true,
              vodSeconds: 1800,
              startupProfile: PlaybackStartupProfile.hlsLargeOpening,
            ),
          );
        }
        final fixture = await _mount(
          tester,
          account: account,
          initialLine: primary,
          nativeLock: true,
          recoveryClock: tester.binding.clock.now,
        );
        final engine = fixture.engine;
        if (mode == 'safer sibling') {
          engine.setDuration(const Duration(minutes: 30));
        }
        const position = Duration(milliseconds: 15900);
        engine.progress(position);
        engine.buffered(const Duration(seconds: 16));
        await tester.pump(const Duration(seconds: 8, milliseconds: 275));
        if (mode != 'ordinary') {
          engine.cacheState =
              '{"underrun":true,"idle":false,"eof":false,'
              '"fw-bytes":0,"cache-duration":0,"reader-pts":16,'
              '"cache-end":16,"total-bytes":701408}';
        }
        engine.setBuffering(true);
        await tester.pump();
        for (var tick = 1; tick <= 15; tick++) {
          if (mode == 'progress') {
            engine.buffered(Duration(milliseconds: 16000 + tick));
          }
          if (mode == 'seek' && tick == 5) {
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
            await tester.pump();
            expect(engine.seeks, isNotEmpty);
          }
          if (mode == 'pause' && tick == 5) {
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
          }
          await tester.pump(const Duration(seconds: 1));
          if (tick < 5) expect(engine.opens, hasLength(1));
          if (mode == 'empty' && tick == 5) expect(engine.opens, hasLength(2));
          if (engine.opens.length > 1) break;
        }
        if (mode == 'empty' || mode == 'safer sibling') {
          expect(engine.opens, hasLength(2));
          expect(engine.opens.last.uri, backup.url);
          expect(engine.state.playlist.medias.single.start, position);
        } else {
          expect(engine.opens, hasLength(1));
        }
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );
  }
  testWidgets(
    'buffering stall does not auto-switch line even when autoSwitchLine is enabled',
    (tester) async {
      final fixture = await _mount(
        tester,
        account: _PauseAccount(
          online: true,
          autoSwitch: true,
          quick: [_primary, _backup],
        ),
      );
      expect(fixture.engine.opens, hasLength(1));
      fixture.engine.progress(const Duration(seconds: 15));
      fixture.engine.buffered(const Duration(seconds: 15));
      await tester.pump();
      // Simulate prolonged buffering stall with no position advance.
      fixture.engine.setBuffering(true);
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(
        fixture.engine.opens,
        hasLength(1),
        reason: 'Buffering stalls must never auto-switch away from active line',
      );
      expect(fixture.engine.opens.single.uri, Media(_primary.url!).uri);
    },
  );
  testWidgets('switching to a shorter line clamps pending resume seek safely', (
    tester,
  ) async {
    final account = _PauseAccount(
      online: true,
      autoSwitch: false,
      quick: [_primary, _backup],
    );
    final fixture = await _mount(
      tester,
      viewport: const Size(1280, 720),
      account: account,
    );
    fixture.engine.progress(const Duration(seconds: 120));
    await tester.pump();
    // Manually select backup from desktop sidebar lines tab.
    await tester.tap(find.textContaining('线路 ('));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Backup fixture'));
    await tester.pump();
    await tester.pump();
    expect(fixture.engine.opens.last.uri, Media(_backup.url!).uri);
    // Report a shorter duration than the previous 120s position; seek target
    // must clamp safely inside the new duration and actively seek instead of
    // leaving mpv stuck on an out-of-range --start offset.
    fixture.engine.setDuration(const Duration(seconds: 60));
    await tester.pump(const Duration(milliseconds: 300));
    expect(fixture.engine.seeks, isNotEmpty);
    expect(fixture.engine.seeks, contains(const Duration(seconds: 57)));
    expect(
      fixture.engine.seeks.every((seek) => seek <= const Duration(seconds: 57)),
      isTrue,
    );
  });
}

const _primary = PlaybackLine(
  id: 'pause-primary',
  episodeId: -9002,
  providerId: 'integration:primary',
  providerName: 'Primary fixture',
  title: 'Primary fixture',
  quality: 'Original',
  format: 'avi',
  url: 'file:///pause-fixture-primary.avi',
  available: true,
  clientVerified: true,
);

Future<_Fixture> _mount(
  WidgetTester tester, {
  _PauseAccount? account,
  AnimeSubject? subject,
  BangumiMetadataRepository? bangumi,
  String skipPayload = '{"found":false}',
  bool nativeLock = false,
  DateTime Function()? recoveryClock,
  bool reachFirstFrame = true,
  owned.NativeMediaPreparer prepareMedia = _prepareFixtureMedia,
  Future<bool> Function()? readDecodedFrame,
  Duration? resumePosition,
  List<AnimeEpisode> episodes = const [playerTestEpisode],
  AnimeEpisode? initialEpisode,
  PlaybackLine? initialLine = _primary,
  Size viewport = const Size(1280, 800),
  ThemeData? theme,
}) async {
  account ??= _PauseAccount();
  final activeAccount = account;
  final temp = (await tester.runAsync(() async {
    final temp = await Directory.systemTemp.createTemp('zeluna-pause-unit-');
    Hive.init('${temp.path}/hive');
    await SubtitleStore.open(null);
    return temp;
  }))!;
  tester.view.physicalSize = viewport;
  tester.view.devicePixelRatio = 1;
  final engine = _RecordingEngine();
  final player = Player(
    platformPlayer: nativeLock ? _NativeLockEngine(engine) : engine,
  );
  final surface = _HeadlessSurface(player);
  late owned.NativeVideoController native;

  const wakelockChannel =
      'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMessageHandler(
        wakelockChannel,
        (_) async => const StandardMessageCodec().encodeMessage([null]),
      );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    // An unused single-subscription stream has no consumer to finish close.
    unawaited(activeAccount.expanded.close());
    await tester.runAsync(() async {
      await Hive.close();
      await temp.delete(recursive: true);
    });
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler(wakelockChannel, null);
    expect(engine.disposeCalls, 1, reason: 'Page owns the injected engine');
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        animeControllerProvider.overrideWith(() => activeAccount),
        episodeSkipRepositoryProvider.overrideWith((ref) {
          final repo = EpisodeSkipRepository(
            client: MockClient((r) async => http.Response(skipPayload, 200)),
          );
          ref.onDispose(repo.dispose);
          return repo;
        }),
        if (bangumi != null)
          bangumiMetadataRepositoryProvider.overrideWithValue(bangumi),
      ],
      child: MaterialApp(
        theme: theme ?? ThemeData.dark(),
        home: PlayerPage(
          recoveryClock: recoveryClock,
          nativeVideoControllerFactory: (readSerial) =>
              native = owned.NativeVideoController.forTesting(
                player: player,
                surfaceController: surface,
                readOpenSerial: readSerial,
                readDecodedFrame: readDecodedFrame ?? () async => true,
                prepareMedia: prepareMedia,
              ),
          request: PlaySessionRequest(
            subject:
                subject ??
                (account.online
                    ? playerTestSubject.copyWith(source: 'integration')
                    : playerTestSubject),
            episodes: episodes,
            episode: initialEpisode ?? episodes.first,
            offlineOnly: !account.online,
            initialLine: initialLine,
            resumePosition: resumePosition,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  expect(
    engine.opens,
    hasLength(
      initialLine != null && activeAccount.verification == null ? 1 : 0,
    ),
  );
  if (reachFirstFrame) {
    engine.progress(const Duration(seconds: 15));
    await tester.pump();
    await tester.pump();
    if (resumePosition != null && resumePosition > Duration.zero) {
      // The engine echoes a seek target before the playback clock moves.
      await tester.pump(const Duration(milliseconds: 300));
      engine.advanceIfPlaying(const Duration(milliseconds: 150));
    }
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(account.firstFrames, greaterThan(0));
  }
  return _Fixture(engine, account, native);
}

Future<void> _expectReadyPlayback(WidgetTester tester, _Fixture fixture) async {
  expect(fixture.engine.state.playing, isTrue);
  fixture.engine.progress(const Duration(seconds: 20));
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
  expect(
    find.text('0:20 / 3:00'),
    findsWidgets,
    reason: 'Current engine progress must reach the real page event guard',
  );
  expect(
    find.byType(CircularProgressIndicator),
    findsNothing,
    reason: 'The current open must finish loading',
  );
  final opens = fixture.engine.opens.length;
  for (var second = 21; second <= 51; second++) {
    fixture.engine.progress(Duration(seconds: second));
    await tester.pump(const Duration(seconds: 1));
  }
  expect(
    fixture.engine.opens,
    hasLength(opens),
    reason: 'No abandoned watchdog may retry the successfully resumed media',
  );
}

// Network policy and loopback lifetime are covered by transport tests. These
// page regressions use a recording decoder, so no real listener is required.
Future<Media> _prepareFixtureMedia(
  String resource, {
  required Map<String, String> headers,
  String format = '',
  bool publicHttpOnly = false,
  void Function(MediaTransportFailure)? onFailure,
}) async => Media(resource, httpHeaders: headers);

class _Fixture {
  _Fixture(this.engine, this.account, this.native);
  final _RecordingEngine engine;
  final _PauseAccount account;
  final owned.NativeVideoController native;
}

class _RecordingEngine extends PlatformPlayer {
  _RecordingEngine() : super(configuration: const PlayerConfiguration());
  Completer<void>? pendingStop;
  String cacheState = '';
  final opens = <({String uri, bool play})>[];
  bool failNextOpen = false;
  int playCalls = 0;
  int pauseCalls = 0;
  int disposeCalls = 0;

  Future<void> _tail = Future<void>.value();
  Completer<void>? _nextOpenGate;
  final appliedOpenUris = <String>[];
  int blockedOpens = 0;
  int playingEffects = 0;
  VoidCallback? afterNextOpen;

  Completer<void> delayNextOpen() => _nextOpenGate = Completer<void>();

  Future<void> _locked(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) {
    final media = playable as Media;
    opens.add((uri: media.uri, play: play));
    final gate = _nextOpenGate;
    _nextOpenGate = null;
    final failOpen = failNextOpen;
    failNextOpen = false;
    return _locked(() async {
      if (gate != null) {
        blockedOpens++;
        await gate.future;
      }
      if (failOpen) {
        throw StateError('fixture engine cannot open current media');
      }
      appliedOpenUris.add(media.uri);
      state = state.copyWith(
        playlist: Playlist([media]),
        playing: play,
        position: Duration.zero,
        duration: const Duration(minutes: 3),
      );
      if (play) playingEffects++;
      playlistController.add(state.playlist);
      playingController.add(play);
      durationController.add(state.duration);
      final afterOpen = afterNextOpen;
      afterNextOpen = null;
      afterOpen?.call();
    });
  }

  void advanceIfPlaying(Duration delta) {
    if (state.playing) progress(state.position + delta);
  }

  void fail(String message) => errorController.add(message);
  void startFollowingEpisode() {
    // media_kit emits distinct completion transitions for consecutive media.
    state = state.copyWith(completed: false);
    completedController.add(false);
    progress(const Duration(seconds: 15));
  }

  void finish() {
    state = state.copyWith(completed: true);
    completedController.add(true);
  }

  void publishTrack(String id, String label) {
    final tracks = Tracks(audio: [AudioTrack(id, label, null)]);
    state = state.copyWith(tracks: tracks);
    tracksController.add(tracks);
  }

  void progress(Duration value) {
    state = state.copyWith(position: value);
    positionController.add(value);
  }

  void buffered(Duration value) {
    state = state.copyWith(buffer: value);
    bufferController.add(value);
  }

  void setBuffering(bool value) {
    state = state.copyWith(buffering: value);
    bufferingController.add(value);
  }

  void setDuration(Duration value) {
    state = state.copyWith(duration: value);
    durationController.add(value);
  }

  @override
  Future<void> play() {
    playCalls++;
    return _locked(() async {
      playingEffects++;
      state = state.copyWith(playing: true);
      playingController.add(true);
    });
  }

  @override
  Future<void> pause() {
    pauseCalls++;
    return _locked(() async {
      state = state.copyWith(playing: false);
      playingController.add(false);
    });
  }

  @override
  Future<void> playOrPause() => state.playing ? pause() : play();
  @override
  Future<void> stop() async {
    final gate = pendingStop;
    pendingStop = null;
    if (gate != null) await gate.future;
    state = state.copyWith(playing: false, position: Duration.zero);
    playingController.add(false);
  }

  @override
  Future<void> seek(Duration duration) async {
    seeks.add(duration);
    progress(duration);
  }

  final seeks = <Duration>[];
  @override
  Future<void> setVolume(double volume) async {
    state = state.copyWith(volume: volume);
    volumeController.add(volume);
  }

  @override
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
    rateController.add(rate);
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await super.dispose();
  }
}

// Uses the actual media-kit static native mutex without constructing libmpv.
// Commands take that same mutex exactly as NativePlayer does; bypassing the
// mutex is only valid for a command dispatched by the owning gate.
class _NativeLockEngine implements NativePlayer {
  _NativeLockEngine(this.engine);
  final _RecordingEngine engine;

  @override
  PlayerState get state => engine.state;
  @override
  PlayerStream get stream => engine.stream;
  @override
  PlayerConfiguration get configuration => engine.configuration;
  @override
  Future<void> get waitForPlayerInitialization => Future<void>.value();
  @override
  Future<void> get waitForVideoControllerInitializationIfAttached =>
      Future<void>.value();

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) {
    if (!synchronized) return engine.open(playable, play: play);
    return NativePlayer.lock.synchronized(
      () => engine.open(playable, play: play),
    );
  }

  @override
  Future<void> play({bool synchronized = true}) {
    if (!synchronized) return engine.play();
    return NativePlayer.lock.synchronized(() => engine.play());
  }

  @override
  Future<void> pause({bool synchronized = true}) {
    if (!synchronized) return engine.pause();
    return NativePlayer.lock.synchronized(() => engine.pause());
  }

  @override
  Future<void> stop({
    bool open = false,
    bool notify = true,
    bool synchronized = true,
  }) => engine.stop();
  @override
  Future<void> seek(Duration position, {bool synchronized = true}) {
    if (!synchronized) return engine.seek(position);
    return NativePlayer.lock.synchronized(() => engine.seek(position));
  }

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) =>
      engine.setRate(rate);
  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) =>
      engine.setVolume(volume);
  @override
  Future<void> dispose({bool synchronized = true}) => engine.dispose();
  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => property == 'demuxer-cache-state' ? engine.cacheState : '';
  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeadlessSurface implements VideoController {
  _HeadlessSurface(this.player);
  @override
  final Player player;
  @override
  final platform = Completer<PlatformVideoController>();
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final id = ValueNotifier<int?>(null);
  @override
  final rect = ValueNotifier<Rect?>(null);
  @override
  Future<void> setSize({int? width, int? height}) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

VoidCallback _pauseCommand(WidgetTester tester) {
  final button = find
      .descendant(
        of: find.byTooltip('暂停').first,
        matching: find.byType(IconButton),
      )
      .first;
  return tester.widget<IconButton>(button).onPressed!;
}

const _backup = PlaybackLine(
  id: 'pause-backup',
  episodeId: -9002,
  providerId: 'integration:backup',
  providerName: 'Backup fixture',
  title: 'Backup fixture',
  quality: 'Original',
  format: 'avi',
  url: 'http://127.0.0.1:1/pause-backup.avi',
  available: true,
  clientVerified: true,
);
const _unverifiedBackup = PlaybackLine(
  id: 'pause-backup',
  episodeId: -9002,
  providerId: 'integration:backup',
  providerName: 'Backup fixture',
  title: 'Backup fixture',
  quality: 'Original',
  format: 'avi',
  url: 'http://127.0.0.1:1/pause-backup.avi',
  available: true,
);

class _RotatingAccount extends _PauseAccount {
  _RotatingAccount({
    super.online = true,
    super.rememberLine,
    super.quick,
    super.syncProgress,
    super.outroSeconds,
  });

  int _account = 0;
  int _rules = 0;
  int expandedRequests = 0;
  final warmed = <int>[];

  @override
  Future<void> prefetchPlaybackForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    warmed.add(episode.id);
  }

  @override
  int get accountContextVersion => _account;
  @override
  bool isAccountContextCurrent(int version) => version == _account;
  @override
  (int, Object?) get playbackInventoryScope => (accountContextVersion, _rules);

  void refresh(String change) {
    if (change == 'account') {
      _account++;
    } else if (change != 'cache') {
      _rules++;
    }
    playbackCacheScope = Object();
    final old = state.requireValue;
    state = AsyncData(
      old.copyWith(
        settings: old.settings.copyWith(autoNext: !old.settings.autoNext),
      ),
    );
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    expandedRequests++;
    if (_rules == 0 && _account == 0) return expanded.stream;
    return Stream.value(
      PlaybackLineLookupUpdate(
        lines: [lineFor(episode)],
        completedRules: 1,
        totalRules: 1,
        phase: PlaybackLineLookupPhase.complete,
      ),
    );
  }
}

class _PostingAccount extends _RotatingAccount {
  _PostingAccount() : super(quick: const [_primary, _backup]);

  final sent = <int>[];
  final reply = Completer<DanmakuComment>();
  @override
  Future<AnimeState> build() async => (await super.build()).copyWith(
    danmaku: const DanmakuSettings(enabled: true),
    accountSession: LocalAccountSession(
      current: LocalAccount(
        id: 'fixture',
        email: '',
        nickname: 'fixture',
        createdAt: DateTime.utc(2026),
        lastLoginAt: DateTime.utc(2026),
        cloudAuthenticated: true,
      ),
    ),
  );

  @override
  Future<DanmakuComment> publishDanmaku({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required Duration position,
    required String text,
  }) {
    sent.add(episode.id);
    return reply.future;
  }
}

class _RefreshAccount extends _PauseAccount {
  final calls = <(int, bool)>[];
  final ready = Completer<void>();

  @override
  Future<DanmakuTimeline> danmakuTimelineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool forceRefresh = false,
  }) async {
    calls.add((episode.id, forceRefresh));
    if (!forceRefresh) return const DanmakuTimeline();
    await ready.future;
    return super.danmakuTimelineForEpisode(
      subject,
      episode,
      forceRefresh: true,
    );
  }
}

class _SequenceAccount extends _PauseAccount {
  _SequenceAccount({required super.online}) : super(outroSeconds: 1);
  final completed = <int>[];

  @override
  Future<void> recordRecommendationCompleted(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {
    completed.add(episode.id);
  }

  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    episodeRequests.add(episode.id);
    return [lineFor(episode)];
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => const Stream.empty();
}

class _PauseAccount extends IsolatedPlayerTestAccount {
  _PauseAccount({
    this.online = false,
    this.rememberLine = false,
    this.quick = const [_primary],
    this.autoSwitch = true,
    this.autoSkipOp = false,
    this.autoSkipEd = false,
    this.introStartSeconds = 0,
    this.introSeconds = 0,
    this.outroSeconds = 0,
    this.syncProgress = false,
  }) : super(mediaBase: Uri.parse('http://127.0.0.1:1/'));
  NextEpisodeWarmupBundle? warmup;
  void prepareTransition(PlaybackLine primary, PlaybackLine? backup) {
    final identity = playerTestSecondEpisode.identityKey(
      subjectKey: playerTestSubject.copyWith(source: 'integration').identityKey,
    );
    warmup = NextEpisodeWarmupCache().write(
      identity,
      episodeIdentity: identity,
      primary: primary,
      fallbacks: [?backup],
    );
  }

  @override
  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) => episode.id == playerTestSecondEpisode.id ? warmup : null;
  final bool syncProgress;
  final bool online;
  final bool rememberLine;
  bool denyReturn = false;

  @override
  bool allowsRecentRoute(
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine line,
  ) => !denyReturn || episode.id != playerTestEpisode.id || line.id != 'played';

  @override
  Object playbackCacheScope = Object();
  @override
  Future<void> rememberPlaybackProvider({
    required AnimeSubject subject,
    required PlaybackLine line,
    required int expectedAccountContextVersion,
  }) async {}
  final bool autoSwitch;
  final bool autoSkipOp, autoSkipEd;
  final int introStartSeconds;
  final int introSeconds;
  final int outroSeconds;
  final episodeRequests = <int>[];
  final List<PlaybackLine> quick;
  Completer<List<PlaybackLine>>? quickResult;
  final expanded = StreamController<PlaybackLineLookupUpdate>();
  Completer<PlaybackLine>? verification;
  RulePlaybackCancellationToken? lastVerificationToken;
  Future<PlaybackLine> Function(PlaybackLine)? onCheck;
  int inventoryChecks = 0;
  int blockedVerifications = 0;
  int backupRequests = 0;
  List<PlaybackLine> startupBackups = const [];
  Completer<List<PlaybackLine>>? pendingBackup;
  @override
  Future<AnimeState> build() async => (await super.build()).copyWith(
    misc: MiscSettings(bangumiAutoSyncProgress: syncProgress),
    settings: PlaybackSettings(
      rememberLine: rememberLine,
      autoNext: outroSeconds > 0,
      autoSkipOp: autoSkipOp,
      autoSkipEd: autoSkipEd,
      skipIntroStartSeconds: introStartSeconds,
      skipIntroSeconds: introSeconds,
      skipOutroSeconds: outroSeconds,
      autoSwitchLine: autoSwitch,
    ),
  );
  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    episodeRequests.add(episode.id);
    if (episode.id == playerTestSecondEpisode.id) return [];
    return quickResult == null ? quick : await quickResult!.future;
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => episode.id == playerTestSecondEpisode.id
      ? const Stream.empty()
      : expanded.stream;
  @override
  Future<List<PlaybackLine>> prepareSingleBackupForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required PlaybackLine currentLine,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    backupRequests++;
    return pendingBackup == null ? startupBackups : await pendingBackup!.future;
  }

  @override
  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (!forceRefresh && !enrichMetadata) inventoryChecks++;
    if (forceRefresh && onCheck != null) return onCheck!(line);
    if (forceRefresh && line.id == _backup.id && verification != null) {
      blockedVerifications++;
      lastVerificationToken = cancellationToken;
      return verification!.future;
    }
    return line;
  }
}
