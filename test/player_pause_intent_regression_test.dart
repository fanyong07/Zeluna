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
import 'package:anime/src/playback/anime_playback_history.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:anime/src/playback/playback_network.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/skip/episode_skip_resolver.dart';
import 'package:anime/src/player/subtitles/subtitle_document.dart';
import 'package:anime/src/player/subtitles/subtitle_panel.dart';
import 'package:anime/src/player/subtitles/subtitle_store.dart';
import 'package:anime/src/player/video/native_android_surface_controller.dart';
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
  group('Playback ownership', () {
    PlayerBottomBar bar(WidgetTester tester) =>
        tester.widget(find.byType(PlayerBottomBar));
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    Future<PlaybackSourcePanel> lines(WidgetTester tester) async {
      bar(tester).onLinePanel();
      await settle(tester);
      return tester.widget(find.byType(PlaybackSourcePanel));
    }

    const measured = PlaybackLine(
      id: 'mirror-startup',
      episodeId: -9002,
      providerId: 'integration:anime',
      providerName: '源A-8',
      title: 'Startup test',
      quality: '1080P',
      format: 'mp4',
      url: 'https://static.yximgs.com/verified.mp4',
      available: true,
      animeMirror: true,
      animeEpisodeMirror: true,
      serverVerified: true,
      clientVerified: true,
      startupProfile: PlaybackStartupProfile.mp4FastStart,
      latency: Duration(milliseconds: 87),
      vodSeconds: 1440,
      sizeBytes: 177000000,
    );

    for (final scenario in [
      'early mirror',
      'empty quick',
      'failed quick',
      'complete scan',
      'pause',
      'late quick success',
      'late quick failure',
      'switching disabled',
      'quick failed with switching disabled',
      'manual choice',
      'generic fallback',
      'generic backup before mirror',
      'wrong episode',
      'unverified row',
      'empty scan before quick',
      'both empty',
    ]) {
      testWidgets('anime drawer during pending startup: $scenario', (
        tester,
      ) async {
        final quick = Completer<List<PlaybackLine>>();
        final account = _LearningAccount(
          autoSwitch: !scenario.contains('disabled'),
        )..quickResult = quick;
        addTearDown(account.networkEvents.close);
        final fixture = await _mount(
          tester,
          account: account,
          subject: playerTestSubject.copyWith(source: 'bangumi'),
          initialLine: null,
          reachFirstFrame: false,
          playbackNetworkFactory: account.monitor,
        );
        await lines(tester);
        expect(account.expanded.hasListener, isTrue);
        Future<void> publish(
          List<PlaybackLine> rows, {
          bool complete = false,
        }) async {
          account.expanded.add(
            PlaybackLineLookupUpdate(
              lines: rows,
              completedRules: complete ? 30 : 21,
              totalRules: 30,
              phase: complete
                  ? PlaybackLineLookupPhase.complete
                  : PlaybackLineLookupPhase.verification,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
        }

        switch (scenario) {
          case 'pause':
            bar(tester).onLinePanel();
            await settle(tester);
            await tester.tap(find.byTooltip('播放设置'));
            await settle(tester);
            tester
                .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
                .sleepTimer!
                .onTriggered();
          case 'empty quick':
            quick.complete([]);
          case 'failed quick':
          case 'quick failed with switching disabled':
            quick.completeError(TimeoutException('quick'));
          case 'manual choice':
          case 'generic fallback':
          case 'generic backup before mirror':
            await publish([_backup]);
            expect(fixture.engine.opens, isEmpty);
            if (scenario == 'manual choice') {
              tester
                  .widget<PlaybackSourcePanel>(find.byType(PlaybackSourcePanel))
                  .onSelected(_backup);
              await settle(tester);
            }
          case 'wrong episode':
            await publish([
              const PlaybackLine(
                id: 'wrong',
                episodeId: 987,
                providerId: 'integration:anime',
                providerName: '源A',
                title: 'Other episode',
                quality: '1080P',
                format: 'mp4',
                url: 'https://static.yximgs.com/other.mp4',
                available: true,
                animeMirror: true,
                animeEpisodeMirror: true,
                serverVerified: true,
                clientVerified: true,
              ),
            ]);
            expect(fixture.engine.opens, isEmpty);
          case 'unverified row':
            await publish([_unverifiedBackup]);
            expect(fixture.engine.opens, isEmpty);
          case 'empty scan before quick':
          case 'both empty':
            await publish([], complete: true);
            expect(fixture.engine.opens, isEmpty);
            quick.complete(scenario == 'both empty' ? [] : [measured]);
        }
        await tester.pump();
        if (!const {
          'generic fallback',
          'empty scan before quick',
          'both empty',
        }.contains(scenario)) {
          await publish([measured], complete: scenario == 'complete scan');
          if (scenario != 'pause' && scenario != 'manual choice') {
            expect(
              fixture.engine.opens.single.uri,
              measured.url,
              reason:
                  'A verified route arrived before the last source finished',
            );
          }
        }
        if (!quick.isCompleted) {
          if (scenario == 'late quick failure') {
            quick.completeError(TimeoutException('late quick'));
          } else {
            quick.complete(scenario == 'late quick success' ? [_backup] : []);
          }
        }
        await settle(tester);
        final expected = switch (scenario) {
          'pause' || 'both empty' => null,
          'manual choice' || 'generic fallback' => _backup,
          _ => measured,
        };
        expect(fixture.engine.opens.map((o) => o.uri), [
          if (expected != null) expected.url,
        ]);
        if (expected != null) {
          expect(bar(tester).line?.id, expected.id);
          expect(find.textContaining('当前集还没有选中可播放线路'), findsNothing);
        }
      });
    }

    const externalUrl = 'https://media.example.test/unrelated.mp4';
    const episodes = [playerTestEpisode, playerTestSecondEpisode];

    testWidgets('anime drawer opened while the previous episode is stopping', (
      tester,
    ) async {
      final account = _LearningAccount();
      addTearDown(account.networkEvents.close);
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(source: 'bangumi'),
        episodes: episodes,
        initialEpisode: playerTestSecondEpisode,
        initialLine: account.lineFor(playerTestSecondEpisode),
        playbackNetworkFactory: account.monitor,
      );
      final quick = account.quickResult = Completer<List<PlaybackLine>>();
      final stop = fixture.engine.pendingStop = Completer<void>();
      await bar(tester).onPreviousEpisode!();
      await lines(tester);
      expect(account.expanded.hasListener, isFalse);
      expect(fixture.engine.opens, hasLength(1));
      stop.complete();
      await settle(tester);
      expect(account.expanded.hasListener, isTrue);
      account.expanded.add(
        const PlaybackLineLookupUpdate(
          lines: [measured],
          completedRules: 21,
          totalRules: 30,
          phase: PlaybackLineLookupPhase.verification,
        ),
      );
      await settle(tester);
      expect(fixture.engine.opens.last.uri, measured.url);
      quick.complete([]);
      await settle(tester);
      expect(fixture.engine.opens, hasLength(2));
      expect(bar(tester).line?.episodeId, playerTestEpisode.id);
    });

    for (final change in ['account', 'rules']) {
      testWidgets(
        'automatic recovery preserves viewing ownership after $change',
        (tester) async {
          final account = _RotatingAccount(
            rememberLine: true,
            quick: const [_primary, _backup],
          );
          final f = await _mount(tester, account: account);
          final e = f.engine;
          e.progress(const Duration(seconds: 112));
          await settle(tester);
          final saved = account.latestPosition;
          account.refresh(change);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 900));
          e.fail('interrupted');
          await settle(tester);
          expect(e.opens, hasLength(2));
          e.progress(const Duration(milliseconds: 112300));
          await settle(tester);
          e.advanceIfPlaying(const Duration(milliseconds: 500));
          await settle(tester);
          e.progress(e.state.duration);
          await tester.pump();
          e.finish();
          await settle(tester);
          expect(account.firstFrames, 1);
          expect(
            account.latestPosition,
            change == 'account' ? saved : const Duration(minutes: 3),
          );
        },
      );
    }

    testWidgets(
      'a blocked segment and unknown duration cannot mark a VOD watched',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final f = await _mount(
          tester,
          account: account,
          episodes: episodes,
          initialLine: account.lineFor(playerTestEpisode),
        );
        f.engine.setDuration(Duration.zero);
        await settle(tester);
        f.native.onTransportFailure!(
          const MediaTransportFailure(
            MediaTransportFailureKind.http,
            manifest: false,
            status: 503,
            segmentBlocked: true,
          ),
        );
        f.engine.finish();
        await settle(tester);
        expect(account.completed, isEmpty);
        expect(
          f.engine.opens.map((o) => o.uri),
          isNot(contains(account.lineFor(playerTestSecondEpisode).url)),
        );
      },
    );

    testWidgets('return stops playback before source cancellation finishes', (
      tester,
    ) async {
      final gate = Completer<void>();
      final account = _PauseAccount(online: true);
      account.expanded.onCancel = () => gate.future;
      final f = await _mount(tester, account: account);
      await settle(tester);
      expect(account.expanded.hasListener, isTrue);
      await tester.binding.handlePopRoute();
      await settle(tester);
      final playing = f.engine.state.playing;
      gate.complete();
      await settle(tester);
      expect(playing, isFalse);
    });

    for (final switchEpisode in [false, true]) {
      testWidgets(
        'drag belongs to the opening where it started (switch=$switchEpisode)',
        (tester) async {
          final f = await _mount(
            tester,
            account: _SequenceAccount(online: true),
            episodes: episodes,
            viewport: const Size(412, 890),
          );
          final e = f.engine;
          final oldSeek = bar(tester).onSeek;
          final surface = find.byKey(const ValueKey('playerGestureSurface'));
          final finger = await tester.startGesture(tester.getCenter(surface));
          await finger.moveBy(const Offset(32, 0));
          await tester.pump();
          await finger.moveBy(const Offset(124, 0));
          await tester.pump();
          if (switchEpisode) {
            e.progress(e.state.duration);
            await tester.pump();
            e.finish();
            await settle(tester);
            expect(e.opens, hasLength(2));
            e.startFollowingEpisode();
            await settle(tester);
          }
          await finger.up();
          await settle(tester);
          expect(e.seeks, switchEpisode ? isEmpty : isNotEmpty);
          if (switchEpisode) {
            await oldSeek(const Duration(seconds: 172));
            await settle(tester);
            expect(e.seeks, isEmpty);
          }
        },
        variant: const TargetPlatformVariant({TargetPlatform.android}),
      );
    }

    testWidgets(
      'subtitle ownership: switching and leaving invalidate pending restores',
      (tester) async {
        final fixture = await _mount(
          tester,
          account: _SequenceAccount(online: true),
          episodes: episodes,
        );
        await tester.tap(find.byTooltip('字幕'));
        await settle(tester);
        final c = tester
            .widget<SupplementalSubtitlePanel>(
              find.byType(SupplementalSubtitlePanel),
            )
            .controller;
        final current = c.generation;
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(c.isCurrent(current), isTrue, reason: 'only the panel closed');
        final late = SubtitleDocument(
          hash: 'old',
          fileName: 'old.srt',
          language: 'ja',
          cues: const [SubtitleCue(0, 3000, 'old')],
        );
        Future<void> rejectLateResult(int generation) async {
          c.reportSource('late failure', expectedGeneration: generation);
          expect(c.sourceMessage, isNull);
          expect(
            await c.selectDocument(late, expectedGeneration: generation),
            isFalse,
          );
          expect(c.document, isNull);
          expect(c.store.documentFor(c.episodeKey, 'ja'), isNull);
        }

        final engine = fixture.engine;
        final switching = engine.pendingStop = Completer<void>();
        await bar(tester).onNextEpisode!();
        await settle(tester);
        expect(engine.pendingStop, isNull);
        await rejectLateResult(current);
        switching.complete();
        await settle(tester);
        expect(engine.opens, hasLength(2));
        final next = c.generation;
        final leaving = engine.pendingStop = Completer<void>();
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(c.isCurrent(next), isFalse, reason: 'invalidated on back');
        expect(engine.disposeCalls, 0);
        await rejectLateResult(next);
        final leavingGeneration = c.generation;
        await tester.pumpWidget(const SizedBox.shrink());
        leaving.complete();
        await settle(tester);
        // Controller disposal is synchronous. _mount checks the asynchronous
        // player disposal after the platform release has drained.
        expect(c.isCurrent(leavingGeneration), isFalse);
        await rejectLateResult(next);
      },
    );

    testWidgets(
      'search after failure waits for Play, then opens the candidate once',
      (tester) async {
        final account = _SeasonAccount();
        final failed = account.quickResult = Completer<List<PlaybackLine>>();
        final fixture = await _mount(
          tester,
          account: account,
          initialLine: null,
          reachFirstFrame: false,
        );
        failed.completeError(StateError('first lookup failed'));
        await settle(tester);
        final panel = await lines(tester);
        account.quickResult = null;
        await panel.onSearch();
        await settle(tester);
        expect(bar(tester).line?.id, _SeasonAccount.route.id);
        expect(fixture.engine.opens, isEmpty);
        await bar(tester).onPlayPause();
        await settle(tester);
        expect(fixture.engine.opens.map((o) => o.uri), [
          _SeasonAccount.route.url,
        ]);
        fixture.engine.progress(const Duration(seconds: 12));
        await settle(tester);
        expect(account.firstFrames, 1);
      },
    );

    testWidgets(
      'subtitle ownership: a temporary link leaves catalogue preferences alone',
      (tester) async {
        final f = await _mount(tester, account: _PauseAccount(online: true));
        Future<SupplementalSubtitlePanel> subtitles() async {
          await tester.tap(find.byTooltip('字幕'));
          await settle(tester);
          final panel = tester.widget<SupplementalSubtitlePanel>(
            find.byType(SupplementalSubtitlePanel),
          );
          await tester.binding.handlePopRoute();
          await settle(tester);
          return panel;
        }

        final original = (await subtitles()).controller;
        final key = original.subjectKey;
        final language = original.language;
        await (await lines(tester)).onOpenNetwork(externalUrl, const {});
        await settle(tester);
        f.engine.startFollowingEpisode();
        await settle(tester);
        final external = (await subtitles()).controller;
        expect(external.subjectKey, isNot(key));
        final before = external.store.preferences(key);
        final changed = language == 'ja' ? 'en' : 'ja';
        await tester.runAsync(() => external.setLanguage(changed));
        await settle(tester);
        expect(external.store.preferences(key), before);
        (await lines(tester)).onSelected(_primary);
        await settle(tester);
        final restored = (await subtitles()).controller;
        expect(restored.subjectKey, key);
        expect(restored.language, language);
      },
    );

    testWidgets(
      'network playback does not complete or advance the catalogue episode',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
        );
        final engine = fixture.engine;
        engine.progress(const Duration(seconds: 31));
        await tester.pump();
        final panel = await lines(tester);
        await panel.onOpenNetwork(externalUrl, const {});
        await settle(tester);
        expect(engine.opens.last.uri, externalUrl);
        engine.startFollowingEpisode();
        await settle(tester);
        engine.progress(engine.state.duration);
        await tester.pump();
        engine.finish();
        await settle(tester);
        expect(account.completed, isEmpty);
        expect(account.latestPosition, const Duration(seconds: 31));
        expect(engine.opens, hasLength(2));
        await bar(tester).onNextEpisode!();
        await settle(tester);
        expect(
          engine.opens.last.uri,
          account.lineFor(playerTestSecondEpisode).url,
        );
      },
    );

    testWidgets('return from a manual link restores the catalogue clock', (
      tester,
    ) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(tester, account: account);
      final engine = fixture.engine;
      engine.progress(const Duration(seconds: 31));
      await tester.pump();
      await (await lines(tester)).onOpenNetwork(externalUrl, const {});
      await settle(tester);
      engine.startFollowingEpisode();
      await settle(tester);
      engine.progress(const Duration(seconds: 92));
      await tester.pump();
      expect(engine.seeks, isEmpty);
      final panel = await lines(tester);
      panel.onSelected(_primary);
      await settle(tester);
      expect(engine.opens.last.uri, Media(_primary.url!).uri);
      engine.progress(const Duration(milliseconds: 200));
      await settle(tester);
      expect(engine.seeks, contains(const Duration(seconds: 31)));
      expect(engine.seeks, isNot(contains(const Duration(seconds: 92))));
    });

    testWidgets(
      'a local route with a catalogue id does not earn a recommendation or progress',
      (tester) async {
        const local = PlaybackLine(
          id: 'local:1',
          episodeId: -9002,
          providerId: 'local',
          providerName: '本地文件',
          title: '本地视频',
          quality: '原始',
          format: 'avi',
          url: 'file:///fixture.avi',
          available: true,
        );
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
          initialLine: local,
          reachFirstFrame: false,
        );
        final engine = fixture.engine;
        account.enableDanmaku();
        engine.progress(const Duration(seconds: 15));
        await settle(tester);
        expect(fixture.native.hasDecodedFrame, isTrue);
        expect(account.danmakuRequests, isEmpty);
        await tester.tap(find.byTooltip('字幕'));
        await settle(tester);
        final subtitles = tester
            .widget<SupplementalSubtitlePanel>(
              find.byType(SupplementalSubtitlePanel),
            )
            .controller;
        expect(
          subtitles.episodeKey,
          isNot(
            playerTestEpisode.scopedKey(
              subjectKey: playerTestSubject
                  .copyWith(source: 'integration')
                  .identityKey,
            ),
          ),
        );
        engine.progress(engine.state.duration);
        await tester.pump();
        engine.finish();
        await settle(tester);
        expect(account.firstFrames, 0);
        expect(account.latestPosition, Duration.zero);
        expect(account.completed, isEmpty);
        expect(engine.opens, hasLength(1));
      },
    );
  });

  group('P0 season', () {
    // This provider repeats its row id, opaque episode key and signed media
    // request across seasons. Only the catalogue context can distinguish them.
    AnimeEpisode episode(int season, int absolute, int local) => AnimeEpisode(
      id: -9002,
      subjectId: playerTestSubject.id,
      number: absolute,
      title: '',
      airdate: null,
      duration: '180',
      description: '',
      stableKey: 'season-fixture',
      seasonNumber: season,
      seasonEpisodeNumber: local,
    );
    final consecutive = [episode(1, 1, 1), episode(2, 2, 1)];
    final subject = playerTestSubject.copyWith(source: 'integration');
    String key(AnimeEpisode ep) =>
        ep.scopedKey(subjectKey: subject.identityKey);
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    for (final portrait in [false, true]) {
      testWidgets('one selected card with duplicate ids (portrait=$portrait)', (
        tester,
      ) async {
        final episodes = [episode(1, 3, 3), episode(2, 15, 3)];
        final account = _SeasonAccount();
        final fixture = await _mount(
          tester,
          account: account,
          subject: subject,
          episodes: episodes,
          initialLine: _SeasonAccount.route,
          viewport: portrait ? const Size(390, 844) : const Size(1280, 800),
          theme: ThemeData.dark().copyWith(
            platform: portrait
                ? TargetPlatform.android
                : TargetPlatform.windows,
          ),
        );
        Finder card(AnimeEpisode ep) =>
            find.byKey(ValueKey(('playerEpisode', key(ep))));
        bool? selected(AnimeEpisode ep) =>
            tester.widget<Semantics>(card(ep)).properties.selected;
        await tester.ensureVisible(card(episodes.last));
        expect(episodes.map(selected), [true, false]);
        for (final ep in episodes) {
          final season = ep.seasonNumber;
          expect(
            find.descendant(
              of: card(ep),
              matching: find.text(portrait ? '第$season季 · 第3集' : 'S$season·03'),
            ),
            findsOneWidget,
          );
        }
        await tester.tap(card(episodes.last));
        await settle(tester);
        expect(account.queries, episodes);
        expect(fixture.engine.opens, hasLength(2));
        expect(episodes.map(selected), [false, true]);
      });
    }

    testWidgets('return uses only the decoded route for the selected season', (
      tester,
    ) async {
      final account = _SeasonAccount();
      final fixture = await _mount(
        tester,
        account: account,
        subject: subject,
        episodes: consecutive,
        initialLine: _SeasonAccount.route,
      );
      final engine = fixture.engine;
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await settle(tester);
      expect(engine.opens, hasLength(2));
      expect(account.queries, consecutive);
      engine.startFollowingEpisode();
      await settle(tester);
      engine.progress(const Duration(seconds: 42));
      await tester.pump();
      account.quickResult = Completer();
      await tester.tap(find.byTooltip('上一集').hitTestable());
      await settle(tester);
      expect(engine.opens, hasLength(3));
      expect(engine.opens.map((o) => o.uri).toSet(), {
        _SeasonAccount.route.url,
      });
      expect(account.positions[consecutive.first], const Duration(seconds: 15));
      expect(account.positions[consecutive.last], const Duration(seconds: 42));
    });

    testWidgets(
      'foreign warmup and a late cancelled lookup cannot claim the next season',
      (tester) async {
        final account = _SeasonAccount();
        final fixture = await _mount(
          tester,
          account: account,
          subject: subject,
          episodes: consecutive,
          initialLine: _SeasonAccount.route,
        );
        final oldKey = key(consecutive.first);
        account.warmup = NextEpisodeWarmupCache().write(
          oldKey,
          episodeIdentity: oldKey,
          primary: _SeasonAccount.route,
        );
        expect(account.warmup, isNotNull);
        final pending = account.quickResult = Completer<List<PlaybackLine>>();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await settle(tester);
        expect(account.queries, consecutive);
        expect(fixture.engine.opens, hasLength(1));
        final token = account.lastQuery;
        account.quickResult = null;
        await tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .onPreviousEpisode!();
        await settle(tester);
        expect(token?.isCancelled, isTrue);
        expect(fixture.engine.opens, hasLength(2));
        pending.complete([_SeasonAccount.route]);
        await settle(tester);
        expect(fixture.engine.opens, hasLength(2));
        expect(account.queries.last, consecutive.first);
      },
    );

    testWidgets(
      'local subtitle binding stays in its season despite identical media',
      (tester) async {
        final account = _SeasonAccount();
        await _mount(
          tester,
          account: account,
          subject: subject,
          episodes: consecutive,
          initialLine: _SeasonAccount.route,
        );
        await tester.tap(find.byTooltip('字幕'));
        await settle(tester);
        final controller = tester
            .widget<SupplementalSubtitlePanel>(
              find.byType(SupplementalSubtitlePanel),
            )
            .controller;
        final legacy = consecutive.first.identityKey(
          subjectKey: subject.identityKey,
        );
        await tester.runAsync(() async {
          await controller.store.setBilingual(legacy, controller.lineKey, true);
          await controller.setBilingual(true);
        });
        await tester.pump();
        expect(controller.bilingual, isTrue);
        final first = controller.episodeKey;
        await tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .onNextEpisode!();
        await settle(tester);
        expect(controller.lineKey, _SeasonAccount.route.id);
        expect(
          controller.store.isBilingual(legacy, controller.lineKey),
          isTrue,
        );
        expect(controller.bilingual, isFalse);
        expect([first, controller.episodeKey], consecutive.map(key));
        await tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .onPreviousEpisode!();
        await settle(tester);
        expect(controller.bilingual, isTrue);
      },
    );

    testWidgets(
      'true EOF changes season once and ignores delayed identical-media EOF',
      (tester) async {
        final account = _SeasonAccount();
        final fixture = await _mount(
          tester,
          account: account,
          subject: subject,
          episodes: consecutive,
          initialLine: _SeasonAccount.route,
        );
        final engine = fixture.engine;
        engine.progress(engine.state.duration);
        await tester.pump();
        engine.finish();
        await settle(tester);
        expect(engine.opens, hasLength(2));
        expect(account.queries, consecutive);
        engine.startFollowingEpisode();
        await tester.pump();
        engine.emitStaleCompletion();
        await settle(tester);
        expect(account.finished, [consecutive.first]);
        expect(account.positions[consecutive.first], engine.state.duration);
        expect(engine.opens, hasLength(2));
      },
    );
  });

  group('P0 transitions', () {
    const third = AnimeEpisode(
      id: -9004,
      subjectId: -9001,
      number: 3,
      title: 'Third',
      airdate: null,
      duration: '180',
      description: '',
    );
    const episodes = [playerTestEpisode, playerTestSecondEpisode, third];
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    testWidgets(
      'native disposal failure stays local and does not trigger another dispose',
      (tester) async {
        final fixture = await _mount(tester);
        fixture.engine.rejectDispose = true;
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester);
        expect(tester.takeException(), isNull);
        // _mount verifies the final disposal count after pending cleanup.
      },
    );

    for (final changeAccount in [false, true]) {
      testWidgets(
        'manual route during stop waits and checks the account (changed=$changeAccount)',
        (tester) async {
          final account = changeAccount
              ? _SwitchingAccount()
              : _SequenceAccount(online: true);
          final fixture = await _mount(
            tester,
            account: account,
            episodes: episodes,
          );
          final engine = fixture.engine;
          account.episodeRequests.clear();
          final gate = engine.pendingStop = Completer<void>();
          PlayerBottomBar bar() => tester.widget(find.byType(PlayerBottomBar));
          await bar().onNextEpisode!();
          await tester.pump();
          bar().onLinePanel();
          await settle(tester);
          const url = 'https://media.example.org/manual.mp4';
          final selecting = tester
              .widget<PlaybackSourcePanel>(find.byType(PlaybackSourcePanel))
              .onOpenNetwork(url, const {});
          await tester.pump();
          expect(engine.opens, hasLength(1));
          if (account is _RotatingAccount) {
            account.refresh('account');
            await tester.pump();
          }
          gate.complete();
          await selecting;
          await settle(tester);
          if (changeAccount) {
            expect(engine.opens, hasLength(1));
            return;
          }
          expect(engine.opens.last.uri, url);
          expect(account.episodeRequests, isEmpty);
          final stops = engine.stopCalls;
          await bar().onNextEpisode!();
          await settle(tester);
          expect(engine.stopCalls, stops + 1);
          expect(engine.opens.last.uri, account.lineFor(third).url);
        },
      );
    }
    testWidgets(
      'a rejected stop waits for explicit play without opening the new media',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
          nativeLock: true,
        );
        final engine = fixture.engine;
        final gate = engine.pendingStop = Completer<void>();
        account.episodeRequests.clear();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump();
        gate.completeError(StateError('stop failed'));
        await settle(tester);
        expect(engine.opens, hasLength(1));
        expect(account.episodeRequests, isEmpty);
        expect(engine.state.playing, isFalse);
        expect(find.textContaining('未能停止上一集'), findsWidgets);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await settle(tester);
        expect(engine.opens, hasLength(2));
        expect(
          engine.opens.last.uri,
          account.lineFor(playerTestSecondEpisode).url,
        );
      },
    );

    testWidgets('failure of both stop and pause retires the old decoder', (
      tester,
    ) async {
      final fixture = await _mount(
        tester,
        account: _SequenceAccount(online: true),
        episodes: episodes,
        nativeLock: true,
      );
      final engine = fixture.engine;
      engine.rejectPause = true;
      final gate = engine.pendingStop = Completer<void>();
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump();
      gate.completeError(StateError('stop failed'));
      await settle(tester);
      expect(fixture.native.isDisposed, isTrue);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(engine.disposeCalls, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await settle(tester);
      expect(engine.opens, hasLength(1));
    });

    for (final resume in [false, true]) {
      testWidgets(
        'rejected pause and stop respect a later play request ($resume)',
        (tester) async {
          final fixture = await _mount(tester, nativeLock: true);
          final engine = fixture.engine;
          engine.rejectPause = true;
          final gate = engine.pendingStop = Completer<void>();
          _pauseCommand(tester)();
          await settle(tester);
          expect(engine.stopCalls, 1);
          if (resume) {
            engine.rejectPause = false;
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
            await settle(tester);
          }
          gate.completeError(StateError('fallback stop failed'));
          await settle(tester);
          expect(fixture.native.isDisposed, !resume);
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump();
          expect(engine.disposeCalls, resume ? 0 : 1);
          if (!resume) {
            expect(find.textContaining('播放控制失败，请退出播放页'), findsWidgets);
            expect(find.textContaining('播放器响应超时'), findsNothing);
          }
          expect(engine.opens, hasLength(resume ? 2 : 1));
          if (resume) expect(engine.state.playing, isTrue);
        },
      );
    }

    testWidgets('a rejected pause stops playback and remains resumable', (
      tester,
    ) async {
      final fixture = await _mount(tester, nativeLock: true);
      final engine = fixture.engine;
      engine.rejectPause = true;
      _pauseCommand(tester)();
      await settle(tester);
      expect(engine.state.playing, isFalse);
      expect(engine.stopCalls, 1);
      expect(engine.opens, hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await settle(tester);
      expect(engine.opens, hasLength(2));
      expect(engine.state.playing, isTrue);
    });

    testWidgets(
      'quarantined pause revokes the current local media relay before leaving',
      (tester) async {
        final fixture = await _mount(tester, nativeLock: true);
        final engine = fixture.engine;
        // Use the controller's real private-library relay. A TCP handshake
        // checks its lifetime without requesting media or contacting any origin.
        final relay = await tester.runAsync(() async {
          final media = await fixture.native.prepareMedia(
            'https://media.example.test/fixture.mp4',
            headers: const {},
            privateLibraryOrigin: Uri.parse('https://media.example.test'),
          );
          return Uri.parse(media.uri);
        });
        expect(relay?.host, InternetAddress.loopbackIPv4.address);
        Future<bool> listening() async {
          try {
            final socket = await Socket.connect(
              relay!.host,
              relay.port,
              timeout: const Duration(seconds: 3),
            );
            socket.destroy();
            return true;
          } on SocketException {
            return false;
          }
        }

        expect(await tester.runAsync(listening), isTrue);
        engine.quarantined = true;
        _pauseCommand(tester)();
        await settle(tester);
        expect(find.textContaining('播放器响应超时'), findsWidgets);
        expect(engine.stopCalls, 0);
        expect(engine.disposeCalls, 0);
        expect(await tester.runAsync(listening), isFalse);
      },
    );

    for (final leaving in [false, true]) {
      testWidgets(
        'quarantined pause cancels in-flight next lookup (leaving=$leaving)',
        (tester) async {
          final account = _RotatingAccount(rememberLine: true);
          final pending = account.warmupGate = Completer<void>();
          final fixture = await _mount(
            tester,
            account: account,
            episodes: episodes,
            nativeLock: true,
          );
          final engine = fixture.engine;
          final pause = _pauseCommand(tester);
          engine.buffered(engine.state.duration);
          engine.progress(const Duration(seconds: 30));
          await tester.pump();
          await tester.pump(const Duration(seconds: 4));
          expect(account.warmed, [playerTestSecondEpisode.id]);
          expect(account.warmupToken?.isCancelled, isFalse);
          final reply = engine.pendingPause = Completer<void>();
          pause();
          await tester.pump();
          expect(engine.pauseCalls, 1);
          final stop = engine.pendingStop = Completer<void>();
          if (leaving) {
            final scope = tester.widget<PopScope<Object?>>(
              find
                  .descendant(
                    of: find.byType(PlayerPage),
                    matching: find.byType(PopScope<Object?>),
                  )
                  .first,
            );
            scope.onPopInvokedWithResult!(false, null);
            await settle(tester);
          }
          final stopsBeforeReply = engine.stopCalls;
          engine.quarantined = true;
          reply.completeError(TimeoutException('pause reply overdue'));
          await settle(tester);
          if (!leaving) expect(find.textContaining('播放器响应超时'), findsWidgets);
          final cancelled = account.warmupToken?.isCancelled;
          pending.complete();
          await settle(tester);
          expect(cancelled, isTrue);
          expect(engine.opens, hasLength(1));
          expect(engine.stopCalls, stopsBeforeReply);
          expect(engine.disposeCalls, 0);
          await tester.pumpWidget(const SizedBox.shrink());
          stop.complete();
          await settle(tester);
          // _mount checks a single disposal after asynchronous cleanup.
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets(
      'quarantined stop cannot trigger lookup, play or another open',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
          nativeLock: true,
        );
        final engine = fixture.engine;
        final gate = engine.pendingStop = Completer<void>();
        final plays = engine.playCalls;
        account.episodeRequests.clear();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump();
        engine.quarantined = true;
        gate.completeError(TimeoutException('stop'));
        await settle(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await settle(tester);
        expect(engine.opens, hasLength(1));
        expect(engine.playCalls, plays);
        expect(account.episodeRequests, isEmpty);
        expect(find.textContaining('播放器响应超时'), findsWidgets);
      },
    );

    testWidgets(
      'Windows overview shows the work and nearby episodes without reopening playback',
      (tester) async {
        final summary = '沿着城市的海岸线，他们开始记录一年四季的变化。' * 14;
        final subject = AnimeSubject.fromJson({
          ...playerTestSubject.toJson(),
          'title': '光影日记',
          'source': 'integration',
          'date': '2026-04-12',
          'region': '中国',
          'platform': '网络',
          'ratingScore': 8.6,
          'summary': summary,
          'totalEpisodes': 855,
        });
        final playlist = List.generate(
          855,
          (i) => AnimeEpisode(
            id: -9010 - i,
            subjectId: subject.id,
            number: i + 1,
            title: '海边的清晨',
            airdate: null,
            duration: '180',
            description: '',
          ),
        );
        final current = playlist[841];
        final fixture = await _mount(
          tester,
          subject: subject,
          episodes: playlist,
          initialEpisode: current,
          account: _SidebarAccount(),
          viewport: const Size(865, 565),
        );
        final overview = find.byKey(const ValueKey('windowsPlayerOverview'));
        final selected = find.byKey(
          ValueKey((
            'playerEpisode',
            current.scopedKey(subjectKey: subject.identityKey),
          )),
        );
        expect(overview, findsOneWidget);
        expect(
          find.descendant(of: overview, matching: find.byTooltip('返回')),
          findsNothing,
        );
        expect(find.byTooltip('宽屏'), findsNothing);
        expect(tester.getRect(find.byType(PlayerGestureSurface)).bottom, 565);
        expect(
          tester.getRect(find.byTooltip('返回')).left,
          lessThan(tester.getRect(find.byType(PlayerGestureSurface)).right),
        );
        expect(
          find.descendant(of: overview, matching: find.text('播放线路')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: overview, matching: find.text('弹幕')),
          findsOneWidget,
        );
        for (final label in ['光影日记', '8.6', '2026 · 中国 · 网络', summary]) {
          expect(
            find.descendant(of: overview, matching: find.text(label)),
            findsOneWidget,
          );
        }
        expect(find.textContaining('选集 ('), findsNothing);
        expect(find.textContaining('线路 ('), findsNothing);
        expect(find.text('作品信息'), findsNothing);
        expect(find.text('简介'), findsOneWidget);
        final actions = find.byKey(const ValueKey('windowsWorkActions'));
        expect(actions, findsOneWidget);
        final bottom = tester.getRect(actions);
        expect(bottom.bottom, 565);
        expect(
          bottom.top,
          greaterThanOrEqualTo(tester.getRect(overview).bottom),
        );
        for (final label in ['追番', '收藏', '下载']) {
          expect(
            find
                .descendant(of: actions, matching: find.text(label))
                .hitTestable(),
            findsOneWidget,
          );
        }
        expect(
          find.descendant(of: actions, matching: find.text('截图')),
          findsNothing,
        );
        await tester.tap(
          find.descendant(of: actions, matching: find.text('下载')),
        );
        await settle(tester);
        expect(find.text('批量缓存'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '开始缓存'))
              .onPressed,
          isNull,
        );
        await tester.tapAt(const Offset(6, 6));
        await settle(tester);
        expect(find.byType(BottomSheet), findsNothing);
        await tester.tap(find.text('追番'));
        await settle(tester);
        await tester.tap(find.text('收藏'));
        await settle(tester);
        expect(find.text('已追番'), findsOneWidget);
        expect(find.text('已收藏'), findsOneWidget);
        await tester.tap(find.text('已追番'));
        await settle(tester);
        expect(find.text('追番'), findsOneWidget);
        expect(find.text('已收藏'), findsOneWidget);
        final episodeToggle = find.byKey(
          const ValueKey('windowsToggleEpisodes'),
        );
        final lineToggle = find.byKey(const ValueKey('windowsToggleLines'));
        final grid = find.byKey(const ValueKey('windowsEpisodeGrid'));
        final lines = find.byKey(const ValueKey('windowsLineList'));
        expect(grid, findsNothing);
        expect(lines, findsNothing);
        expect(tester.widget<Semantics>(selected).properties.selected, isTrue);
        expect(tester.widget<Text>(find.text(summary)).maxLines, 3);
        await tester.tap(find.text('展开'));
        await settle(tester);
        expect(tester.widget<Text>(find.text(summary)).maxLines, isNull);
        await tester.ensureVisible(find.text('收起'));
        await tester.tap(find.text('收起'));
        await settle(tester);
        Future<void> toggle(Finder header) async {
          await tester.ensureVisible(header);
          await settle(tester);
          await tester.tap(header);
          await settle(tester);
          expect(overview, findsOneWidget);
          expect(
            find.descendant(of: overview, matching: find.text('光影日记')),
            findsOneWidget,
          );
          expect(find.byTooltip('关闭').hitTestable(), findsOneWidget);
          expect(tester.getRect(actions), bottom);
        }

        await toggle(lineToggle);
        expect(find.descendant(of: overview, matching: lines), findsOneWidget);
        expect(find.byTooltip('管理线路'), findsNothing);
        final details = find.byKey(
          const ValueKey('view-line-url-pause-primary'),
        );
        expect(details, findsOneWidget);
        expect(find.byTooltip('展开线路详情'), findsNothing);
        expect(find.byTooltip('收起线路详情'), findsNothing);
        for (final field in [
          'index',
          'latency',
          'size',
          'resolution',
          'format',
          'url',
        ]) {
          expect(
            find.byKey(ValueKey('line-$field-pause-primary')),
            findsOneWidget,
          );
        }
        expect(find.textContaining('有广告'), findsNothing);
        await toggle(lineToggle);
        expect(lines, findsNothing);
        await toggle(episodeToggle);
        expect(find.descendant(of: overview, matching: grid), findsOneWidget);
        expect(find.descendant(of: grid, matching: selected), findsOneWidget);
        expect(
          tester.getRect(grid).contains(tester.getCenter(selected)),
          isTrue,
        );
        expect(tester.widget<Semantics>(selected).properties.selected, isTrue);
        await toggle(lineToggle);
        expect(grid, findsNothing);
        expect(lines, findsOneWidget);
        expect(tester.widget<Semantics>(selected).properties.selected, isTrue);
        await toggle(lineToggle);
        await toggle(episodeToggle);
        await toggle(episodeToggle);
        expect(grid, findsNothing);
        expect(lines, findsNothing);
        expect(fixture.engine.opens, hasLength(1));
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );

    testWidgets(
      'Windows player has one draggable video title and separate sidebar window buttons',
      (tester) async {
        const channel = MethodChannel('app.anime.anime/window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setMiniWindow') return call.arguments;
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final fixture = await _mount(tester);
        final caption = find.byKey(const ValueKey('windowsPlayerTitleBar'));
        final drag = find.byKey(const ValueKey('windowsDragRegion'));
        final stage = find.byKey(const ValueKey('desktopTheaterLayout'));
        final subtitles = find.byKey(const ValueKey('playerSubtitles'));
        final tools = find.byKey(const ValueKey('windowsPlayerTools'));
        final surface = find.byType(PlayerGestureSurface);
        expect(caption, findsOneWidget);
        expect(tester.getTopLeft(caption), Offset.zero);
        expect(tester.getTopLeft(stage), Offset.zero);
        final video = tester.getRect(surface);
        expect(find.byKey(const ValueKey('windowsWorkActions')), findsNothing);
        expect(video.topLeft, Offset.zero);
        expect(tester.getSize(caption).width, video.width);
        expect(
          tester
              .getRect(find.byKey(const ValueKey('windowsPlayerOverview')))
              .left,
          greaterThanOrEqualTo(video.right),
        );
        expect(
          tester.getRect(find.byTooltip('最小化')).left,
          greaterThanOrEqualTo(tester.getRect(find.text('简介')).right),
        );
        expect(
          tester.getRect(find.byTooltip('关闭')).topRight,
          const Offset(1280, 0),
        );
        expect(subtitles, findsOneWidget);
        expect(find.byTooltip('返回').hitTestable(), findsOneWidget);
        for (final name in ['最小化', '最大化', '关闭']) {
          expect(
            find.descendant(of: caption, matching: find.byTooltip(name)),
            findsNothing,
          );
          expect(find.byTooltip(name).hitTestable(), findsOneWidget);
        }
        expect(
          tester.getRect(drag).right,
          lessThanOrEqualTo(tester.getRect(tools).left),
        );
        for (final name in ['置顶小窗', '字幕', '播放设置', '更多播放操作']) {
          final action = find.byTooltip(name);
          expect(
            find.descendant(of: tools, matching: action).hitTestable(),
            findsOneWidget,
          );
        }
        expect(video.contains(tester.getTopLeft(tools)), isTrue);
        expect(video.contains(tester.getBottomRight(tools)), isTrue);
        expect(tester.getRect(tools).left, greaterThan(video.center.dx));
        expect(video.bottom, 800);
        expect(
          find.byKey(const ValueKey('windowsPlayerOverview')),
          findsOneWidget,
        );
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: video.center);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(video.center + const Offset(4, 4));
        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 200));
        expect(subtitles.hitTestable(), findsNothing);
        expect(find.byTooltip('收起右侧栏').hitTestable(), findsNothing);
        expect(find.byTooltip('返回').hitTestable(), findsNothing);
        expect(find.byTooltip('关闭').hitTestable(), findsOneWidget);
        final grid = find.byKey(const ValueKey('windowsEpisodeGrid'));
        final lines = find.byKey(const ValueKey('windowsLineList'));
        await tester.tap(find.text('播放线路'));
        await settle(tester);
        expect(lines, findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('windowsToggleEpisodes')));
        await settle(tester);
        expect(grid, findsOneWidget);
        expect(lines, findsNothing);
        await mouse.moveTo(video.topCenter + const Offset(0, 8));
        await settle(tester);
        expect(subtitles.hitTestable(), findsOneWidget);
        await tester.tap(find.byTooltip('播放设置'));
        await settle(tester);
        expect(find.text('播放设置'), findsOneWidget);
        expect(find.byTooltip('最小化').hitTestable(), findsOneWidget);
        expect(find.byTooltip('最大化').hitTestable(), findsOneWidget);
        expect(find.byTooltip('关闭').hitTestable(), findsNWidgets(2));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(find.text('播放设置'), findsNothing);
        expect(find.byTooltip('关闭').hitTestable(), findsOneWidget);
        final hide = find.byTooltip('收起右侧栏');
        final show = find.byTooltip('展开右侧栏');
        expect(tester.getCenter(hide).dy, video.center.dy);
        expect(tester.getRect(hide).right, video.right);
        await tester.tap(hide);
        await settle(tester);
        expect(show.hitTestable(), findsOneWidget);
        expect(hide, findsNothing);
        expect(find.byTooltip('最小化'), findsNothing);
        expect(
          find.byKey(const ValueKey('windowsPlayerOverview')),
          findsNothing,
        );
        expect(grid, findsNothing);
        expect(find.byTooltip('返回').hitTestable(), findsOneWidget);
        expect(tester.getRect(surface), const Rect.fromLTWH(0, 0, 1280, 800));
        expect(tester.getRect(caption).topLeft, Offset.zero);
        expect(tester.getRect(tools).bottom, lessThanOrEqualTo(60));
        expect(
          tester
              .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
              .fullscreen,
          isFalse,
        );
        await tester.tap(show);
        await settle(tester);
        expect(tester.getRect(surface), video);
        expect(grid, findsOneWidget);
        expect(find.byTooltip('最小化').hitTestable(), findsOneWidget);
        expect(fixture.engine.opens, hasLength(1));
        await tester.tap(find.byTooltip('置顶小窗'));
        for (final size in [
          const Size(544, 307),
          const Size(414, 332),
          const Size(430, 640),
        ]) {
          tester.view.physicalSize = size;
          await settle(tester);
          expect(find.byTooltip('退出置顶小窗').hitTestable(), findsOneWidget);
          expect(
            tester.getRect(tools).top,
            greaterThanOrEqualTo(tester.getRect(caption).bottom),
          );
          if (size.width > size.height) {
            expect(
              tester.getRect(tools).center.dy,
              greaterThan(tester.getRect(surface).center.dy),
            );
          }
          expect(tester.getSize(drag).width, greaterThan(48));
          if (size.width > size.height) {
            expect(find.byTooltip('全屏').hitTestable(), findsOneWidget);
            expect(
              tester.getSize(find.byType(TextField)).width,
              greaterThan(24),
            );
          }
          expect(
            tester.getTopLeft(find.byType(PlayerGestureSurface)).dy,
            greaterThanOrEqualTo(tester.getSize(caption).height),
          );
        }
        await tester.tap(find.byTooltip('退出置顶小窗'));
        tester.view.physicalSize = const Size(1280, 800);
        await settle(tester);
        expect(stage, findsOneWidget);
        expect(fixture.engine.opens, hasLength(1));
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );

    testWidgets(
      'Windows hides only the video cursor with idle controls and restores it on movement',
      (tester) async {
        const channel = MethodChannel('app.anime.anime/window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setFullscreen') return call.arguments;
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await _mount(tester);
        final video = find.byType(PlayerGestureSurface);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: tester.getCenter(video));
        addTearDown(mouse.removePointer);
        MouseCursor? cursor() =>
            tester.binding.mouseTracker.debugDeviceActiveCursor(1);

        Future<void> idle() async {
          await tester.pump(const Duration(seconds: 4));
          await tester.pump(const Duration(milliseconds: 200));
          expect(find.byTooltip('返回').hitTestable(), findsNothing);
          expect(cursor(), SystemMouseCursors.none);
        }

        Future<void> moveToVideo() async {
          await mouse.moveTo(tester.getCenter(video) + const Offset(6, 2));
          await settle(tester);
          expect(cursor(), isNot(SystemMouseCursors.none));
          expect(find.byTooltip('返回').hitTestable(), findsOneWidget);
        }

        await moveToVideo();
        await idle();
        await mouse.moveTo(tester.getCenter(find.text('简介')));
        await settle(tester);
        expect(cursor(), isNot(SystemMouseCursors.none));
        await moveToVideo();
        final button = tester.getCenter(find.byTooltip('全屏'));
        await mouse.moveTo(button);
        await mouse.down(button);
        await mouse.up();
        // The old button position is now inside the enlarged video. No
        // further pointer movement should be needed to start the idle timer.
        tester.view.physicalSize = const Size(1920, 1080);
        await settle(tester);
        expect(find.byTooltip('退出全屏').hitTestable(), findsOneWidget);
        await idle();
        await moveToVideo();
        await idle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(cursor(), isNot(SystemMouseCursors.none));
        expect(find.byTooltip('全屏').hitTestable(), findsOneWidget);
      },
      skip: !Platform.isWindows,
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );

    testWidgets(
      'Windows switches the same stage with the first resized frame',
      (tester) async {
        const channel = MethodChannel('app.anime.anime/window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final pending = <Completer<bool>>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method != 'setFullscreen') return false;
          final reply = Completer<bool>();
          pending.add(reply);
          return reply.future;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final fixture = await _mount(tester);
        final surface = find.byType(PlayerGestureSurface);
        final element = tester.element(surface);
        final overview = find.byKey(const ValueKey('windowsPlayerOverview'));
        final originalSize = tester.view.physicalSize;
        expect(overview, findsOneWidget);
        await tester.tap(find.byTooltip('全屏'));
        await tester.pump();
        expect(pending, hasLength(1));
        expect(overview, findsOneWidget);
        expect(tester.element(surface), same(element));
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.pump();
        expect(pending, hasLength(1));
        tester.view.physicalSize = const Size(1920, 1080);
        await tester.pump();
        expect(overview, findsNothing);
        expect(tester.element(surface), same(element));
        pending.single.complete(true);
        await settle(tester);
        expect(tester.element(surface), same(element));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(overview, findsNothing);
        tester.view.physicalSize = originalSize;
        await tester.pump();
        expect(overview, findsOneWidget);
        expect(tester.element(surface), same(element));
        pending.last.complete(false);
        await settle(tester);
        // A failed transition after the resize must roll back the layout.
        await tester.tap(find.byTooltip('全屏'));
        tester.view.physicalSize = const Size(1920, 1080);
        await tester.pump();
        expect(overview, findsNothing);
        pending.last.complete(false);
        await settle(tester);
        expect(overview, findsOneWidget);
        // A successful frame-only change may not emit a metrics event.
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.pump();
        expect(pending, hasLength(4));
        expect(overview, findsOneWidget);
        pending.last.complete(true);
        await settle(tester);
        expect(overview, findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        pending.last.complete(false);
        await settle(tester);
        expect(overview, findsOneWidget);
        expect(tester.element(surface), same(element));
        expect(fixture.engine.opens, hasLength(1));
      },
      skip: !Platform.isWindows,
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );

    testWidgets(
      'manual fullscreen exit survives timeline and settings rebuilds',
      (tester) async {
        const channel = MethodChannel('app.anime.anime/window');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final calls = <bool>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setFullscreen') {
            calls.add(call.arguments as bool);
            return calls.last;
          }
          return false;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final fixture = await _mount(
          tester,
          account: _PauseAccount(autoFullscreen: true),
        );
        await settle(tester);
        expect(calls, [true]);
        final caption = find.byKey(const ValueKey('windowsPlayerTitleBar'));
        expect(caption, findsNothing);
        expect(find.byTooltip('收起右侧栏'), findsNothing);
        expect(find.byTooltip('展开右侧栏'), findsNothing);
        expect(find.byTooltip('最小化'), findsNothing);
        expect(find.byTooltip('最大化'), findsNothing);
        expect(find.byTooltip('关闭'), findsNothing);
        expect(find.byKey(const ValueKey('playerSubtitles')), findsOneWidget);
        expect(
          tester
              .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
              .fullscreen,
          isTrue,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        fixture.engine.setBuffering(true);
        await settle(tester);
        expect(calls, [true, false]);
        expect(find.byTooltip('退出全屏'), findsNothing);
        expect(caption, findsOneWidget);
        expect(find.byKey(const ValueKey('playerSubtitles')), findsOneWidget);
      },
      skip: !Platform.isWindows,
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );

    testWidgets('full cache at 15s cannot prove completion at 180s', (
      tester,
    ) async {
      final account = _SequenceAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
      );
      final engine = fixture.engine;
      account.episodeRequests.clear();
      engine.buffered(engine.state.duration);
      await tester.pump();
      engine.finish();
      await settle(tester);
      expect(account.completed, isEmpty);
      expect(
        account.episodeRequests,
        isNot(contains(playerTestSecondEpisode.id)),
      );
    });

    testWidgets('real end advances once despite stale next and late EOF', (
      tester,
    ) async {
      final account = _SequenceAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
      );
      final engine = fixture.engine;
      account.episodeRequests.clear();
      final oldNext = tester
          .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
          .onNextEpisode!;
      engine.progress(engine.state.duration);
      await tester.pump();
      engine.finish();
      await settle(tester);
      expect(account.completed, [playerTestEpisode.id]);
      expect(engine.opens, hasLength(2));
      engine.startFollowingEpisode();
      await tester.pump();
      engine.emitStaleCompletion();
      await oldNext();
      await settle(tester);
      expect(account.completed, [playerTestEpisode.id]);
      expect(engine.opens, hasLength(2));
      expect(account.episodeRequests, isNot(contains(third.id)));
    });

    testWidgets(
      'two taps during stop wait for one stop and open only the last target',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
        );
        final engine = fixture.engine;
        final gate = engine.pendingStop = Completer<void>();
        final stops = engine.stopCalls;
        account.episodeRequests.clear();
        try {
          await tester.tap(find.byTooltip('下一集').hitTestable());
          await tester.pump(const Duration(milliseconds: 140));
          await tester.tap(find.byTooltip('下一集').hitTestable());
          await settle(tester);
          expect(engine.stopCalls, stops + 1);
          expect(engine.opens, hasLength(1));
        } finally {
          gate.complete();
        }
        await settle(tester);
        expect(account.episodeRequests, [third.id]);
        expect(engine.opens, hasLength(2));
        expect(engine.opens.last.uri, account.lineFor(third).url);
      },
    );

    testWidgets(
      'pause while stop is pending cancels autoplay until manual play',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
        );
        final engine = fixture.engine;
        final pause = _pauseCommand(tester);
        final gate = engine.pendingStop = Completer<void>();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump();
        pause();
        await tester.pump();
        gate.complete();
        await settle(tester);
        expect(engine.opens, hasLength(1));
        expect(engine.state.playing, isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await settle(tester);
        expect(engine.opens, hasLength(2));
        expect(
          engine.opens.last.uri,
          account.lineFor(playerTestSecondEpisode).url,
        );
      },
    );

    testWidgets(
      'leaving joins the current stop and suppresses the pending open',
      (tester) async {
        final account = _SequenceAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
        );
        final engine = fixture.engine;
        final gate = engine.pendingStop = Completer<void>();
        final stops = engine.stopCalls;
        account.episodeRequests.clear();
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump();
        await tester.binding.handlePopRoute();
        await settle(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        gate.complete();
        await settle(tester);
        expect(engine.stopCalls, stops + 1);
        expect(engine.opens, hasLength(1));
        // _mount checks one disposal after asynchronous teardown completes.
        expect(account.episodeRequests, isEmpty);
      },
    );

    testWidgets('autoplay waiting for a stop exposes a usable pause action', (
      tester,
    ) async {
      final account = _SequenceAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
      );
      final engine = fixture.engine;
      account.episodeRequests.clear();
      final gate = engine.pendingStop = Completer<void>();
      engine.progress(engine.state.duration);
      await tester.pump();
      engine.finish();
      await settle(tester);
      expect(engine.pendingStop, isNull);
      await tester.tap(find.byTooltip('暂停').hitTestable());
      await tester.pump();
      gate.complete();
      await settle(tester);
      expect(engine.opens, hasLength(1));
      expect(account.episodeRequests, isEmpty);
      expect(engine.state.playing, isFalse);
    });

    testWidgets(
      'reload during a rapid selection delay cannot start a second lookup',
      (tester) async {
        final account = _PauseAccount(online: true);
        final fixture = await _mount(
          tester,
          account: account,
          episodes: episodes,
        );
        account.quickResult = Completer();
        for (final action in ['下一集', '下一集', '上一集', '上一集']) {
          await tester.tap(find.byTooltip(action).hitTestable());
          await tester.pump(const Duration(milliseconds: 75));
        }
        account.episodeRequests.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
        await tester.pump(const Duration(milliseconds: 50));
        expect(account.episodeRequests, isEmpty);
        await settle(tester);
        expect(account.episodeRequests, [playerTestEpisode.id]);
        expect(fixture.engine.opens, hasLength(1));
      },
    );

    testWidgets('pause then play during stop never opens before stop settles', (
      tester,
    ) async {
      final account = _SequenceAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
      );
      final engine = fixture.engine;
      final pause = _pauseCommand(tester);
      final gate = engine.pendingStop = Completer<void>();
      account.episodeRequests.clear();
      await tester.tap(find.byTooltip('下一集').hitTestable());
      await tester.pump();
      pause();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await settle(tester);
      expect(engine.opens, hasLength(1));
      expect(account.episodeRequests, isEmpty);
      gate.complete();
      await settle(tester);
      expect(engine.opens, hasLength(2));
      expect(
        engine.opens.last.uri,
        account.lineFor(playerTestSecondEpisode).url,
      );
      expect(engine.state.playing, isTrue);
    });

    testWidgets('natural EOF consumes sleep even when auto-next is enabled', (
      tester,
    ) async {
      final account = _SequenceAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
      );
      await tester.tap(find.byTooltip('播放设置'));
      await settle(tester);
      tester
          .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
          .sleepTimer!
          .setEndOfEpisode();
      await tester.pump();
      final engine = fixture.engine;
      account.episodeRequests.clear();
      engine.progress(engine.state.duration);
      await tester.pump();
      engine.finish();
      await settle(tester);
      engine.finish();
      await settle(tester);
      expect(account.completed, [playerTestEpisode.id]);
      expect(account.episodeRequests, isEmpty);
      expect(engine.state.playing, isFalse);
      expect(find.byKey(const ValueKey('playerSleepTimerBadge')), findsNothing);
    });

    testWidgets('manual terminal ED consumes sleep before any next episode', (
      tester,
    ) async {
      final account = _PauseAccount(online: true);
      final fixture = await _mount(
        tester,
        account: account,
        episodes: episodes,
        skipPayload:
            '{"found":true,"segments":[{"type":"ed","start":115,"end":178}]}',
      );
      await tester.tap(find.byTooltip('播放设置'));
      await settle(tester);
      tester
          .widget<PlaybackSettingsView>(find.byType(PlaybackSettingsView))
          .sleepTimer!
          .setEndOfEpisode();
      tester
          .widget<PlayerPanelDismissLayer>(find.byType(PlayerPanelDismissLayer))
          .onDismiss();
      await settle(tester);
      final engine = fixture.engine;
      account.episodeRequests.clear();
      engine.progress(const Duration(seconds: 115));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('playerSkipSegmentPill')));
      await settle(tester);
      engine.finish();
      await settle(tester);
      expect(engine.state.playing, isFalse);
      expect(
        account.episodeRequests,
        isNot(contains(playerTestSecondEpisode.id)),
      );
      expect(find.byKey(const ValueKey('playerSleepTimerBadge')), findsNothing);
    });
  });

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
        if (!portrait) {
          final expand = find.byKey(const ValueKey('windowsToggleEpisodes'));
          if (expand.evaluate().isNotEmpty) {
            expect(find.textContaining('预计 2099年1月3日'), findsOneWidget);
            await tester.tap(expand);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
          }
        }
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
        await tester.tap(
          find.byKey(const ValueKey('windowsToggleLines')).evaluate().isEmpty
              ? find.textContaining('线路 (')
              : find.byKey(const ValueKey('windowsToggleLines')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.byKey(const ValueKey('line-name-pause-backup')));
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
    'Windows drawer exposes slider semantics from the first animation frame',
    (tester) async {
      await _mount(tester, viewport: const Size(1264, 752));
      final opacity = find.bySemanticsLabel(RegExp('透明度'));
      expect(opacity, findsNothing);
      await tester.tap(find.byKey(const ValueKey('playerDanmakuSettings')));
      await tester.pump();
      expect(opacity, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      expect(opacity, findsOneWidget);
      tester
          .widget<PlayerPanelDismissLayer>(find.byType(PlayerPanelDismissLayer))
          .onDismiss();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(opacity, findsNothing);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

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
    final controller = tester
        .widget<SupplementalSubtitlePanel>(
          find.byType(SupplementalSubtitlePanel),
        )
        .controller;
    expect(
      controller.episodeKey,
      playerTestEpisode.identityKey(subjectKey: playerTestSubject.identityKey),
    );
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

  for (final change in ['same network', 'another network', 'paused']) {
    testWidgets('anime learning handles early EOF on $change', (tester) async {
      final account = _LearningAccount();
      final history = account.animePlaybackHistory;
      addTearDown(account.networkEvents.close);
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(source: 'bangumi'),
        initialLine: _learningLine,
        playbackNetworkFactory: account.monitor,
      );
      expect(history.networkKind, 'wifi');
      // Enough continuous playback to make a premature end look like a
      // successful close unless the player forwards the actual failure.
      for (var s = 16; s <= 31; s++) {
        fixture.engine.progress(Duration(seconds: s));
        await tester.pump(const Duration(milliseconds: 60));
      }
      if (change == 'another network') {
        account.kind = 'cellular';
        account.networkEvents.add(null);
        await tester.pump();
        expect(history.networkKind, 'cellular');
      } else if (change == 'paused') {
        _pauseCommand(tester)();
        await tester.pump();
      }
      fixture.engine.buffered(const Duration(seconds: 32));
      fixture.engine.finish();
      await tester.pump();
      await tester.pump();
      expect(
        LocalRouteRanker.instance.recentlyInterrupted(_learningLine),
        change == 'same network',
        reason:
            'Short-term penalties must honor the same play and network owner',
      );
      // Two known successes expose the first attempt at the sample threshold.
      for (var i = 0; i < 2; i++) {
        final sample = history.begin(_learningLine, expectedContextVersion: 0)!;
        sample.firstFrame(elapsed: const Duration(milliseconds: 500));
        for (var s = 0; s <= 12; s++) {
          sample.progress(Duration(seconds: s));
        }
        sample.finish();
      }
      final rank = history.rankFor(_learningLine);
      if (change == 'same network') {
        expect(rank?.samples, 3);
        expect(rank?.failures, 1);
      } else {
        expect(rank, isNull);
      }
    });
  }

  for (final cause in ['connection', 'denied', 'expired', 'server']) {
    testWidgets('short anime feedback with learning off respects $cause', (
      tester,
    ) async {
      final account = _LearningAccount();
      addTearDown(account.networkEvents.close);
      await account.animePlaybackHistory.setEnabled(
        false,
        expectedContextVersion: 0,
      );
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(source: 'bangumi'),
        initialLine: _learningLine,
        playbackNetworkFactory: account.monitor,
        reachFirstFrame: false,
      );
      final failure = MediaTransportFailure(
        cause == 'connection'
            ? MediaTransportFailureKind.connection
            : MediaTransportFailureKind.http,
        manifest: false,
        status: switch (cause) {
          'denied' => 403,
          'expired' => 410,
          'server' => 503,
          _ => null,
        },
      );
      fixture.native.onTransportFailure!(failure);
      fixture.native.onTransportFailure!(failure);
      await tester.pump();
      final ranker = LocalRouteRanker.instance;
      expect(ranker.recentlyInterrupted(_learningLine), cause == 'server');
      expect(account.animePlaybackHistory.entryCount, 0);
      if (cause == 'server') {
        account.kind = 'cellular';
        account.networkEvents.add(null);
        await tester.pump();
        expect(ranker.recentlyInterrupted(_learningLine), isFalse);
      }
    });
  }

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

  for (final pending in ['lookup', 'retry']) {
    testWidgets(
      'Android background pause takes priority over a pending $pending',
      (tester) async {
        final lookup = pending == 'lookup';
        final account = _PauseAccount(online: lookup);
        if (lookup) account.quickResult = Completer<List<PlaybackLine>>();
        final fixture = await _mount(
          tester,
          account: account,
          initialLine: lookup ? null : _primary,
          reachFirstFrame: !lookup,
        );
        final engine = fixture.engine;
        if (lookup) {
          expect(account.episodeRequests, isNotEmpty);
        } else {
          engine.fail('interrupted before retry');
          await tester.pump();
          expect(engine.state.playing, isFalse);
        }
        final initialOpens = engine.opens.length;
        final initialPlays = engine.playingEffects;
        final lifecycle = tester.binding.handleAppLifecycleStateChanged;
        try {
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.paused);
          if (lookup) account.quickResult!.complete([_primary]);
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
        } finally {
          lifecycle(AppLifecycleState.hidden);
          lifecycle(AppLifecycleState.inactive);
          lifecycle(AppLifecycleState.resumed);
          await tester.pump();
        }
        await tester.pump(const Duration(seconds: 30));
        expect(engine.opens, hasLength(initialOpens));
        expect(engine.playingEffects, initialPlays);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        expect(engine.opens, hasLength(initialOpens + 1));
        expect(engine.opens.last.uri, Media(_primary.url!).uri);
        expect(engine.state.playing, isTrue);
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  }

  Future<(_Fixture, _SequenceAccount, List<(int, int)>)> mountAndroidSurface(
    WidgetTester tester,
    bool newImage, {
    Future<void>? imageReady,
  }) async {
    const channel = MethodChannel('app.anime.anime/native-video-surface');
    final messenger = tester.binding.defaultBinaryMessenger;
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final surfaces = <(int, int)>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      if (call.method == 'create') {
        surfaces.add((args['open_serial'] as int, args['epoch'] as int));
        return {'texture_id': surfaces.length, 'wid': 500 + surfaces.length};
      }
      if (call.method == 'probe') {
        if (args['epoch'] != surfaces.first.$2 && imageReady != null) {
          await imageReady;
        }
        final seen = newImage || args['epoch'] == surfaces.first.$2;
        return {
          ...args,
          'width': 1280,
          'height': 720,
          'frame_count': seen ? 1 : 0,
          'reason': seen ? 'texture_frame_consumed' : 'awaiting_image',
        };
      }
      return call.method == 'resize' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    lifecycle(AppLifecycleState.resumed);
    final account = _SequenceAccount(online: true);
    final fixture = await _mount(
      tester,
      account: account,
      episodes: const [playerTestEpisode, playerTestSecondEpisode],
      initialLine: account.lineFor(playerTestEpisode),
      nativeLock: true,
      reachFirstFrame: false,
      recoveryClock: tester.binding.clock.now,
      testOutput: (player) => NativeAndroidSurfaceController.forTesting(
        player: player,
        waitForPlayer: () async {},
        setProperty: (_, _) async {},
      ),
    );
    final engine = fixture.engine;
    engine.advanceIfPlaying(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(account.firstFrames, 1);
    return (fixture, account, surfaces);
  }

  for (final mode in [
    'stopped',
    'moving',
    'pause',
    'early',
    'eof',
    'seekFirst',
    'seekLast',
  ]) {
    testWidgets(
      'Android frozen final frame retries once and never invents EOF ($mode)',
      (tester) async {
        final (fixture, account, _) = await mountAndroidSurface(tester, true);
        final engine = fixture.engine;
        final tail = engine.state.duration - const Duration(milliseconds: 61);
        final position = mode == 'early'
            ? tail - const Duration(seconds: 8)
            : tail;
        engine.progress(position);
        engine.buffered(position + const Duration(milliseconds: 18));
        await tester.pump();
        final hold = Completer<void>();
        final seeking = mode == 'seekFirst' || mode == 'seekLast';
        final bar = tester.widget<PlayerBottomBar>(
          find.byType(PlayerBottomBar),
        );
        const chosen = Duration(seconds: 42);
        Future<void>? manual;
        final locked = mode == 'pause' || mode == 'eof' || seeking;
        final blocker = locked
            ? NativePlayer.lock.synchronized(() => hold.future)
            : null;
        try {
          if (mode == 'seekFirst') manual = bar.onSeek(chosen);
          for (var i = 1; i <= 9; i++) {
            if (mode == 'moving') {
              engine.progress(tail + Duration(milliseconds: i));
            }
            await tester.pump(const Duration(seconds: 1));
            if (i < 6) expect(engine.seeks, isEmpty);
          }
          expect(account.latestPosition, lessThan(engine.state.duration));
          expect(engine.opens, hasLength(1));
          if (mode == 'pause') {
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
          }
          if (mode == 'eof') engine.finish();
          if (mode == 'seekLast') manual = bar.onSeek(chosen);
          await tester.pump();
        } finally {
          hold.complete();
          await blocker;
          await tester.pump();
        }
        if (seeking) {
          await manual;
          expect(engine.seeks, [chosen]);
          expect(engine.opens, hasLength(1));
          return;
        }
        if (mode != 'stopped') {
          expect(engine.seeks, isEmpty);
          if (mode == 'pause') expect(engine.state.playing, isFalse);
          if (mode == 'eof') expect(account.completed, hasLength(1));
          return;
        }
        expect(engine.seeks, hasLength(1));
        expect(engine.seeks.single, lessThan(tail));
        expect(
          engine.seeks.single,
          greaterThanOrEqualTo(tail - const Duration(seconds: 3)),
        );
        engine.progress(tail);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(engine.seeks, hasLength(1));
        expect(engine.opens, hasLength(1));
        expect(account.latestPosition, lessThan(engine.state.duration));
        engine.finish();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(account.completed, hasLength(1));
        expect(engine.opens, hasLength(2));
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  }

  for (final mode in ['missing', 'imageFirst', 'eofFirst']) {
    testWidgets(
      'Android resume requires an image on the new surface ($mode)',
      (tester) async {
        final newImage = mode != 'missing';
        final picture = Completer<void>();
        final (fixture, account, surfaces) = await mountAndroidSurface(
          tester,
          newImage,
          imageReady: mode == 'eofFirst' ? picture.future : null,
        );
        final engine = fixture.engine;
        final lifecycle = tester.binding.handleAppLifecycleStateChanged;
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        await tester.pump();
        final paused = !engine.state.playing;
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.resumed);
        await tester.pump();
        expect(paused, isTrue);
        expect(surfaces, hasLength(2));
        expect(surfaces.last.$1, surfaces.first.$1);
        expect(surfaces.last.$2, isNot(surfaces.first.$2));
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
        final saved = account.latestPosition;
        expect(saved, const Duration(seconds: 10));
        engine.advanceIfPlaying(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        engine.progress(engine.state.duration);
        await tester.pump();
        engine.finish();
        await tester.pump();
        if (mode == 'eofFirst') {
          expect(account.latestPosition, saved);
          expect(engine.opens, hasLength(1));
        }
        picture.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(account.completed, hasLength(newImage ? 1 : 0));
        expect(engine.opens, hasLength(newImage ? 2 : 1));
        if (!newImage) {
          expect(account.latestPosition, saved);
          await tester.pump(const Duration(seconds: 7));
          await tester.pump();
          expect(account.latestPosition, saved);
          expect(account.completed, isEmpty);
          expect(engine.opens, hasLength(1));
          expect(engine.state.playing, isFalse);
        }
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  }

  testWidgets(
    'Android pauses a pending startup without switching routes on return',
    (tester) async {
      var decoded = false;
      final fixture = await _mount(
        tester,
        reachFirstFrame: false,
        readDecodedFrame: () async => decoded,
      );
      final engine = fixture.engine;
      final widget = tester.widget<Video>(find.byType(Video));
      expect(widget.wakelock, isFalse);
      expect(widget.pauseUponEnteringBackgroundMode, isFalse);
      expect(engine.state.playing, isTrue);
      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      try {
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.paused);
        await tester.pump(const Duration(seconds: 30));
      } finally {
        lifecycle(AppLifecycleState.hidden);
        lifecycle(AppLifecycleState.inactive);
        lifecycle(AppLifecycleState.resumed);
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 30));
      expect(engine.state.playing, isFalse);
      expect(engine.opens, hasLength(1));
      expect(fixture.account.firstFrames, 0);
      expect(find.textContaining('当前线路无法播放'), findsNothing);

      decoded = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      engine.progress(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 500));
      expect(engine.state.playing, isTrue);
      expect(
        engine.opens.every((e) => e.uri == engine.opens.first.uri),
        isTrue,
      );
      expect(fixture.account.firstFrames, 1);
    },
    variant: const TargetPlatformVariant({TargetPlatform.android}),
  );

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
      await tester.tap(find.byKey(const ValueKey('playerLineControl')));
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

  testWidgets('wrong episode cannot auto-open a replacement when disabled', (
    tester,
  ) async {
    final wrong = _backup.withEvidence(catalogRuntime: '00:20:26');
    final account = _PauseAccount(
      online: true,
      quick: [wrong, _primary],
      autoSwitch: false,
    );
    final fixture = await _mount(
      tester,
      subject: playerTestSubject.copyWith(source: 'bangumi'),
      account: account,
      initialLine: wrong,
      reachFirstFrame: false,
    );
    fixture.engine.setDuration(const Duration(seconds: 6739));
    fixture.engine.progress(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(fixture.engine.opens, hasLength(1));
    expect(account.firstFrames, 0);
    expect(fixture.engine.state.playing, isFalse);
  });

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
        await tester.tap(find.byKey(const ValueKey('playerLineControl')));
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

  testWidgets(
    'Windows texture loss stops audio and rejects late progress and EOF',
    (tester) async {
      final fixture = await _mount(tester);
      final texture = fixture.native.surfaceController.id;
      texture.value = 19;
      await tester.pump();
      expect(fixture.engine.state.playing, isTrue);
      final saved = fixture.account.latestPosition;
      texture.value = 0;
      fixture.engine.progress(fixture.engine.state.duration);
      fixture.engine.finish();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(fixture.engine.state.playing, isFalse);
      expect(fixture.account.latestPosition, saved);
      expect(fixture.engine.opens, hasLength(1));
      expect(find.byType(Video), findsNothing);
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture initialization failure prevents media dispatch',
    (tester) async {
      final fixture = await _mount(
        tester,
        reachFirstFrame: false,
        initialTexture: 0,
      );
      await tester.pump(const Duration(seconds: 1));
      expect(fixture.engine.opens, isEmpty);
      expect(fixture.account.firstFrames, 0);
      expect(fixture.account.latestPosition, Duration.zero);
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture loss cancels a pending line verification',
    (tester) async {
      final account = _PauseAccount(online: true, quick: [_unverifiedBackup]);
      final fixture = await _mount(tester, account: account);
      account.verification = Completer<PlaybackLine>();
      fixture.engine.fail('verify backup before opening it');
      await tester.pump();
      expect(account.blockedVerifications, 1);
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      final stopped = !fixture.engine.state.playing;
      final cancelled = account.lastVerificationToken!.isCancelled;
      account.verification!.complete(_backup);
      await tester.pump(const Duration(seconds: 1));
      expect(cancelled, isTrue);
      expect(stopped, isTrue, reason: 'old audio must stop before the reply');
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
      expect(fixture.engine.opens, hasLength(1));
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture failure during a generation gap stops old audio',
    (tester) async {
      final fixture = await _mount(tester);
      fixture.native.events.invalidate();
      expect(fixture.engine.state.playing, isTrue);
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      expect(fixture.engine.state.playing, isFalse);
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture failure revokes a paused frame after a line error',
    (tester) async {
      final fixture = await _mount(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      fixture.engine.fail('late error while paused');
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(Video), findsOneWidget);
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      expect(find.byType(Video), findsNothing);
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture failure blocks commands and retires a rejected stop',
    (tester) async {
      final fixture = await _mount(
        tester,
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
      );
      final engine = fixture.engine;
      final plays = engine.playCalls;
      final seeks = engine.seeks.length;
      final before = engine.stopCalls;
      final gate = engine.pendingStop = Completer<void>();
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      expect(engine.stopCalls, before + 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      final next = find.byTooltip('下一集').hitTestable();
      if (next.evaluate().isNotEmpty) await tester.tap(next.first);
      await tester.pump();
      gate.completeError(StateError('native stop rejected'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(engine.state.playing, isFalse);
      expect(engine.opens, hasLength(1));
      expect(engine.playCalls, plays);
      expect(engine.seeks, hasLength(seeks));
      expect(engine.stopCalls, before + 1);
      expect(fixture.native.isDisposed, isTrue);
      // Subscription.cancel() may return Dart's shared completed future from
      // the real zone. Let its callbacks run, then drain the widget queue.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(engine.disposeCalls, 1);
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets('screenshot from old episode cannot surface on the next', (
    tester,
  ) async {
    final fixture = await _mount(
      tester,
      account: _SequenceAccount(online: true),
      episodes: const [playerTestEpisode, playerTestSecondEpisode],
    );
    final pending = fixture.engine.pendingCapture = Completer<Uint8List?>();
    final menu = tester.widget<PopupMenuButton<String>>(
      find.byWidgetPredicate(
        (w) => w is PopupMenuButton<String> && w.tooltip == '更多播放操作',
      ),
    );
    menu.onSelected!('screenshot');
    await tester.pump();
    expect(fixture.engine.captureCalls, 1);
    await tester.tap(find.byTooltip('下一集').hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(fixture.engine.opens, hasLength(2));
    pending.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('这个视频暂时不能截图'), findsNothing);
    menu.onSelected!('screenshot');
    await tester.pump();
    expect(fixture.engine.captureCalls, 1);
  });

  testWidgets(
    'screenshot menu cannot touch the retired engine after output failure',
    (tester) async {
      final fixture = await _mount(tester);
      final menu = tester.widget<PopupMenuButton<String>>(
        find.byWidgetPredicate(
          (w) => w is PopupMenuButton<String> && w.tooltip == '更多播放操作',
        ),
      );
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      expect(find.textContaining('视频画面暂时无法显示'), findsWidgets);
      menu.onSelected!('screenshot');
      await tester.pump();
      expect(fixture.engine.captureCalls, 0);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'Windows texture failure and rejected stop during exit release exactly once',
    (tester) async {
      final fixture = await _mount(tester);
      final gate = fixture.engine.pendingStop = Completer<void>();
      fixture.native.surfaceController.id.value = 0;
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      gate.completeError(StateError('late native stop rejected'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(fixture.engine.disposeCalls, 1);
      expect(fixture.engine.opens, hasLength(1));
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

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
    await tester.tap(find.byKey(const ValueKey('playerLineControl')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('pause-backup')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(fixture.engine.opens, hasLength(2));
    expect(fixture.engine.opens.last.uri, _backup.url);
    expect(fixture.engine.state.playing, isTrue);
  });

  group('Anime manual switch', () {
    PlaybackLine route(
      String name, {
      bool pending = false,
      bool serverOnly = false,
    }) => PlaybackLine(
      id: 'manual-$name',
      episodeId: playerTestEpisode.id,
      providerId: 'integration:anime',
      providerName: '源$name',
      sourceName: '源$name',
      title: '本地测试',
      quality: '1080P',
      format: 'mp4',
      url: 'http://127.0.0.1:1/manual-$name.mp4',
      available: !pending,
      clientVerified: !pending && !serverOnly,
      serverVerified: serverOnly,
      requiresClientProbe: pending,
      animeMirror: true,
      animeEpisodeMirror: true,
    );

    final a = route('A');
    final pendingB = route('B', pending: true);
    final b = pendingB.withEvidence(outcome: ClientProbeOutcome.passed);
    final c = route('C');

    Future<_Fixture> start(
      WidgetTester tester, {
      bool autoSwitch = true,
      PlaybackLine? candidate,
    }) async {
      final account = _LearningAccount(quick: [a], autoSwitch: autoSwitch);
      addTearDown(account.networkEvents.close);
      final fixture = await _mount(
        tester,
        account: account,
        subject: playerTestSubject.copyWith(source: 'bangumi'),
        episodes: const [playerTestEpisode, playerTestSecondEpisode],
        initialLine: a,
        playbackNetworkFactory: account.monitor,
        recoveryClock: tester.binding.clock.now,
      );
      // The ongoing scan owns B's background check. A user tap starts the
      // separate open verification without retiring A's media generation.
      expect(account.expanded.hasListener, isTrue);
      account.expanded.add(
        PlaybackLineLookupUpdate(
          lines: [a, candidate ?? pendingB, c],
          completedRules: 1,
          totalRules: 3,
          phase: PlaybackLineLookupPhase.discovery,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      return fixture;
    }

    Future<void> tapRoute(WidgetTester tester, PlaybackLine target) async {
      final tile = find.byKey(ValueKey('route-tap-${target.id}'));
      if (tile.hitTestable().evaluate().isEmpty) {
        tester
            .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
            .onLinePanel();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }
      await tester.ensureVisible(tile.first);
      await tester.pump();
      await tester.tap(tile.hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    Future<Completer<PlaybackLine>> checkB(
      WidgetTester tester,
      _Fixture fixture,
    ) async {
      final gate = Completer<PlaybackLine>();
      var checks = 0;
      fixture.account.onCheck = (line) {
        if (line.id != b.id) return Future.value(line);
        checks++;
        return gate.future;
      };
      await tapRoute(tester, pendingB);
      expect(checks, 1);
      expect(fixture.engine.opens.single.uri, a.url);
      return gate;
    }

    Future<void> advanceAfterOpen(
      WidgetTester tester,
      _Fixture fixture,
      Duration at,
      String expected,
    ) async {
      final engine = fixture.engine;
      expect(engine.state.playlist.medias.single.start, at);
      // A decoder start echo, even with a valid picture, is not a switch.
      engine.progress(at);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(find.text(expected), findsNothing);
      for (var i = 1; i <= 7; i++) {
        engine.advanceIfPlaying(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        if (i <= 3) expect(find.text(expected), findsNothing);
      }
      expect(
        engine.state.position,
        greaterThan(at + const Duration(seconds: 3)),
      );
      expect(find.text(expected), findsOneWidget);
    }

    for (final verified in [true, false]) {
      testWidgets(
        'a server-only mirror keeps A running until local evidence (verified=$verified)',
        (tester) async {
          final server = route('B', serverOnly: true);
          final fixture = await start(tester, candidate: server);
          final result = Completer<PlaybackLine>();
          var calls = 0;
          fixture.account.onCheck = (line) {
            if (line.id != server.id) return Future.value(line);
            calls++;
            return result.future;
          };
          final engine = fixture.engine;
          final stops = engine.stopCalls;
          await tapRoute(tester, server);
          expect(calls, 1);
          engine.advanceIfPlaying(const Duration(seconds: 2));
          await tester.pump(const Duration(seconds: 2));
          expect(engine.opens.single.uri, a.url);
          expect(engine.stopCalls, stops);
          expect(engine.state.position, const Duration(seconds: 17));
          result.complete(
            verified
                ? server.withEvidence(outcome: ClientProbeOutcome.passed)
                : server,
          );
          await tester.pump();
          await tester.pump();
          if (verified) {
            expect(engine.opens.last.uri, server.url);
            await advanceAfterOpen(
              tester,
              fixture,
              const Duration(seconds: 17),
              '已切换至 源B',
            );
          } else {
            expect(engine.opens.single.uri, a.url);
            expect(engine.state.playing, isTrue);
            // Drain the validation notice's exit animation. The result
            // must be visible in the next snackbar while A keeps playing.
            for (var i = 0; i < 5; i++) {
              await tester.pump(const Duration(milliseconds: 150));
            }
            expect(find.text('正在验证 源B'), findsNothing);
            expect(find.text('源B 未通过验证，已保留源A'), findsOneWidget);
          }
        },
      );
    }

    for (final passed in [true, false]) {
      testWidgets(
        'A keeps advancing through a slow check of B (passed=$passed)',
        (tester) async {
          final fixture = await start(tester);
          final engine = fixture.engine;
          final stops = engine.stopCalls;
          final gate = await checkB(tester, fixture);
          for (var i = 0; i < 5; i++) {
            engine.advanceIfPlaying(const Duration(seconds: 1));
            await tester.pump(const Duration(seconds: 1));
          }
          const at = Duration(seconds: 20);
          expect(engine.state.position, at);
          expect(engine.stopCalls, stops);
          gate.complete(
            passed
                ? b
                : pendingB.withEvidence(outcome: ClientProbeOutcome.rejected),
          );
          await tester.pump();
          await tester.pump();
          if (passed) {
            expect(engine.opens.map((open) => open.uri), [a.url, b.url]);
            await advanceAfterOpen(tester, fixture, at, '已切换至 源B');
          } else {
            expect(engine.stopCalls, stops);
            expect(engine.opens.single.uri, a.url);
            engine.advanceIfPlaying(const Duration(seconds: 1));
            await tester.pump();
            expect(engine.state.position, const Duration(seconds: 21));
            expect(find.text('已切换至 源B'), findsNothing);
          }
        },
      );
    }

    for (final action in ['pause', 'next episode', 'choose C']) {
      testWidgets('a late success for B cannot override $action', (
        tester,
      ) async {
        final fixture = await start(tester);
        final engine = fixture.engine;
        final gate = await checkB(tester, fixture);
        switch (action) {
          case 'pause':
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
          case 'next episode':
            await tester
                .widget<PlayerBottomBar>(find.byType(PlayerBottomBar))
                .onNextEpisode!();
          case 'choose C':
            await tapRoute(tester, c);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        gate.complete(b);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(engine.opens.map((open) => open.uri), [
          a.url,
          if (action == 'choose C') c.url,
        ]);
        if (action == 'pause') expect(engine.state.playing, isFalse);
        if (action == 'next episode') {
          expect(
            fixture.account.episodeRequests.last,
            playerTestSecondEpisode.id,
          );
        }
      });
    }

    testWidgets(
      'B reporting a shorter cut before decode cannot redirect A to C',
      (tester) async {
        const original = Duration(seconds: 1560);
        const shorter = Duration(seconds: 1500);
        const at = Duration(seconds: 600);
        final playing = a.withEvidence(vodSeconds: 1560);
        final selected = b.withEvidence(vodSeconds: 1560);
        final otherCut = c.withEvidence(vodSeconds: 1500);
        final account = _LearningAccount(quick: [playing], autoSwitch: true);
        addTearDown(account.networkEvents.close);
        final fixture = await _mount(
          tester,
          account: account,
          subject: playerTestSubject.copyWith(source: 'bangumi'),
          initialLine: playing,
          reachFirstFrame: false,
          playbackNetworkFactory: account.monitor,
          recoveryClock: tester.binding.clock.now,
        );
        final engine = fixture.engine;
        engine.setDuration(original);
        engine.progress(at);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(fixture.native.hasDecodedFrame, isTrue);
        account.expanded.add(
          PlaybackLineLookupUpdate(
            lines: [otherCut, selected, playing],
            completedRules: 3,
            totalRules: 3,
            phase: PlaybackLineLookupPhase.complete,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // B looked like A in discovery. Its demuxer reports C's duration
        // but never produces a frame, so A still owns the recovery timeline.
        engine.afterNextOpen = () => engine.setDuration(shorter);
        await tapRoute(tester, selected);
        await tester.pump(const Duration(milliseconds: 800));
        expect(engine.opens.last.uri, selected.url);
        expect(engine.state.duration, shorter);
        expect(engine.state.playlist.medias.single.start, at);
        expect(fixture.native.hasDecodedFrame, isFalse);
        engine.afterNextOpen = () => engine.setDuration(original);
        engine.fail('decoder failed before first frame');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pump();
        expect(engine.opens.map((open) => open.uri), [
          playing.url,
          selected.url,
          playing.url,
        ]);
        await advanceAfterOpen(tester, fixture, at, '源B 未能续播，已回到源A');
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );

    for (final mode in ['return to A', 'A withdrawn', 'disabled']) {
      testWidgets('B fails before decode ($mode)', (tester) async {
        final fixture = await start(tester, autoSwitch: mode != 'disabled');
        final engine = fixture.engine;
        final gate = await checkB(tester, fixture);
        final opening = engine.delayNextOpen();
        engine.failNextOpen = true;
        try {
          gate.complete(b);
          await tester.pump();
          await tester.pump();
          expect(engine.opens.last.uri, b.url);
          // Supply the final inventory while the requested decoder is still
          // opening. Discovery may retire A but cannot interrupt B itself.
          fixture.account.expanded.add(
            PlaybackLineLookupUpdate(
              lines: [c, b, if (mode != 'A withdrawn') a],
              withdrawn: [if (mode == 'A withdrawn') a],
              completedRules: 3,
              totalRules: 3,
              phase: PlaybackLineLookupPhase.complete,
            ),
          );
          await tester.pump();
          expect(engine.opens.map((open) => open.uri), [a.url, b.url]);
        } finally {
          opening.complete();
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pump();
        expect(find.text('已切换至 源B'), findsNothing);
        if (mode == 'disabled') {
          expect(engine.opens.map((open) => open.uri), [a.url, b.url]);
          expect(engine.state.playing, isFalse);
          return;
        }
        final returning = mode == 'return to A';
        expect(engine.opens.map((open) => open.uri), [
          a.url,
          b.url,
          returning ? a.url : c.url,
        ]);
        await advanceAfterOpen(
          tester,
          fixture,
          const Duration(seconds: 15),
          returning ? '源B 未能续播，已回到源A' : '源B 未能续播，已改用源C',
        );
        expect(find.text('已切换至 源B'), findsNothing);
      });
    }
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
      await tester.tap(find.byKey(const ValueKey('playerLineControl')));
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
            await tester.tap(find.byKey(const ValueKey('playerLineControl')));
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
          await tester.tap(find.byKey(const ValueKey('playerLineControl')));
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
  for (final mode in ['healthy', 'disabled', 'buffering', 'different cut']) {
    testWidgets('after startup qualify one fast episode backup: $mode', (
      tester,
    ) async {
      const current = PlaybackLine(
        id: 'reserve-playing',
        episodeId: -9002,
        providerId: 'integration:playing',
        providerName: 'Playing',
        title: 'Playing',
        quality: '1080P',
        format: 'mp4',
        url: 'http://127.0.0.1:1/playing.mp4',
        available: true,
        animeMirror: true,
        animeEpisodeMirror: true,
        clientVerified: true,
        serverVerified: true,
        vodSeconds: 1440,
      );
      final fast = PlaybackLine(
        id: 'reserve-fast',
        episodeId: -9002,
        providerId: 'integration:fast',
        providerName: 'Fast',
        title: 'Fast',
        quality: '1080P',
        format: 'mp4',
        url: 'https://static.yximgs.com/fixture.mp4',
        available: true,
        animeMirror: true,
        animeEpisodeMirror: true,
        serverVerified: true,
        startupProfile: PlaybackStartupProfile.mp4FastStart,
        latency: const Duration(milliseconds: 133),
        vodSeconds: mode == 'different cut' ? 1470 : 1440,
        sizeBytes: 222000000,
      );
      final checks = <String>[];
      final account =
          _PauseAccount(
              online: true,
              autoSwitch: mode != 'disabled',
              quick: [current, _backup, fast],
            )
            ..onCheck = (line) async {
              checks.add(line.id);
              return line.withEvidence(outcome: ClientProbeOutcome.passed);
            };
      final fixture = await _mount(
        tester,
        initialLine: current,
        account: account,
      );
      final engine = fixture.engine;
      expect(checks, isEmpty);
      engine.setDuration(const Duration(minutes: 24));
      engine.setBuffering(mode == 'buffering');
      engine.buffered(const Duration(minutes: 2));
      await tester.pump();
      for (var i = 0; i < 14; i++) {
        engine.progress(Duration(seconds: 16 + i));
        await tester.pump(const Duration(seconds: 1));
      }
      expect(checks, mode == 'healthy' ? [fast.id] : isEmpty);
      expect(engine.opens, hasLength(1));
    });
  }

  for (final mode in [
    'interrupted',
    'delayed',
    'disabled',
    'paused',
    'recovered',
  ]) {
    testWidgets('anime failed seek cannot complete the episode: $mode', (
      tester,
    ) async {
      const mirror = PlaybackLine(
        id: 'mirror-seek',
        episodeId: -9002,
        providerId: 'integration:mirror',
        providerName: 'Mirror',
        title: 'Mirror',
        quality: '1080P',
        format: 'mp4',
        url: 'http://127.0.0.1:1/mirror.mp4',
        available: true,
        animeMirror: true,
        animeEpisodeMirror: true,
        serverVerified: true,
        clientVerified: true,
      );
      final fixture = await _mount(
        tester,
        initialLine: mirror,
        recoveryClock: tester.binding.clock.now,
        account: _PauseAccount(
          online: true,
          autoSwitch: mode != 'disabled',
          quick: [mirror, _backup],
        ),
      );
      final engine = fixture.engine;
      const duration = Duration(minutes: 24);
      engine.setDuration(duration);
      engine.progress(const Duration(minutes: 10));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      final target = engine.seeks.last;
      expect(target, greaterThan(const Duration(minutes: 10)));
      if (mode == 'paused') {
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();
      }
      const failure = MediaTransportFailure(
        MediaTransportFailureKind.http,
        manifest: false,
        status: 503,
      );
      if (mode == 'delayed') {
        engine.progress(target);
        await tester.pump();
        await tester.pump(const Duration(seconds: 21));
      }
      fixture.native.onTransportFailure!(failure);
      fixture.native.onTransportFailure!(failure);
      if (mode == 'recovered') {
        engine.progress(target + const Duration(seconds: 1));
        await tester.pump();
      }
      // mpv can jump straight from its seek echo to the nominal end on 503.
      engine.progress(duration);
      await tester.pump();
      engine.finish();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      if (mode == 'interrupted' || mode == 'delayed') {
        expect(engine.opens, hasLength(2));
        expect(engine.opens.last.uri, _backup.url);
        expect(engine.state.playlist.medias.single.start, target);
      } else {
        expect(engine.opens, hasLength(1));
      }
      if (mode != 'recovered') {
        expect(fixture.account.latestPosition, lessThan(duration));
      }
    });
  }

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
  for (final mode in [
    'verified',
    'paused',
    'grew',
    'no auto switch',
    'ordinary mp4',
    'hls',
    'network changed',
    'connection error during final check',
    'no backup',
  ]) {
    testWidgets(
      'anime frozen packets: $mode',
      (tester) async {
        final primary = PlaybackLine(
          id: 'anime-mirror-a',
          episodeId: playerTestEpisode.id,
          providerId: 'integration:a',
          providerName: '源A',
          title: '本地测试',
          quality: '1080P',
          format: mode == 'hls' ? 'hls' : 'mp4',
          url: 'http://127.0.0.1:1/main.mp4',
          available: true,
          clientVerified: true,
          animeMirror: mode != 'ordinary mp4',
          animeEpisodeMirror: mode != 'ordinary mp4',
        );
        final account = _LearningAccount(
          quick: [primary, if (mode != 'no backup') _learningLine],
          autoSwitch: mode != 'no auto switch',
        );
        addTearDown(account.networkEvents.close);
        final fixture = await _mount(
          tester,
          account: account,
          subject: playerTestSubject.copyWith(source: 'bangumi'),
          initialLine: primary,
          playbackNetworkFactory: account.monitor,
          nativeLock: true,
          recoveryClock: tester.binding.clock.now,
        );
        final engine = fixture.engine;
        expect(engine.opens.single.uri, primary.url);
        final ranker = LocalRouteRanker.instance;
        ranker.recordAnimeRun(primary, stalled: false);
        var lostConnection = false;
        const pos = Duration(milliseconds: 4250);
        engine.progress(pos);
        engine.buffered(const Duration(milliseconds: 4736));
        await tester.pump(const Duration(seconds: 8, milliseconds: 275));
        engine.cacheState =
            '{"underrun":true,"idle":false,"eof":false,"eof-cached":false,'
            '"fw-bytes":2176,"cache-duration":0.09288,"total-bytes":947584,'
            '"cache-end":4.736871,"reader-pts":4.643991}';
        engine.setBuffering(true);
        await tester.pump();
        for (var tick = 1; tick <= 8; tick++) {
          if (mode == 'grew') {
            engine.buffered(Duration(milliseconds: 4736 + tick));
          }
          if (tick == 4 && mode == 'paused') {
            _pauseCommand(tester)();
            await tester.pump();
          }
          if (tick == 4 && mode == 'network changed') {
            account.kind = 'cellular';
            account.networkEvents.add(null);
            await tester.pump();
          }
          if (tick == 5 && mode == 'connection error during final check') {
            // Let the off-phase watchdog finish before the exact deadline.
            await tester.pump(const Duration(milliseconds: 900));
            engine.duringCacheRead = () {
              engine.duringCacheRead = null;
              lostConnection = true;
              fixture.native.onTransportFailure!(
                const MediaTransportFailure(
                  MediaTransportFailureKind.connection,
                  manifest: false,
                ),
              );
            };
          }
          await tester.pump(const Duration(seconds: 1));
          if (tick < 5) expect(engine.opens, hasLength(1));
          if (engine.opens.length > 1) break;
        }
        if (mode == 'verified') {
          expect(engine.opens, hasLength(2));
          expect(engine.opens.last.uri, _learningLine.url);
          expect(engine.state.playlist.medias.single.start, pos);
          expect(ranker.recentlyInterrupted(primary), isTrue);
          expect(ranker.recentlyInterrupted(_learningLine), isFalse);
        } else {
          expect(engine.opens, hasLength(1));
          if (mode == 'connection error during final check') {
            expect(lostConnection, isTrue);
          }
          if (lostConnection || mode == 'paused' || mode == 'network changed') {
            expect(ranker.recentlyInterrupted(primary), isFalse);
          }
        }
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }

  group('Anime slow reserve', () {
    PlaybackLine mirror(String name, {double? seconds, bool verified = true}) =>
        PlaybackLine(
          id: 'slow-$name',
          episodeId: playerTestEpisode.id,
          providerId: 'integration:$name',
          providerName: '源$name',
          title: '本地测试',
          quality: '1080P',
          format: 'mp4',
          url: 'http://127.0.0.1:1/slow-$name.mp4',
          available: true,
          clientVerified: verified,
          serverVerified: true,
          animeMirror: true,
          animeEpisodeMirror: true,
          vodSeconds: seconds,
        );

    for (final (mode, earliest) in const [
      ('frozen at first frame', 8),
      ('frozen after grace', 5),
      ('trickle at first frame', 10),
      ('trickle without buffering flag', 10),
      ('frozen with unknown duration', null),
      ('trickle with mismatched duration', null),
      ('server verification only', null),
      ('buffering without native starvation', null),
      ('buffer burst', null),
      ('pause', null),
      ('seek', null),
      ('network changed', null),
      ('auto switch off', null),
    ]) {
      testWidgets(
        mode,
        (tester) async {
          final frozen = mode.startsWith('frozen');
          final early = frozen || mode == 'trickle at first frame';
          final position = Duration(milliseconds: early ? 125 : 4250);
          final primary = mirror('A');
          // The engine reports 180 seconds. Two seconds of drift are safe,
          // but even three must not displace a potentially recovering open.
          final backup = mirror(
            'B',
            seconds: switch (mode) {
              'frozen with unknown duration' => null,
              'trickle with mismatched duration' => 183,
              _ => 182,
            },
            verified: mode != 'server verification only',
          );
          final account = _LearningAccount(
            quick: [primary, backup],
            autoSwitch: mode != 'auto switch off',
          );
          addTearDown(account.networkEvents.close);
          final fixture = await _mount(
            tester,
            account: account,
            subject: playerTestSubject.copyWith(source: 'bangumi'),
            initialLine: primary,
            playbackNetworkFactory: account.monitor,
            nativeLock: true,
            reachFirstFrame: false,
            recoveryClock: tester.binding.clock.now,
          );
          final engine = fixture.engine;
          expect(engine.opens.single.uri, primary.url);
          engine.progress(position);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump();
          expect(account.firstFrames, 1);
          if (mode == 'frozen after grace') {
            await tester.pump(const Duration(seconds: 8, milliseconds: 275));
          }

          void publish(int tick) {
            final burst = mode == 'buffer burst' && tick >= 8 ? 400 : 0;
            final ahead = frozen ? 100 : 1000 + tick * 25 + burst;
            final end = engine.state.position + Duration(milliseconds: ahead);
            final bytes = frozen ? 0 : tick * 256;
            engine.cacheState =
                '{"underrun":${mode != 'buffering without native starvation'},'
                '"idle":false,"eof":false,"eof-cached":false,'
                '"fw-bytes":${2176 + bytes},"total-bytes":${947584 + bytes},'
                '"cache-duration":${ahead / 1000},'
                '"cache-end":${end.inMilliseconds / 1000},'
                '"reader-pts":${engine.state.position.inMilliseconds / 1000}}';
            engine.buffered(end);
          }

          publish(0);
          await tester.pump();
          if (mode != 'trickle without buffering flag') {
            engine.setBuffering(true);
            await tester.pump();
          }
          final pause = mode == 'pause' ? _pauseCommand(tester) : null;
          // The one-second watchdog can be out of phase with the first
          // sample. Check both sides of the deadline, including its grace.
          final limit = earliest == null ? 13 : earliest + 1;
          for (var tick = 1; tick <= limit; tick++) {
            if (tick == 8 && pause != null) {
              pause();
              await tester.pump();
              expect(engine.state.playing, isFalse);
            }
            if (tick == 8 && mode == 'seek') {
              await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
              await tester.pump();
              expect(engine.seeks, isNotEmpty);
            }
            if (tick == 8 && mode == 'network changed') {
              account.kind = 'cellular';
              account.networkEvents.add(null);
              await tester.pump();
            }
            if (!frozen) {
              publish(tick);
              await tester.pump();
            }
            await tester.pump(const Duration(seconds: 1));
            if (earliest == null || tick < earliest) {
              expect(engine.opens, hasLength(1), reason: 'tick $tick');
            }
            if (engine.opens.length > 1) break;
          }
          if (earliest != null) {
            expect(engine.opens, hasLength(2));
            expect(engine.opens.last.uri, backup.url);
            expect(
              engine.state.playlist.medias.single.start,
              early ? null : position,
            );
            expect(engine.state.playing, isTrue);
          } else {
            expect(engine.state.playlist.medias.single.uri, primary.url);
          }
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.windows,
          TargetPlatform.android,
        }),
      );
    }
  });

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
    // Manually select backup from the desktop sidebar.
    await tester.tap(
      find.byKey(const ValueKey('windowsToggleLines')).evaluate().isEmpty
          ? find.textContaining('线路 (')
          : find.byKey(const ValueKey('windowsToggleLines')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('line-name-pause-backup')));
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
  PlaybackNetworkMonitor Function()? playbackNetworkFactory,
  AnimeSubject? subject,
  BangumiMetadataRepository? bangumi,
  String skipPayload = '{"found":false}',
  bool nativeLock = false,
  DateTime Function()? recoveryClock,
  bool reachFirstFrame = true,
  int? initialTexture,
  VideoController Function(Player)? testOutput,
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
  final surface =
      testOutput?.call(player) ??
      (_HeadlessSurface(player)..id.value = initialTexture);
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
          playbackNetworkFactory: playbackNetworkFactory,
          recoveryClock: recoveryClock,
          nativeVideoControllerFactory: (readSerial) =>
              native = owned.NativeVideoController.forTesting(
                player: player,
                surfaceController: surface,
                readOpenSerial: readSerial,
                readDecodedFrame:
                    readDecodedFrame ??
                    (testOutput == null ? () async => true : null),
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
      initialLine != null &&
              activeAccount.verification == null &&
              initialTexture != 0
          ? 1
          : 0,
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
  Completer<void>? pendingPause;
  String cacheState = '';
  void Function()? duringCacheRead;
  final opens = <({String uri, bool play})>[];
  bool failNextOpen = false;
  int playCalls = 0;
  int pauseCalls = 0;
  bool quarantined = false;
  bool rejectPause = false;
  bool rejectDispose = false;
  int stopCalls = 0;
  int disposeCalls = 0;

  int captureCalls = 0;
  Completer<Uint8List?>? pendingCapture;
  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    captureCalls++;
    return pendingCapture?.future;
  }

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

  // Delayed notification from the previous media; the current snapshot
  // still says it is playing.
  void emitStaleCompletion() => completedController.add(true);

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
      if (pendingPause case final gate?) await gate.future;
      if (quarantined) throw TimeoutException('pause reply overdue');
      if (rejectPause) throw StateError('pause failed');
      state = state.copyWith(playing: false);
      playingController.add(false);
    });
  }

  @override
  Future<void> playOrPause() => state.playing ? pause() : play();
  @override
  Future<void> stop() async {
    stopCalls++;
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
    if (rejectDispose) throw StateError('fixture dispose failed');
  }
}

// Uses the actual media-kit static native mutex without constructing libmpv.
// Commands take that same mutex exactly as NativePlayer does; bypassing the
// mutex is only valid for a command dispatched by the owning gate.
class _NativeLockEngine implements NativePlayer {
  _NativeLockEngine(this.engine);
  final _RecordingEngine engine;
  @override
  bool isVideoControllerAttached = false;
  @override
  final videoControllerCompleter = Completer<void>();

  @override
  bool get isQuarantined => engine.quarantined;
  @override
  bool get isCapacityExceeded => false;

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
  }) async {
    if (property != 'demuxer-cache-state') return '';
    engine.duringCacheRead?.call();
    return engine.cacheState;
  }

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
  Completer<void>? warmupGate;
  RulePlaybackCancellationToken? warmupToken;

  @override
  Future<void> prefetchPlaybackForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    warmed.add(episode.id);
    warmupToken = cancellationToken;
    await warmupGate?.future;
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

// Opening the line drawer after the first episode requested a scan must
// produce a fresh stream, just like a new query against the real repository.
class _SwitchingAccount extends _RotatingAccount {
  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => const Stream.empty();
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

class _SeasonAccount extends _PauseAccount {
  _SeasonAccount() : super(online: true, rememberLine: true, outroSeconds: 1);
  static const route = PlaybackLine(
    id: 'played',
    episodeId: -9002,
    providerId: 'integration:played',
    providerName: 'First provider',
    title: 'First',
    quality: 'Original',
    format: 'hls',
    url: 'https://played.example/shared.m3u8',
    available: true,
    serverVerified: true,
  );
  final queries = <AnimeEpisode>[];
  final finished = <AnimeEpisode>[];
  final positions = <AnimeEpisode, Duration>{};
  RulePlaybackCancellationToken? lastQuery;

  @override
  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) => warmup;

  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    queries.add(episode);
    lastQuery = cancellationToken;
    return quickResult == null ? [route] : await quickResult!.future;
  }

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => const Stream.empty();

  @override
  Future<void> recordRecommendationCompleted(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {
    finished.add(episode);
  }

  @override
  Future<void> updatePlaybackProgress(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Duration position,
    required Duration duration,
    int? expectedAccountContextVersion,
  }) async {
    positions[episode] = position;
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

class _SidebarAccount extends _PauseAccount {
  _SidebarAccount() : super(online: true);

  @override
  Future<bool> toggleFollowing(AnimeSubject subject) async {
    final before = state.requireValue;
    final add = before.following.isEmpty;
    state = AsyncData(
      before.copyWith(
        following: [
          if (add)
            LibraryEntry(subject: subject, updatedAt: DateTime.utc(2026)),
        ],
      ),
    );
    return add;
  }

  @override
  Future<bool> toggleFavorite(AnimeSubject subject) async {
    final before = state.requireValue;
    final add = before.favorites.isEmpty;
    state = AsyncData(
      before.copyWith(
        favorites: [
          if (add)
            LibraryEntry(subject: subject, updatedAt: DateTime.utc(2026)),
        ],
      ),
    );
    return add;
  }
}

const _learningLine = PlaybackLine(
  id: 'anime-local-test',
  episodeId: -9002,
  providerId: 'integration:anime',
  providerName: '源A',
  title: '本地测试',
  quality: '1080P',
  format: 'mp4',
  url: 'http://127.0.0.1:1/fixture.mp4',
  available: true,
  clientVerified: true,
  serverVerified: true,
);

class _ReadOnlySettings extends Fake implements Box<dynamic> {
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => defaultValue;
}

class _LearningAccount extends _PauseAccount {
  _LearningAccount({
    super.quick = const [_learningLine],
    super.autoSwitch = false,
  }) : super(online: true);

  final networkEvents = StreamController<void>.broadcast();
  var kind = 'wifi';
  PlaybackNetworkMonitor monitor() => PlaybackNetworkMonitor(
    readStatus: () async => [kind, 1, false],
    changes: networkEvents.stream,
  );

  @override
  bool get supportsAnimeProbes => true;
  @override
  bool get hasAnimeRouting => true;
  @override
  late final animeRoutePreferences = AnimeRoutePreferences(_ReadOnlySettings())
    ..loadForAccount(accountId: null, contextVersion: 0);
  @override
  late final animePlaybackHistory = AnimePlaybackHistory.inMemory()
    ..loadForAccount(accountId: null, contextVersion: 0);
}

class _PauseAccount extends IsolatedPlayerTestAccount {
  _PauseAccount({
    this.online = false,
    this.rememberLine = false,
    this.quick = const [_primary],
    this.autoSwitch = true,
    this.autoSkipOp = false,
    this.autoSkipEd = false,
    this.autoFullscreen = false,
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
  final bool autoFullscreen;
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
      autoFullscreen: autoFullscreen,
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
