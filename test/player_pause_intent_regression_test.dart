import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';

import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_prefetch_cache.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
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

  for (final crossesThreshold in [true, false]) {
    testWidgets(
      'Bangumi write at ${crossesThreshold ? '85%' : 'end'} does not block the next episode',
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
        final account = _PauseAccount(
          online: true,
          quick: [line],
          outroSeconds: 1,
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
        if (crossesThreshold) {
          fixture.engine.progress(const Duration(seconds: 153));
          await tester.pump();
          expect(writes, ['/v0/users/-/collections/-/episodes/72']);
        }
        fixture.engine.finish();
        await tester.pump();
        await tester.pump();
        expect(writes, ['/v0/users/-/collections/-/episodes/72']);
        expect(account.episodeRequests, contains(next.id));
        response.complete(http.Response('', 204));
        await tester.pump();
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
      expect(builds['PlayerPage'] ?? 0, 0, reason: '$builds');
      expect(builds['_ResponsivePlayerLayout'] ?? 0, 0, reason: '$builds');
      expect(builds['_PortraitPlayerDetails'] ?? 0, 0, reason: '$builds');
      expect(builds['PortraitPlaybackLineList'] ?? 0, 0, reason: '$builds');
      expect(find.text('0:16 / 3:00'), findsWidgets);
      expect(fixture.engine.opens, hasLength(1));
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
    'expired',
  ]) {
    testWidgets(
      'returning to an episode reuses only its own safe route: $mode',
      (tester) async {
        final route = PlaybackLine(
          id: 'played',
          episodeId: playerTestEpisode.id,
          providerId: 'integration:played',
          providerName: 'First provider',
          title: 'First',
          quality: 'Original',
          format: 'hls',
          url: 'https://played.example/ep1.m3u8',
          available: true,
          serverVerified: true,
          expiresAt: mode == 'expired'
              ? DateTime.now().add(const Duration(seconds: 24))
              : null,
        );
        final account = _PauseAccount(
          online: true,
          rememberLine: mode != 'disabled',
          quick: [route],
        );
        final fixture = await _mount(
          tester,
          account: account,
          episodes: const [playerTestEpisode, playerTestSecondEpisode],
          initialLine: route,
          reachFirstFrame: mode != 'no frame',
        );
        await tester.tap(find.byTooltip('下一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 150));
        account.quickResult = Completer();
        if (mode == 'scope changed') account.playbackCacheScope = Object();
        await tester.tap(find.byTooltip('上一集').hitTestable());
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump();
        if (mode == 'decoded') {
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
  bool reachFirstFrame = true,
  Future<bool> Function()? readDecodedFrame,
  Duration? resumePosition,
  List<AnimeEpisode> episodes = const [playerTestEpisode],
  PlaybackLine initialLine = _primary,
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
          nativeVideoControllerFactory: (readSerial) =>
              native = owned.NativeVideoController.forTesting(
                player: player,
                surfaceController: surface,
                readOpenSerial: readSerial,
                readDecodedFrame: readDecodedFrame ?? () async => true,
                prepareMedia: _prepareFixtureMedia,
              ),
          request: PlaySessionRequest(
            subject:
                subject ??
                (account.online
                    ? playerTestSubject.copyWith(source: 'integration')
                    : playerTestSubject),
            episodes: episodes,
            episode: episodes.first,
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
  expect(engine.opens, hasLength(activeAccount.verification == null ? 1 : 0));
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
  void finish() {
    state = state.copyWith(completed: true);
    completedController.add(true);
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
// mutex is only valid for play called by the gate that already owns it.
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
  Future<void> seek(Duration position, {bool synchronized = true}) =>
      engine.seek(position);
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
  }) async => '';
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
  int blockedVerifications = 0;
  int backupRequests = 0;
  List<PlaybackLine> startupBackups = const [];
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
    return startupBackups;
  }

  @override
  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (forceRefresh && line.id == _backup.id && verification != null) {
      blockedVerifications++;
      lastVerificationToken = cancellationToken;
      return verification!.future;
    }
    return line;
  }
}
