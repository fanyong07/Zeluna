import 'dart:async';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/reviewed_hls.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/lines/playback_line_repository.dart';
import 'package:anime/src/player/lines/playback_route_selector.dart';
import 'package:anime/src/rules/media_probe_budget.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final next in [
    'repeat',
    'new snapshot',
    'new network',
    'withdrawal',
    'not released',
  ]) {
    test('panel measurement when a slow provider reports: $next', () async {
      final source = StreamController<PlaybackLineLookupUpdate>(sync: true);
      final budget = MediaProbeBudget(schedulesTimings: true);
      addTearDown(budget.dispose);
      final page = PlaybackLineRepository(
        initialEpisodeId: _episode.id,
        tokenFactory: () => RulePlaybackCancellationToken(probeBudget: budget),
        loadQuickLines: (_, _, _) async => [],
        verifyLine: (row, _) async => row,
        loadExpandedLines: (_, _, _) => source.stream,
        loadSingleBackup: (_, _, _, _) async => [],
      );
      addTearDown(page.dispose);
      final stale = PlaybackLine(
        id: 'old',
        episodeId: _episode.id,
        providerId: 'test',
        providerName: '源A-8',
        title: 'Episode',
        quality: '1080P',
        format: 'mp4',
        url: 'https://media.example.test/file.mp4',
        animeMirror: true,
        animeEpisodeMirror: true,
        available: true,
        serverVerified: true,
        cacheState: 'stale',
        latency: const Duration(seconds: 1),
      );
      final key = playbackMediaRequestKey(stale);
      void publish(PlaybackLine row, {bool complete = false}) {
        source.add(
          PlaybackLineLookupUpdate(
            lines: [row],
            panelChecks: next == 'not released' ? const {} : {key},
            withdrawn: complete && next == 'withdrawal' ? [stale] : const [],
            completedRules: complete ? 30 : 21,
            totalRules: 30,
            phase: complete
                ? PlaybackLineLookupPhase.complete
                : PlaybackLineLookupPhase.verification,
          ),
        );
      }

      page.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: true,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) {},
        onDone: () {},
        onError: (_, _) => fail('bad update'),
      );
      publish(stale);
      final measured = stale.withEvidence(
        outcome: ClientProbeOutcome.passed,
        latency: const Duration(milliseconds: 87),
        cacheState: 'fresh',
      );
      page.replaceLines([measured]);
      if (next == 'new network') budget.invalidate();
      publish(
        next == 'new snapshot' ? stale.withEvidence() : stale,
        complete: true,
      );
      await source.close();
      expect(page.lines.single.clientVerified, next == 'repeat');
      if (next == 'repeat') expect(page.lines.single.latency, measured.latency);
    });
  }
  test(
    'episode fence before ranking, backup, reset and expanded publication',
    () async {
      final foreign = _line('old', episodeId: 200, clientVerified: true);
      final current = _line('new', clientVerified: true);
      final repository = _repository(
        initialLines: [foreign],
        loadQuickLines: (_, _, _) async => [
          foreign,
          _line('new', requiresClientProbe: true),
        ],
        verifyLine: (_, _) async => current,
        loadExpandedLines: (_, _, _) async* {
          yield PlaybackLineLookupUpdate(
            phase: PlaybackLineLookupPhase.complete,
            completedRules: 1,
            totalRules: 1,
            lines: [foreign, current],
          );
        },
        loadSingleBackup: (_, _, _, _) async => [foreign],
      );
      addTearDown(repository.dispose);
      final initial = repository.lines;
      final quick = await repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      expect(quick?.playableLines, [current]);
      expect(initial, isEmpty);
      final done = Completer<void>();
      repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: true,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (event) => expect(event.inventory.lines, [current]),
        onError: (_, _) => fail('bad update'),
        onDone: done.complete,
      );
      await done.future;
      await repository.prepareSingleBackup(
        subject: _subject,
        episode: _episode,
        currentLine: current,
        preserveLoadedLine: (lines) => lines,
      );
      expect(repository.lines, [current]);
      repository.resetForEpisode(
        episodeId: 200,
        initialLines: [current, foreign],
        lookupInProgress: false,
      );
      expect(repository.lines, [foreign]);
    },
  );

  test(
    'episode fence rejects a verifier returning a different episode',
    () async {
      final repository = _repository(
        loadQuickLines: (_, _, _) async => [
          _line('wrong', requiresClientProbe: true),
          _line('right', requiresClientProbe: true),
        ],
        verifyLine: (line, _) async => _line(
          line.id,
          clientVerified: true,
          episodeId: line.id == 'wrong' ? 200 : _episode.id,
        ),
      );
      addTearDown(repository.dispose);
      final quick = await repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      expect(quick?.playableLines.map((line) => line.id), ['right']);
    },
  );

  test(
    'interactive verification skips failed work and stops on a clean hit',
    () async {
      final parent = RulePlaybackCancellationToken();
      final attempted = <String>[];
      final result = await selectFirstReadyPlaybackRoute(
        [
          for (final id in ['throws', 'timeout', 'ready', 'extra'])
            _line(id, host: 'bytecdn.example', requiresClientProbe: true),
        ],
        parent: parent,
        concurrency: 1,
        verify: (line, _) {
          attempted.add(line.id);
          if (line.id == 'throws') throw StateError('synchronous failure');
          if (line.id == 'timeout') {
            return Future.error(TimeoutException('late'));
          }
          return Future.value(
            _line(line.id, host: 'bytecdn.example', clientVerified: true),
          );
        },
      );
      expect(result.map((line) => line.id), ['ready']);
      expect(attempted, ['throws', 'timeout', 'ready']);
      expect(parent.isCancelled, isFalse);
    },
  );

  test(
    'reentry while cancelling a quick lookup preserves the newest owner',
    () async {
      final old = Completer<List<PlaybackLine>>();
      final current = _line('newest', clientVerified: true);
      var calls = 0;
      final repository = _repository(
        loadQuickLines: (_, _, _) async =>
            ++calls == 1 ? old.future : [current],
      );
      addTearDown(repository.dispose);
      Future<PlaybackLineInventory?> lookup() => repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      final previous = lookup();
      late Future<PlaybackLineInventory?> latest;
      repository.activeCancellationToken!.register(() => latest = lookup());
      final replaced = lookup();
      old.complete([_line('old', clientVerified: true)]);
      expect(await previous, isNull);
      expect(await replaced, isNull);
      expect((await latest)?.lines, [current]);
      expect(repository.lines, [current]);
      expect(calls, 2);
    },
  );

  test(
    'a reset during subscription cannot leave a retired scan attached',
    () async {
      late final PlaybackLineRepository repository;
      final stream = StreamController<PlaybackLineLookupUpdate>(
        onListen: () => repository.resetForEpisode(
          episodeId: _episode.id,
          lookupInProgress: false,
        ),
      );
      repository = _repository(loadExpandedLines: (_, _, _) => stream.stream);
      addTearDown(() async {
        await repository.dispose();
        await stream.close();
      });
      final started = repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: false,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) => fail('retired update'),
        onError: (_, _) => fail('retired error'),
        onDone: () => fail('retired completion'),
      );
      expect(started, isFalse);
      expect(repository.hasExpandedLookup, isFalse);
      expect(stream.hasListener, isFalse);
    },
  );

  test(
    'a new open does not wait for a retired source to acknowledge closure',
    () async {
      final release = Completer<void>();
      final source = StreamController<PlaybackLineLookupUpdate>(
        onCancel: () => release.future,
      );
      final current = _line('newest', clientVerified: true);
      var started = false;
      final repository = _repository(
        loadExpandedLines: (_, _, _) => source.stream,
        loadQuickLines: (_, _, _) async {
          started = true;
          return [current];
        },
      );
      addTearDown(repository.dispose);
      repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: false,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) => fail('retired update'),
        onError: (_, _) => fail('retired error'),
        onDone: () => fail('retired completion'),
      );
      final old = repository.activeCancellationToken!;
      final latest = repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      await Future<void>.delayed(Duration.zero);
      final concurrent = started && old.isCancelled && !source.hasListener;
      release.complete();
      expect((await latest)?.lines, [current]);
      await source.close();
      expect(concurrent, isTrue);
    },
  );

  test('resetting the same episode retires both scans and reserves', () async {
    final old = Completer<List<PlaybackLine>>();
    final primary = _line('new', clientVerified: true);
    final repository = _repository(
      loadQuickLines: (_, _, _) => old.future,
      loadSingleBackup: (_, _, _, _) => old.future,
    );
    addTearDown(repository.dispose);
    final lookup = repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );
    final backup = repository.prepareSingleBackup(
      subject: _subject,
      episode: _episode,
      currentLine: primary,
      preserveLoadedLine: (rows) => rows,
    );
    repository.resetForEpisode(
      episodeId: _episode.id,
      initialLines: [primary],
      lookupInProgress: false,
    );
    old.complete([_line('old', clientVerified: true)]);
    expect(await lookup, isNull);
    expect(await backup, isNull);
    expect(repository.lines, [primary]);
    expect(repository.lookupInProgress, isFalse);
    expect(repository.backupInProgress, isFalse);
  });

  test(
    'first inventory, parser, reserves and UI share one reviewed view',
    () async {
      final controller = PlaybackLineController(catalogKey: 'bangumi:311673');
      addTearDown(controller.dispose);
      final alias = _line('alias', clientVerified: true);
      final owner = PlaybackLine(
        id: 'owner',
        episodeId: alias.episodeId,
        providerId: 'other',
        providerName: 'Other',
        title: 'Other',
        quality: '1080p',
        format: 'HLS',
        url: alias.url,
        available: true,
        serverVerified: true,
        reviewedHls: ReviewedHls.byContent(
          'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199',
        ),
      );
      final rows = [alias, owner];
      final repository = _repository(
        review: controller.reviewedLines,
        initialLines: rows,
        loadQuickLines: (_, _, _) async => rows,
      );
      addTearDown(repository.dispose);
      expect(controller.differentWork(repository.lines.first), isTrue);
      expect(repository.lines.first.clientVerified, isTrue);
      expect(alias.reviewedHls, isNull);
      expect(repository.lines.clear, throwsUnsupportedError);
      repository.replaceLines([alias]);
      expect(controller.differentWork(repository.lines.first), isFalse);
      final quick = await repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      expect(quick!.lines, same(repository.lines));
      expect(quick.playableLines, isNotEmpty);
      expect(quick.playableLines.every(controller.differentWork), isTrue);
      repository.resetForEpisode(
        episodeId: _episode.id,
        initialLines: [alias],
        lookupInProgress: false,
      );
      expect(repository.lines.single, same(alias));
    },
  );

  test(
    'an interim revocation affects the exact request while scanning continues',
    () async {
      final old = _line('shared', host: 'a.example', clientVerified: true);
      final peer = _line('shared', host: 'b.example', clientVerified: true);
      final updates = StreamController<PlaybackLineLookupUpdate>();
      final seen = Completer<void>();
      final repository = _repository(
        initialLines: [old, peer],
        loadExpandedLines: (_, _, _) => updates.stream,
      );
      addTearDown(() async {
        await repository.dispose();
        await updates.close();
      });
      repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: false,
        preserveLoadedLine: (rows) => rows,
        onUpdate: (_) => seen.complete(),
        onError: (_, _) {},
        onDone: () {},
      );
      updates.add(
        PlaybackLineLookupUpdate(
          lines: const [],
          completedRules: 1,
          totalRules: 2,
          phase: PlaybackLineLookupPhase.discovery,
          withdrawn: [old],
        ),
      );
      await seen.future;
      expect(repository.lines, [peer]);
      expect(repository.scanInProgress, isTrue);
    },
  );
  testWidgets(
    'movie backup keeps the original verification budget for a normal peer',
    (tester) async {
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'platform': '电影',
        'source': 'tmdb:movie:7',
      });
      expect(LocalRouteRanker.allowsBurnedInFallbackFor(movie), isTrue);
      final backup = _line(
        'fallback',
        host: 'play.modujx16.test',
        clientVerified: true,
      );
      final peer = Completer<PlaybackLine>();
      final repository = _repository(
        loadQuickLines: (_, _, _) async => [backup, _line('ordinary')],
        verifyLine: (_, _) => peer.future,
      );
      addTearDown(repository.dispose);
      final lookup = repository.lookupQuick(
        subject: movie,
        episode: _episode,
        progressive: true,
      );
      await tester.pump();
      await tester.pump(LocalRouteRanker.alternativeWait);
      final verified = _line('ordinary', clientVerified: true);
      peer.complete(verified);
      await tester.pump();
      expect((await lookup)?.playableLines, [verified, backup]);
    },
  );

  test('a site promotion can beat a ready recurring-caption mirror', () async {
    final flagged = _line(
      'caption',
      host: 'video.gsuus.example',
      clientVerified: true,
    );
    final alternative = _line(
      'spot',
      host: 'cdn.ryplay9.test',
      clientVerified: true,
    );
    final repository = _repository(
      loadQuickLines: (_, _, _) async => [
        flagged,
        _line('spot', host: 'cdn.ryplay9.test'),
        _line('duplicate', host: 'video.gsuus.example'),
      ],
      verifyLine: (line, _) async {
        expect(line.id, 'spot');
        return alternative;
      },
    );
    addTearDown(repository.dispose);
    final result = await repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );
    expect(result?.playableLines, [alternative, flagged]);
  });

  testWidgets(
    'a manual-only result cannot shorten verification of an automatic peer',
    (tester) async {
      final flagged = _line(
        'ad',
        clientVerified: true,
        host: 'reported.invalid',
      );
      final ranker = LocalRouteRanker.instance;
      ranker.markLineAsAd(flagged);
      addTearDown(ranker.resetForTesting);
      final checked = _line('peer', clientVerified: true);
      for (final respond in [true, false]) {
        final pending = Completer<PlaybackLine>();
        RulePlaybackCancellationToken? token;
        final repository = _repository(
          loadQuickLines: (_, _, _) async => [flagged, _line('peer')],
          verifyLine: (_, owner) {
            token = owner;
            return pending.future;
          },
        );
        addTearDown(repository.dispose);
        final future = repository.lookupQuick(
          subject: _subject,
          episode: _episode,
          progressive: true,
        );
        await tester.pump();
        expect(token, isNotNull);
        await tester.pump(LocalRouteRanker.alternativeWait);
        expect(token?.isCancelled, isFalse);
        if (respond) pending.complete(checked);
        await tester.pump();
        if (!respond) await tester.pump(const Duration(seconds: 10));
        final result = await future;
        expect(result?.playableLines, [if (respond) checked, flagged]);
        expect(token?.isCancelled, isTrue);
        if (!respond) pending.complete(checked);
      }
    },
  );

  testWidgets(
    'a usable promotion still caps waiting for a silent alternative',
    (tester) async {
      final spot = _line(
        'spot',
        host: 'cdn.ryplay9.test',
        clientVerified: true,
      );
      final pending = Completer<PlaybackLine>();
      RulePlaybackCancellationToken? token;
      final repository = _repository(
        loadQuickLines: (_, _, _) async => [spot, _line('peer')],
        verifyLine: (_, owner) {
          token = owner;
          return pending.future;
        },
      );
      addTearDown(repository.dispose);
      final lookup = repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      await tester.pump();
      expect(token?.isCancelled, isFalse);
      await tester.pump(LocalRouteRanker.alternativeWait);
      expect(token?.isCancelled, isTrue);
      expect((await lookup)?.playableLines, [spot]);
      pending.complete(_line('peer', clientVerified: true));
    },
  );

  test('real rule stream completion turns the page scanner off', () async {
    final ruleSource = RulePlaybackSourceRepository(
      repository: RulePluginRepository(),
      ruleState: const RulePluginState(),
      cacheNamespace: 'page-scan-owned-token',
    );
    final page = _repository(
      loadExpandedLines: (subject, episode, token) => ruleSource
          .lineUpdatesForEpisode(subject, episode, cancellationToken: token),
    );
    addTearDown(page.dispose);
    final done = Completer<void>();
    expect(
      page.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: false,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) {},
        onError: (error, stack) => done.completeError(error, stack),
        onDone: done.complete,
      ),
      isTrue,
    );
    await done.future.timeout(const Duration(seconds: 1));
    expect(page.scanInProgress, isFalse);
    expect(page.lookupInProgress, isFalse);
    expect(page.scanComplete, isTrue);
    expect(page.hasExpandedLookup, isFalse);
    expect(page.activeCancellationToken?.isCancelled, isFalse);
  });

  test('a thrown probe cannot discard a different working candidate', () async {
    final repository = _repository(
      loadQuickLines: (_, _, _) async => [_line('error'), _line('ready')],
      verifyLine: (line, _) async {
        if (line.id == 'error') throw StateError('probe');
        return _line('ready', clientVerified: true);
      },
    );
    addTearDown(repository.dispose);
    final inventory = await repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );
    expect(inventory?.playableLines.single.id, 'ready');
  });

  test('one silent probe cannot hide a ready playback route', () async {
    final silent = Completer<PlaybackLine>();
    RulePlaybackCancellationToken? owned;
    final repository = _repository(
      loadQuickLines: (_, _, _) async => [_line('silent'), _line('ready')],
      verifyLine: (line, token) {
        owned = token;
        return line.id == 'silent'
            ? silent.future
            : Future.value(_line('ready', clientVerified: true));
      },
    );
    addTearDown(repository.dispose);
    final inventory = await repository
        .lookupQuick(subject: _subject, episode: _episode, progressive: true)
        .timeout(const Duration(milliseconds: 500));
    expect(inventory?.playableLines.map((l) => l.id), ['ready']);
    expect(owned?.isCancelled, isTrue);
    silent.complete(_line('silent', clientVerified: true));
    await Future<void>.delayed(Duration.zero);
    expect(repository.lines.map((l) => l.id), ['ready']);
  });

  test('quick lookup verifies media before publishing its inventory', () async {
    final candidate = _line('candidate', requiresClientProbe: true);
    final verified = _line('candidate', clientVerified: true);
    var verificationCalls = 0;
    final repository = _repository(
      loadQuickLines: (_, _, _) async => [candidate],
      verifyLine: (_, _) async {
        verificationCalls++;
        return verified;
      },
    );
    addTearDown(repository.dispose);

    final inventory = await repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );

    expect(verificationCalls, 1);
    expect(inventory?.lines.single, same(verified));
    expect(repository.lines.single, same(verified));
    expect(repository.lookupInProgress, isFalse);
    expect(repository.scanComplete, isFalse);
  });

  test('quick lookup failure preserves an active playback inventory', () async {
    final current = _line('current', clientVerified: true);
    final repository = _repository(
      initialLines: [current],
      loadQuickLines: (_, _, _) async => throw StateError('temporary lookup'),
    );
    addTearDown(repository.dispose);

    await expectLater(
      repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
        hasActivePlayableLine: true,
      ),
      throwsA(isA<StateError>()),
    );

    expect(repository.lines, [same(current)]);
    expect(repository.lookupInProgress, isFalse);
  });

  test('verification rejection preserves the currently loaded line', () async {
    final current = _line('current', clientVerified: true);
    final rejected = _line('candidate', available: false);
    final lineController = PlaybackLineController();
    addTearDown(lineController.dispose);
    final repository = _repository(
      initialLines: [current],
      loadQuickLines: (_, _, _) async => [rejected],
      verifyLine: (_, _) async => rejected,
    );
    addTearDown(repository.dispose);

    final inventory = await repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
      hasActivePlayableLine: true,
      preserveLoadedLine: (lines) =>
          lineController.preserveLoadedLineIfProbeDisagrees(
            lines: lines,
            currentLine: current,
            loadedUrl: current.url,
            playbackFailed: false,
          ),
    );

    expect(inventory?.playableLines, [same(current)]);
    expect(repository.lines, hasLength(2));
    expect(repository.lines, contains(same(current)));
  });

  test(
    'a newer quick lookup prevents a stale result from publishing',
    () async {
      final firstResult = Completer<List<PlaybackLine>>();
      final secondResult = Completer<List<PlaybackLine>>();
      final tokens = <RulePlaybackCancellationToken>[];
      var calls = 0;
      final repository = _repository(
        loadQuickLines: (_, _, token) {
          tokens.add(token);
          return calls++ == 0 ? firstResult.future : secondResult.future;
        },
      );
      addTearDown(repository.dispose);

      final firstLookup = repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      final secondLookup = repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      final newest = _line('newest', clientVerified: true);
      secondResult.complete([newest]);
      expect((await secondLookup)?.lines.single, same(newest));
      firstResult.complete([_line('stale', clientVerified: true)]);

      expect(await firstLookup, isNull);
      expect(tokens.first.isCancelled, isTrue);
      expect(repository.lines.single, same(newest));
    },
  );

  test('a stale quick lookup error cannot clear a newer inventory', () async {
    final firstResult = Completer<List<PlaybackLine>>();
    final secondResult = Completer<List<PlaybackLine>>();
    var calls = 0;
    final repository = _repository(
      loadQuickLines: (_, _, _) =>
          calls++ == 0 ? firstResult.future : secondResult.future,
    );
    addTearDown(repository.dispose);

    final firstLookup = repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );
    final secondLookup = repository.lookupQuick(
      subject: _subject,
      episode: _episode,
      progressive: true,
    );
    final newest = _line('newest', clientVerified: true);
    secondResult.complete([newest]);
    expect((await secondLookup)?.lines.single, same(newest));
    firstResult.completeError(StateError('stale lookup'));

    expect(await firstLookup, isNull);
    expect(repository.lines.single, same(newest));
  });

  test(
    'expanded lookup owns scan state and merges progressive updates',
    () async {
      final updates = StreamController<PlaybackLineLookupUpdate>();
      final current = _line('current', clientVerified: true);
      final backup = _line('backup', clientVerified: true);
      final updateReceived = Completer<void>();
      var callbacks = 0;
      final repository = _repository(
        initialLines: [current],
        loadExpandedLines: (_, _, _) => updates.stream,
      );
      addTearDown(() async {
        await repository.dispose();
        await updates.close();
      });

      expect(
        repository.startExpandedLookup(
          subject: _subject,
          episode: _episode,
          hasActivePlayableLine: true,
          preserveLoadedLine: (lines) => lines,
          onUpdate: (_) {
            callbacks++;
            updateReceived.complete();
          },
          onError: (_, _) {},
          onDone: () {},
        ),
        isTrue,
      );
      expect(repository.scanInProgress, isTrue);
      updates.add(
        PlaybackLineLookupUpdate(
          phase: PlaybackLineLookupPhase.discovery,
          lines: [backup],
          completedRules: 1,
          totalRules: 3,
        ),
      );
      await updateReceived.future;

      expect(callbacks, 1);
      expect(repository.lines.map((line) => line.id), ['current', 'backup']);
      expect(repository.scanCompletedRules, 1);
      expect(repository.scanTotalRules, 3);
      expect(repository.scanInProgress, isTrue);
    },
  );

  test('expanded lookup errors do not erase an active inventory', () async {
    final updates = StreamController<PlaybackLineLookupUpdate>();
    final current = _line('current', clientVerified: true);
    final errorReceived = Completer<void>();
    final repository = _repository(
      initialLines: [current],
      loadExpandedLines: (_, _, _) => updates.stream,
    );
    addTearDown(() async {
      await repository.dispose();
      await updates.close();
    });

    repository.startExpandedLookup(
      subject: _subject,
      episode: _episode,
      hasActivePlayableLine: true,
      preserveLoadedLine: (lines) => lines,
      onUpdate: (_) {},
      onError: (_, _) => errorReceived.complete(),
      onDone: () {},
    );
    updates.addError(StateError('temporary scan'));
    await errorReceived.future;

    expect(repository.lines, [same(current)]);
    expect(repository.lookupInProgress, isFalse);
    expect(repository.scanInProgress, isFalse);
  });

  for (final failure in ['error', 'incomplete', 'timedOut']) {
    test('a $failure scan can be retried after its stream closes', () async {
      var calls = 0;
      final done = Completer<void>();
      final repository = _repository(
        loadExpandedLines: (_, _, _) async* {
          calls++;
          yield PlaybackLineLookupUpdate(
            lines: [_line('partial', clientVerified: true)],
            completedRules: 1,
            totalRules: 3,
            phase: failure == 'timedOut'
                ? PlaybackLineLookupPhase.complete
                : PlaybackLineLookupPhase.discovery,
            timedOut: failure == 'timedOut',
          );
          if (failure == 'error') throw StateError('temporary');
        },
      );
      addTearDown(repository.dispose);
      bool start(void Function() onDone) => repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: true,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) {},
        onError: (_, _) {},
        onDone: onDone,
      );
      expect(start(done.complete), isTrue);
      await done.future;
      expect(repository.scanComplete, isFalse);
      expect(repository.lines.map((line) => line.id), contains('partial'));
      final retried = Completer<void>();
      expect(start(retried.complete), isTrue);
      await retried.future;
      expect(calls, 2);
    });
  }

  test(
    'dispose cancels expanded and backup work without late callbacks',
    () async {
      final updates = StreamController<PlaybackLineLookupUpdate>();
      final backupResult = Completer<List<PlaybackLine>>();
      RulePlaybackCancellationToken? lookupToken;
      RulePlaybackCancellationToken? backupToken;
      var callbacks = 0;
      final current = _line('current', clientVerified: true);
      final repository = _repository(
        initialLines: [current],
        loadExpandedLines: (_, _, token) {
          lookupToken = token;
          return updates.stream;
        },
        loadSingleBackup: (_, _, _, token) {
          backupToken = token;
          return backupResult.future;
        },
      );

      repository.startExpandedLookup(
        subject: _subject,
        episode: _episode,
        hasActivePlayableLine: true,
        preserveLoadedLine: (lines) => lines,
        onUpdate: (_) => callbacks++,
        onError: (_, _) {},
        onDone: () {},
      );
      final backupLookup = repository.prepareSingleBackup(
        subject: _subject,
        episode: _episode,
        currentLine: current,
        preserveLoadedLine: (lines) => lines,
      );

      await repository.dispose();
      updates.add(
        PlaybackLineLookupUpdate(
          phase: PlaybackLineLookupPhase.complete,
          lines: [_line('late', clientVerified: true)],
          completedRules: 1,
          totalRules: 1,
        ),
      );
      backupResult.complete([_line('late-backup', clientVerified: true)]);
      await Future<void>.delayed(Duration.zero);

      expect(lookupToken?.isCancelled, isTrue);
      expect(backupToken?.isCancelled, isTrue);
      expect(await backupLookup, isNull);
      expect(repository.hasExpandedLookup, isFalse);
      expect(repository.backupInProgress, isFalse);
      expect(callbacks, 0);
      await updates.close();
    },
  );
}

PlaybackLineRepository _repository({
  PlaybackInventoryReview? review,
  QuickPlaybackLineLoader? loadQuickLines,
  PlaybackLineVerifier? verifyLine,
  ExpandedPlaybackLineLoader? loadExpandedLines,
  BackupPlaybackLineLoader? loadSingleBackup,
  Iterable<PlaybackLine> initialLines = const <PlaybackLine>[],
}) {
  return PlaybackLineRepository(
    review: review,
    loadQuickLines: loadQuickLines ?? (_, _, _) async => const [],
    verifyLine: verifyLine ?? (line, _) async => line,
    loadExpandedLines: loadExpandedLines ?? (_, _, _) => const Stream.empty(),
    loadSingleBackup: loadSingleBackup ?? (_, _, _, _) async => const [],
    initialLines: initialLines,
    initialEpisodeId: _episode.id,
  );
}

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 1,
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '',
  airdate: null,
  duration: '24:00',
  description: '',
);

PlaybackLine _line(
  String id, {
  int? episodeId,
  String host = 'example.invalid',
  bool requiresClientProbe = false,
  bool clientVerified = false,
  bool available = true,
}) {
  return PlaybackLine(
    id: id,
    episodeId: episodeId ?? _episode.id,
    providerId: 'provider-$id',
    providerName: id,
    title: id,
    quality: '1080p',
    format: 'HLS',
    url: 'https://$host/$id.m3u8',
    available: available,
    requiresClientProbe: requiresClientProbe,
    clientVerified: clientVerified,
  );
}
