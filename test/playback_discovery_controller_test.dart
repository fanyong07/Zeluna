import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:anime/src/data/media_download_line_selector.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/client_media_resolver.dart';
import 'package:anime/src/domain/reviewed_hls.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/playback/anime_route_order.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/playback/playback_request_identity.dart'
    show playbackMediaRequestKey, upsertPlaybackLine;
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart'
    show mergePlaybackLineSnapshot, mergePlaybackLineMediaMetadata;
import 'package:anime/src/rules/media_probe_budget.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/sources/media_library_adapter.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('anime discovery preferences', () {
    PlaybackLine mirror(
      String id, {
      String source = '源A',
      String providerId = 'crawler.anich',
      String host = 'media.xhscdn.com',
      bool feature = false,
      bool pending = false,
      bool checked = true,
      int height = 1080,
    }) => PlaybackLine(
      id: id,
      providerId: providerId,
      providerName: source,
      sourceName: source,
      sourceInventoryId: 'crawler.anich',
      episodeId: _episode.id,
      url: 'https://$host/$id.mp4',
      title: '第 1 集 · 简中',
      quality: '${height}P',
      videoHeight: height,
      vodSeconds: 1450,
      latency: Duration(milliseconds: source == '源A' ? 10 : 300),
      format: 'mp4',
      animeMirror: true,
      animeEpisodeMirror: !feature,
      animeFeatureMirror: feature,
      available: !pending,
      serverVerified: !pending,
      clientVerified: checked && !pending,
      requiresClientProbe: pending,
    );

    final pin = mirror('previous', source: '源B', height: 2160);
    late AnimeRouteChoice choice;
    setUp(() => choice = AnimeRouteChoice(pinned: pin));
    PlaybackDiscoveryController open(
      List<PlaybackLine> rows, {
      PlaybackLineVerifier? verify,
      bool race = false,
      PlaybackSourceRepository? backend,
    }) {
      final controller = _controller(
        activeVersion: () => 1,
        backend:
            backend ??
            _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async =>
                  rows,
            ),
        animeOrder: (subject, episode) => AnimeRouteOrder(
          episodeId: episode.id,
          catalogKey: subject.identityKey,
          catalogMovie:
              subjectContentTypeOf(subject) == SubjectContentType.movie,
          choice: choice,
        ),
        createStartupProbeClient: race
            ? () => MockClient((_) async => throw StateError('unexpected HTTP'))
            : null,
        verify: verify,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      return controller;
    }

    test(
      'invalidating animation choices preserves live-action series and movies',
      () async {
        final tv = _subject.copyWith(source: 'tmdb:tv:7', animation: false);
        final movie = _subject.copyWith(
          source: 'tmdb:movie:7',
          animation: false,
        );
        final feature = movie.copyWith(animation: true);
        final controller = open([
          _line('verified', clientVerified: true, serverVerified: true),
        ]);
        for (final work in [_subject, tv, movie, feature]) {
          await controller.prefetchPlaybackForEpisode(work, _episode);
          expect(
            controller.prefetchedWarmupBundleForEpisode(work, _episode),
            isNotNull,
          );
        }

        controller.invalidateWarmupsForNetwork();
        expect(
          controller.prefetchedWarmupBundleForEpisode(_subject, _episode),
          isNull,
        );
        expect(controller.prefetchedLineForEpisode(_subject, _episode), isNull);
        expect(controller.prefetchedLineForEpisode(feature, _episode), isNull);
        expect(
          controller.prefetchedWarmupBundleForEpisode(feature, _episode),
          isNull,
        );
        for (final work in [tv, movie]) {
          final bundle = controller.prefetchedWarmupBundleForEpisode(
            work,
            _episode,
          );
          expect(bundle?.primary.id, 'verified');
          expect(
            controller.prefetchedLineForEpisode(work, _episode)?.id,
            'verified',
          );
        }
      },
    );

    test(
      'preference retry reads a new full inventory without retiring scans',
      () async {
        final quick = Completer<List<PlaybackLine>>();
        final expanded = Completer<List<PlaybackLine>>();
        final tokens = <RulePlaybackCancellationToken>[];
        final budget = MediaProbeBudget(limit: 2);
        addTearDown(budget.dispose);
        MediaProbeBudget? received;
        final target = mirror('target', source: '源B', height: 2160);
        var fullCalls = 0;
        final controller = open(
          const [],
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              if (expandAll) fullCalls++;
              if (expandAll && fullCalls > 1) {
                received = cancellationToken?.probeBudget;
                return [
                  target,
                  _line('other-episode', episodeId: _episode.id + 1),
                ];
              }
              tokens.add(cancellationToken!);
              return expandAll ? expanded.future : quick.future;
            },
          ),
        );
        final play = controller.linesForEpisode(_subject, _episode);
        final panel = controller
            .lineUpdatesForEpisode(_subject, _episode)
            .toList();
        await _waitUntil(() => tokens.length == 2);
        final request = RulePlaybackCancellationToken(probeBudget: budget);
        final refreshed = await controller.refreshAnimePreference(
          _subject,
          _episode,
          cancellationToken: request,
        );
        expect(refreshed, [target]);
        expect(fullCalls, 2);
        expect(received, same(budget));
        expect(request.isCancelled, isFalse);
        expect(tokens.any((t) => t.isCancelled), isFalse);
        final original = mirror('original');
        quick.complete([original]);
        expanded.complete([original, mirror('late')]);
        expect((await play).first, same(original));
        final scans = await panel;
        expect(scans.last.isComplete, isTrue);
        expect(scans.last.lines.map((row) => row.id), contains('late'));
      },
    );

    test(
      'cancelling one preference retry does not cancel another reader',
      () async {
        final pending = Completer<List<PlaybackLine>>();
        final requests = <RulePlaybackCancellationToken>[];
        final controller = open(
          const [],
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) {
              requests.add(cancellationToken!);
              return pending.future;
            },
          ),
        );
        final token = RulePlaybackCancellationToken();
        final first = controller.refreshAnimePreference(
          _subject,
          _episode,
          cancellationToken: token,
        );
        final second = controller.refreshAnimePreference(
          _subject,
          _episode,
          cancellationToken: RulePlaybackCancellationToken(),
        );
        await _waitUntil(() => requests.isNotEmpty);
        token.cancel();
        expect(await first, isEmpty);
        expect(requests.single.isCancelled, isFalse);
        pending.complete([pin]);
        expect(await second, [pin]);
      },
    );

    test(
      'preference retry bypasses cached lists and leaves the target pending',
      () async {
        final old = mirror('ordinary');
        final rows = [old];
        var probes = 0;
        final controller = open(
          rows,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes++;
                return line;
              },
        );
        final initial = await controller.linesForEpisodeMode(
          _subject,
          _episode,
          expandAll: true,
        );
        expect(initial, [old]);
        expect(controller.cachedBackendEntries, greaterThan(0));
        final pending = mirror(
          'new',
          source: '源B',
          height: 2160,
          pending: true,
        );
        rows.add(pending);
        final result = await controller.refreshAnimePreference(
          _subject,
          _episode,
          cancellationToken: RulePlaybackCancellationToken(),
        );
        expect(result, [old, pending]);
        expect(result.last.requiresClientProbe, isTrue);
        expect(probes, 0);
        expect(
          await controller.refreshAnimePreference(
            _subject.copyWith(source: 'tmdb:movie:7', animation: false),
            _episode,
            cancellationToken: RulePlaybackCancellationToken(),
          ),
          isEmpty,
        );
      },
    );

    for (final explicit in [false, true]) {
      test(
        'reserve warmup prefers another host without overriding an explicit order (explicit=$explicit)',
        () async {
          final primary = mirror('playing', providerId: '源A');
          final sameHost = mirror('near', providerId: '源B', source: '源B');
          final independent = mirror(
            'far',
            providerId: '源C',
            source: '源C',
            host: 'other.xhscdn.com',
          );
          choice = explicit
              ? AnimeRouteChoice(
                  global: const AnimeRouteDefaults(
                    sourceOrder: ['源A', '源B', '源C'],
                  ),
                )
              : AnimeRouteChoice();
          final controller = open([primary, sameHost, independent]);
          await controller.prefetchPlaybackForEpisode(_subject, _episode);
          final bundle = controller.prefetchedWarmupBundleForEpisode(
            _subject,
            _episode,
          );
          expect(bundle?.primary, primary);
          expect(bundle?.fallback, explicit ? sameHost : independent);
        },
      );
    }

    for (final works in [true, false]) {
      test(
        'one backup probe starts off-host and keeps the same host available (works=$works)',
        () async {
          choice = AnimeRouteChoice();
          final current = mirror('current', host: 'MEDIA.XHSCDN.COM.');
          final sameHost = mirror('same', pending: true);
          final other = mirror(
            'other',
            pending: true,
            host: 'other.xhscdn.com',
          );
          final attempted = <String>[];
          final controller = open(
            [sameHost, other],
            verify:
                (
                  line, {
                  enrichMetadata = true,
                  forceRefresh = false,
                  cancellationToken,
                }) async {
                  attempted.add(line.id);
                  return line.withEvidence(
                    outcome: works || line == sameHost
                        ? ClientProbeOutcome.passed
                        : ClientProbeOutcome.rejected,
                  );
                },
          );
          final inventory = await controller.prepareSingleBackupForEpisode(
            _subject,
            _episode,
            currentLine: current,
          );
          expect(attempted, ['other', if (!works) 'same']);
          expect(
            inventory.singleWhere((line) => line.available).id,
            works ? 'other' : 'same',
          );
        },
      );
    }

    test(
      'animated feature checks apply to quick, warm and fresh lookups',
      () async {
        final movie = _subject.copyWith(
          source: 'tmdb:movie:7',
          animation: true,
        );
        final first = mirror('fast', feature: true);
        final desired = mirror(
          'target',
          feature: true,
          source: '源B',
          height: 2160,
        );
        choice = AnimeRouteChoice(pinned: desired);
        final controller = open([first, desired]);
        expect(
          (await controller.linesForEpisode(movie, _episode)).first,
          desired,
        );
        await controller.prefetchPlaybackForEpisode(movie, _episode);
        expect(controller.prefetchedLineForEpisode(movie, _episode), desired);
        expect(
          controller.prefetchedWarmupBundleForEpisode(movie, _episode)?.primary,
          desired,
        );
        final refreshed = await controller.refreshAnimePreference(
          movie,
          _episode,
          cancellationToken: RulePlaybackCancellationToken(),
        );
        expect(refreshed, contains(desired));
        expect(
          controller.prefetchedLineForEpisode(
            movie.copyWith(animation: false),
            _episode,
          ),
          isNull,
        );
      },
    );

    test(
      'same-provider versions are ranked before both warmup limits',
      () async {
        final original = mirror('original');
        final preferred = mirror('fresh', source: '源B', height: 2160);
        final controller = open([
          original,
          mirror('other', source: '源C'),
          mirror('same-label', source: '源B'),
          preferred,
        ]);
        final quick = await controller.linesForEpisode(_subject, _episode);
        expect(quick.first, same(preferred));
        expect(
          controller.prefetchedLineForEpisode(_subject, _episode),
          preferred,
        );
        await controller.prefetchPlaybackForEpisode(_subject, _episode);
        final bundle = controller.prefetchedWarmupBundleForEpisode(
          _subject,
          _episode,
        );
        expect(bundle?.primary, preferred);
        expect(bundle?.allLines, hasLength(2));
        choice = AnimeRouteChoice(pinned: original);
        expect(
          controller.prefetchedLineForEpisode(_subject, _episode),
          original,
        );
        expect(
          controller.prefetchedWarmupBundleForEpisode(_subject, _episode),
          isNull,
        );
      },
    );

    test(
      'a blocked pin cannot take a warmup slot or a cached launch',
      () async {
        final blocked = pin.withEvidence(
          diagnosticStatus: PlaybackDiscoveryStatus.sourceDisabled,
        );
        final good = mirror('good');
        final controller = open([blocked, good]);
        await controller.prefetchPlaybackForEpisode(_subject, _episode);
        final bundle = controller.prefetchedWarmupBundleForEpisode(
          _subject,
          _episode,
        );
        expect(bundle?.allLines, [good]);
        expect(controller.prefetchedLineForEpisode(_subject, _episode), good);
      },
    );

    testWidgets(
      'pending pin starts in the first wave without delaying a ready mirror',
      (tester) async {
        final pending = Completer<PlaybackLine>();
        final calls = <String>[];
        final controller = open(
          [
            for (var i = 0; i < 13; i++) mirror('ordinary-$i', pending: true),
            mirror('target', source: '源B', height: 2160, pending: true),
            _line('exit', available: false, requiresClientProbe: true),
          ],
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                calls.add(line.id);
                if (line.id == 'target') return pending.future;
                return line.withEvidence(outcome: ClientProbeOutcome.passed);
              },
        );
        addTearDown(() => pending.complete(pin));
        List<PlaybackLine>? chosen;
        final result = controller
            .linesForEpisode(_subject, _episode)
            .then((rows) => chosen = rows);
        await tester.pump();
        expect(calls.first, 'target');
        expect(calls.take(4), contains('exit'));
        expect(chosen?.first.clientVerified, isTrue);
        expect(chosen?.first.id, startsWith('ordinary-'));
        await result;
      },
    );

    testWidgets(
      'a legacy provider hint cannot stall a ready domestic alternative',
      (tester) async {
        final target = mirror(
          'target',
          source: '源B',
          providerId: '源B',
          pending: true,
        );
        choice = AnimeRouteChoice(pinned: target);
        final waiting = Completer<PlaybackLine>();
        final ready = mirror('ready');
        final controller = open(
          [target, ready],
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) => waiting.future,
        );
        addTearDown(() => waiting.complete(target));
        List<PlaybackLine>? rows;
        final result = controller
            .linesForEpisode(
              _subject,
              _episode,
              preferredProviderId: choice.preferredProviderId,
            )
            .then((value) => rows = value);
        await tester.pump();
        expect(rows, [ready]);
        await result;
      },
    );

    test(
      'discovery releases only unscheduled anime mirrors while scanning',
      () async {
        final calls = <PlaybackLine>[];
        final rows = [
          for (var i = 0; i < 38; i++) mirror('mirror-$i', pending: true),
        ];
        final controller = open(
          rows,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                calls.add(line);
                return line.withEvidence(outcome: ClientProbeOutcome.passed);
              },
        );
        final budget = MediaProbeBudget(schedulesTimings: true);
        addTearDown(budget.dispose);
        final snapshots = await controller
            .lineUpdatesForEpisode(
              _subject,
              _episode,
              cancellationToken: RulePlaybackCancellationToken(
                probeBudget: budget,
              ),
            )
            .toList();
        expect(calls, hasLength(12));
        final released = rows.map(playbackMediaRequestKey).toSet()
          ..removeAll(calls.map(playbackMediaRequestKey));
        expect(released, hasLength(26));
        final early = snapshots.firstWhere((s) => s.lines.length == 38);
        expect(early.isComplete, isFalse);
        expect(early.panelChecks, unorderedEquals(released));
        expect(snapshots.last.panelChecks, unorderedEquals(released));
      },
    );

    test('expansion ranks before its existing twelve-probe cap', () async {
      final calls = <String>[];
      final controller = open(
        [
          for (var i = 0; i < 13; i++) mirror('ordinary-$i', pending: true),
          mirror('target', source: '源B', height: 2160, pending: true),
        ],
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls.add(line.id);
              return line.withEvidence(outcome: ClientProbeOutcome.passed);
            },
      );
      await controller.lineUpdatesForEpisode(_subject, _episode).last;
      expect(calls.first, 'target');
      expect(calls, hasLength(12));
    });

    test(
      'only equally preferred verified domestic versions race each other',
      () async {
        choice = AnimeRouteChoice(
          global: const AnimeRouteDefaults(sourceOrder: ['源B', '源A']),
        );
        final probes = <String>[];
        final controller = open(
          [
            for (var i = 0; i < 4; i++) mirror('other-$i', checked: false),
            for (var i = 0; i < 2; i++)
              mirror('target-$i', source: '源B', checked: false),
          ],
          race: true,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes.add(line.id);
                return line.withEvidence(outcome: ClientProbeOutcome.passed);
              },
        );
        final rows = await controller.linesForEpisode(_subject, _episode);
        expect(probes, unorderedEquals(['target-0', 'target-1']));
        expect(rows.first.providerName, '源B');
        expect(rows.first.clientVerified, isTrue);
      },
    );
  });

  test(
    'scheduled refresh cannot cancel an active foreground request',
    () async {
      final pending = Completer<List<PlaybackLine>>();
      final live = _line('live', clientVerified: true);
      final tokens = <RulePlaybackCancellationToken>[];
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            tokens.add(cancellationToken!);
            return pending.future;
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      final play = controller.linesForEpisode(_subject, _episode);
      await _waitUntil(() => tokens.isNotEmpty);
      final warm = controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        forceRefresh: true,
      );
      final retired = tokens.first.isCancelled;
      pending.complete([live]);
      await warm;
      expect(await play, [live]);
      expect(retired, isFalse);
      expect(tokens, hasLength(1));
    },
  );

  test(
    'episode refresh invalidates both quick and expanded snapshots',
    () async {
      var calls = 0;
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(++calls == 1 ? 'old' : 'fresh', clientVerified: true),
          ],
        ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      expect(
        (await controller.linesForEpisode(_subject, _episode)).single.id,
        'old',
      );
      final refresh = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
        forceRefresh: true,
      );
      expect(refresh.single.id, 'fresh');
      expect(
        (await controller.linesForEpisode(_subject, _episode)).single.id,
        'fresh',
      );
    },
  );

  test(
    'episode fence applies before raw caching, ranking and download',
    () async {
      final good = _line('right', clientVerified: true);
      final wrong = _line(
        'wrong',
        episodeId: _episode.id + 1,
        clientVerified: true,
      );
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            wrong,
            good,
          ],
        ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      expect(await controller.linesForEpisode(_subject, _episode), [good]);
      expect(await controller.linesForEpisode(_subject, _episode), [good]);
      expect(await controller.downloadLinesForEpisode(_subject, _episode), [
        good,
      ]);
      final scan = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .last;
      expect(scan.lines, [good]);
    },
  );

  test(
    'episode refresh retires late probes with a different provider preference',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var reads = 0;
      final fresh = _line(
        'fresh',
        provider: 'zeluna:new',
        clientVerified: true,
      );
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            if (++reads == 1)
              _line(
                'old',
                provider: 'zeluna:old',
                available: false,
                requiresClientProbe: true,
              )
            else
              fresh,
          ],
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              if (line.id == 'old') {
                if (!entered.isCompleted) entered.complete();
                await release.future;
              }
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      final old = controller.linesForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'zeluna:old',
      );
      await entered.future.timeout(const Duration(seconds: 3));
      final result = await controller.linesForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'zeluna:new',
        forceRefresh: true,
      );
      release.complete();
      expect(result, [fresh]);
      expect(await old, isEmpty);
      expect(await controller.linesForEpisode(_subject, _episode), [fresh]);
      expect(reads, 2);
    },
  );

  test(
    'early episode remains discoverable when the catalogue date is late',
    () async {
      final future = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'airdate': '2099-01-03',
      });
      final lookedUp = <int>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) async {
            lookedUp.add(episode.id);
            return [_line('early', clientVerified: true)];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      final lines = await controller.linesForEpisode(_subject, future);
      expect(lookedUp, contains(future.id));
      expect(lines.map((line) => line.id), contains('early'));
    },
  );

  group('private discovery lifetime', () {
    Future<
      (PlaybackDiscoveryController, Completer<void>, Completer<http.Response>)
    >
    start() async {
      FlutterSecureStorage.setMockInitialValues({});
      final blocked = Completer<http.Response>();
      final started = Completer<void>();
      final library = MediaLibraryAdapter(
        createClient: () => MockClient((request) {
          if (!started.isCompleted) started.complete();
          return blocked.future;
        }),
      );
      expect(
        await library.saveLibrary(
          kind: MediaLibraryKind.webdav,
          name: 'Fixture',
          secret: '',
          endpoint: 'https://nas.invalid/',
        ),
        isTrue,
      );
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository.empty(),
        mediaLibrary: library,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'before', contextVersion: 1);
      return (controller, started, blocked);
    }

    test('cancelling the inventory stream does not await the server', () async {
      final (controller, started, blocked) = await start();
      final subscription = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .listen((_) {});
      await started.future;
      var settled = false;
      final pending = subscription.cancel().whenComplete(() => settled = true);
      await Future<void>.delayed(Duration.zero);
      final releasedBeforeResponse = settled;
      blocked.complete(http.Response('', 503));
      await pending;
      expect(releasedBeforeResponse, isTrue);
    });

    for (final mode in ['full', 'warmup', 'interactive']) {
      for (final retire in ['caller', 'account']) {
        test(
          '$mode detaches a blocked library on $retire retirement',
          () async {
            final (controller, started, blocked) = await start();
            final token = RulePlaybackCancellationToken();
            var settled = false;
            final pending = controller
                .linesForEpisodeMode(
                  _subject,
                  _episode,
                  expandAll: mode == 'full',
                  lookupIntent: mode == 'warmup'
                      ? PlaybackLookupIntent.warmup
                      : PlaybackLookupIntent.interactive,
                  cancellationToken: token,
                )
                .whenComplete(() => settled = true);
            await started.future;
            if (retire == 'caller') {
              token.cancel();
            } else {
              _load(controller, accountId: 'after', contextVersion: 1);
            }
            await Future<void>.delayed(Duration.zero);
            final releasedBeforeResponse = settled;
            blocked.complete(http.Response('', 503));
            expect(await pending, isEmpty);
            expect(releasedBeforeResponse, isTrue);
          },
        );
      }
    }
  });
  group('subscription ownership', () {
    test('a live scan publishes the producer error before release', () async {
      final events = <String>[];
      final upstream = StreamController<PlaybackLineLookupUpdate>(
        onCancel: () => events.add('release'),
      );
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository.empty(),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              const [],
          updates: (_, _, {cancellationToken}) => upstream.stream,
        ),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'fixture',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final done = Completer<void>();
      final failure = StateError('producer failed');
      controller
          .lineUpdatesForEpisode(_subject, _episode)
          .listen(
            (_) {},
            onError: (Object error) {
              expect(error, same(failure));
              events.add('error');
            },
            onDone: done.complete,
          );
      upstream.addError(failure);
      await upstream.close();
      await done.future;
      expect(events, ['error', 'release']);
    });

    for (final duringListen in [false, true]) {
      test(
        'subscription teardown waits for its owner (reentrant=$duringListen)',
        () async {
          final caller = RulePlaybackCancellationToken();
          final release = Completer<void>();
          var stops = 0;
          final upstream = StreamController<PlaybackLineLookupUpdate>(
            sync: true,
            onListen: duringListen ? caller.cancel : null,
            onCancel: () {
              stops++;
              return release.future;
            },
          );
          final controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository.empty(),
            rule: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async =>
                  const [],
              updates: (_, _, {cancellationToken}) => upstream.stream,
            ),
          );
          addTearDown(controller.dispose);
          _load(
            controller,
            accountId: 'fixture',
            contextVersion: 1,
            ruleState: _ruleState,
          );
          final subscription = controller
              .lineUpdatesForEpisode(
                _subject,
                _episode,
                cancellationToken: caller,
              )
              .listen((_) {});
          if (!duringListen) {
            subscription.pause();
            expect(upstream.isPaused, isTrue);
            subscription.resume();
            expect(upstream.isPaused, isFalse);
            subscription.pause();
            caller.cancel();
          }
          var settled = false;
          final done = subscription.cancel().whenComplete(() => settled = true);
          await Future<void>.delayed(Duration.zero);
          final returnedEarly = settled;
          release.complete();
          await done;
          await upstream.close();
          expect(stops, 1);
          expect(returnedEarly, isFalse);
        },
      );
    }

    for (final retirement in [
      'caller',
      'account',
      'rules',
      'services',
      'cache',
      'dispose',
    ]) {
      test('paused discovery releases both sources on $retirement', () async {
        final raw = StreamController<PlaybackLineLookupUpdate>(sync: true);
        final caller = RulePlaybackCancellationToken();
        final waiting = Completer<List<PlaybackLine>>();
        final active = <RulePlaybackCancellationToken>[];
        final controller = _controller(
          activeVersion: () => 1,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) {
              active.add(cancellationToken!);
              return waiting.future;
            },
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async =>
                const [],
            updates: (_, _, {cancellationToken}) => raw.stream,
          ),
        );
        addTearDown(controller.dispose);
        _load(
          controller,
          accountId: 'first',
          contextVersion: 1,
          ruleState: _ruleState,
        );
        final sub = controller
            .lineUpdatesForEpisode(
              _subject,
              _episode,
              cancellationToken: caller,
            )
            .listen((_) => fail('retired discovery published a result'));
        await _waitUntil(() => raw.hasListener && active.length == 2);
        sub.pause();
        switch (retirement) {
          case 'caller':
            caller.cancel();
          case 'account':
            _load(controller, accountId: 'second', contextVersion: 1);
          case 'rules':
            controller.applyRuleState(
              const RulePluginState(),
              contextVersion: 1,
            );
          case 'services':
            controller.applyServices(
              const ExternalServiceSettings(),
              contextVersion: 1,
            );
          case 'cache':
            controller.clearCaches();
          case 'dispose':
            controller.dispose();
        }
        await Future<void>.delayed(Duration.zero);
        final retained = raw.hasListener;
        final stopped = active.every((token) => token.isCancelled);
        waiting.complete([_line('late')]);
        sub.resume();
        await sub.cancel();
        await raw.close();
        expect(stopped, isTrue);
        expect(retained, isFalse);
      });
    }
    test(
      'deferred discovery belongs to the account that requested it',
      () async {
        var calls = 0;
        final controller = _controller(
          activeVersion: () => 1,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              calls++;
              return [_line('fixture')];
            },
          ),
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'first', contextVersion: 1);
        final stream = controller.lineUpdatesForEpisode(_subject, _episode);
        expect(calls, 0);
        _load(controller, accountId: 'second', contextVersion: 1);
        final late = await stream.toList();
        expect(calls, 0);
        expect(late, isEmpty);
        expect(
          await controller.lineUpdatesForEpisode(_subject, _episode).toList(),
          isNotEmpty,
        );
      },
    );

    for (final full in [false, true]) {
      test(
        'same-turn cancellation retires the old request (full=$full)',
        () async {
          final stale = Completer<List<PlaybackLine>>();
          final requests = <RulePlaybackCancellationToken>[];
          final controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async {
                requests.add(cancellationToken!);
                if (requests.length == 1) return stale.future;
                return [_line('fresh', clientVerified: true)];
              },
            ),
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'fixture', contextVersion: 1);
          Future<List<PlaybackLine>> start(
            RulePlaybackCancellationToken token,
          ) => controller.linesForEpisodeMode(
            _subject,
            _episode,
            expandAll: full,
            cancellationToken: token,
          );
          final a = RulePlaybackCancellationToken();
          final b = RulePlaybackCancellationToken();
          final results = [start(a), start(b)];
          await _waitUntil(() => requests.isNotEmpty);
          expect(requests, hasLength(1));
          a.cancel();
          expect(requests.single.isCancelled, isFalse);
          b.cancel();
          final retired = requests.single.isCancelled;
          final fresh = start(RulePlaybackCancellationToken());
          stale.complete([_line('abandoned', clientVerified: true)]);
          for (final result in results) {
            expect(await result, isEmpty);
          }
          expect((await fresh).single.id, 'fresh');
          expect(requests, hasLength(2));
          expect(retired, isTrue);
        },
      );

      test(
        'synchronous reentry joins an installed request (full=$full)',
        () async {
          var calls = 0;
          late PlaybackDiscoveryController controller;
          Future<List<PlaybackLine>> start() => controller.linesForEpisodeMode(
            _subject,
            _episode,
            expandAll: full,
          );
          late Future<List<PlaybackLine>> joined;
          controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async {
                if (++calls == 1) joined = start();
                return [_line('current', clientVerified: true)];
              },
            ),
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'fixture', contextVersion: 1);
          for (final rows in await Future.wait([start(), joined])) {
            expect(rows.single.id, 'current');
          }
          expect(calls, 1);
        },
      );
    }

    for (final earlyJoin in [true, false]) {
      test(
        'warmup retains a shared final probe (earlyJoin=$earlyJoin)',
        () async {
          final held = Completer<PlaybackLine>();
          final probes = <RulePlaybackCancellationToken>[];
          final candidate = _line('ready', serverVerified: true);
          final controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async => [
                candidate,
              ],
            ),
            verify:
                (
                  line, {
                  enrichMetadata = true,
                  forceRefresh = false,
                  cancellationToken,
                }) async {
                  probes.add(cancellationToken!);
                  if (probes.length == 1) return held.future;
                  return _verified(line);
                },
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'fixture', contextVersion: 1);
          final a = RulePlaybackCancellationToken();
          final b = RulePlaybackCancellationToken();
          Future<void> start(RulePlaybackCancellationToken token) =>
              controller.prefetchPlaybackForEpisode(
                _subject,
                _episode,
                cancellationToken: token,
              );
          final first = start(a);
          if (!earlyJoin) await _waitUntil(() => probes.isNotEmpty);
          final second = start(b);
          await _waitUntil(() => probes.isNotEmpty);
          a.cancel();
          await first;
          if (earlyJoin) {
            held.complete(_verified(candidate));
          } else {
            expect(probes.first, same(a));
          }
          await second.timeout(const Duration(seconds: 2));
          if (!held.isCompleted) held.complete(candidate);
          expect(b.isCancelled, isFalse);
          expect(probes, hasLength(earlyJoin ? 1 : 2));
          expect(
            controller.prefetchedLineForEpisode(_subject, _episode)?.id,
            'ready',
          );
        },
      );
    }

    test('forced refresh detaches all old scans before callbacks', () async {
      late PlaybackDiscoveryController controller;
      late Future<List<PlaybackLine>> nested;
      final stale = Completer<List<PlaybackLine>>();
      var calls = 0;
      controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) async {
            if (++calls == 1) {
              cancellationToken!.register(() {
                nested = controller.linesForEpisodeMode(
                  _subject,
                  _episodeFor(2),
                  expandAll: true,
                );
              });
              return stale.future;
            }
            return [
              _line(
                'fresh-${episode.id}',
                episodeId: episode.id,
                clientVerified: true,
              ),
            ];
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'fixture', contextVersion: 1);
      final previous = controller.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
      );
      final next = controller.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
        forceRefresh: true,
      );
      stale.complete([_line('old', clientVerified: true)]);
      expect(await previous, isEmpty);
      expect((await next).single.id, 'fresh-${_episode.id}');
      expect((await nested).single.episodeId, _episodeFor(2).id);
      expect(calls, 3);
    });

    for (final cancelFirst in [true, false]) {
      test(
        'warmup detaches one caller only (cancelFirst=$cancelFirst)',
        () async {
          final pending = Completer<List<PlaybackLine>>();
          final requests = <RulePlaybackCancellationToken>[];
          final controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) {
                requests.add(cancellationToken!);
                return pending.future;
              },
            ),
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'fixture', contextVersion: 1);
          final a = RulePlaybackCancellationToken();
          final b = RulePlaybackCancellationToken();
          Future<void> start(RulePlaybackCancellationToken token) =>
              controller.prefetchPlaybackForEpisode(
                _subject,
                _episode,
                cancellationToken: token,
              );
          final first = start(a);
          final second = start(b);
          await _waitUntil(() => requests.isNotEmpty);
          (cancelFirst ? a : b).cancel();
          var released = false;
          unawaited(
            (cancelFirst ? first : second).then((_) => released = true),
          );
          await Future<void>.delayed(Duration.zero);
          final releasedBeforeReply = released;
          final keptAlive = !requests.single.isCancelled;
          pending.complete([_line('ready', clientVerified: true)]);
          await Future.wait([first, second]);
          expect(keptAlive, isTrue);
          expect(releasedBeforeReply, isTrue);
          expect(
            controller.prefetchedLineForEpisode(_subject, _episode)?.id,
            'ready',
          );
          expect(requests, hasLength(1));
        },
      );
    }
  });

  group('reviewed HLS requests', () {
    final subject = AnimeSubject.fromJson({
      'id': 615453,
      'source': 'tmdb:movie',
      'title': 'Test feature',
      'platform': 'Movie',
    });
    final episode = AnimeEpisode.fromJson({
      'id': 1,
      'subjectId': subject.id,
      'number': 1,
    });
    final known = ReviewedHls.byContent(
      'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199',
    )!;
    const url = 'https://media.invalid/cut.m3u8';
    PlaybackLine row(
      String id, {
      String? provider,
      String path = url,
      Map<String, String> headers = const {},
      bool limited = false,
      int? slot,
    }) => _line(
      id,
      provider: provider ?? id,
      episodeId: slot ?? episode.id,
      url: path,
      headers: headers,
      publicHttpOnly: limited,
      clientVerified: true,
    );
    final wrong = row('first').withEvidence(reviewedHls: known);
    final alias = row('alias');
    final good = row('other', path: 'https://media.invalid/other.m3u8');
    final active = row('current', path: 'https://media.invalid/current.m3u8');
    PlaybackLineController policy([String? key]) {
      final c = PlaybackLineController(
        catalogMovie: true,
        catalogKey: key ?? subject.identityKey,
      )..preferredProviderId = alias.providerId;
      addTearDown(c.dispose);
      return c;
    }

    PlaybackDiscoveryController discover(
      List<PlaybackLine> Function(bool full) list, {
      PlaybackLineVerifier? verify,
    }) {
      final c = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              list(expandAll),
        ),
        activeVersion: () => 1,
        verify: verify,
      );
      addTearDown(c.dispose);
      _load(c, accountId: 'fixture', contextVersion: 1);
      return c;
    }

    test('relabeling a request cannot restore automatic access', () {
      final decisions = policy();
      for (final rows in [
        [wrong, alias, good],
        [alias, good, wrong],
      ]) {
        expect(decisions.preferredPlayableLine(rows), same(good));
        expect(
          decisions.nextPlayableLine(currentLine: active, lines: rows),
          same(good),
        );
        expect(
          decisions.preparedRoutes(rows, episode.id, recentlyDecoded: alias),
          [good],
        );
        expect(
          automaticDownloadCandidates(
            rows.reversed,
            subject: subject,
            episode: episode,
            now: DateTime.utc(2026),
          ),
          [good],
        );
      }
      expect(alias.reviewedHls, isNull);
      expect(decisions.preferredPlayableLine([alias]), same(alias));
      final other = policy('tmdb:movie:568160');
      expect(other.preferredPlayableLine([wrong]), same(wrong));
      for (final different in [
        row('query', path: '$url?cut=2'),
        row('headers', headers: const {'Accept': 'video/*'}),
        row('scope', limited: true),
        row('episode', slot: episode.id + 1),
      ]) {
        expect(
          decisions.preferredPlayableLine([wrong, different]),
          same(different),
        );
      }
    });

    test('only new content can clear a finding', () {
      final decisions = policy();
      final duplicate = row('duplicate', provider: wrong.providerId);
      final merged = mergePlaybackLines([duplicate, wrong]);
      expect(merged.single.id, duplicate.id);
      expect(decisions.preferredPlayableLine(merged), isNull);
      PlaybackLine refresh(PlaybackLine row) => mergePlaybackLineSnapshot(
        currentLines: [wrong],
        snapshotLines: [row],
        authoritative: true,
      ).single;
      expect(refresh(row('first')).reviewedHls, same(known));
      final expired = wrong.withEvidence(
        reviewedHls: known.until(DateTime.utc(2000)),
      );
      expect(decisions.preferredPlayableLine([expired, wrong]), isNull);
      final listed = mergePlaybackLines([wrong, alias]);
      final alternate = row(
        'first',
      ).withEvidence(reviewedHls: ReviewedHls.other);
      expect(decisions.preferredPlayableLine([wrong, alternate]), isNull);
      expect(
        mergePlaybackLineSnapshot(
          currentLines: listed,
          snapshotLines: [alternate],
          authoritative: true,
        ).single.reviewedHls,
        same(ReviewedHls.other),
      );
      final selected = wrong.withEvidence(
        outcome: ClientProbeOutcome.passed,
        adaptive: true,
        replaceRendition: true,
      );
      expect(refresh(selected).reviewedHls, isNull);
      for (final complete in [true, false]) {
        final changed = mergePlaybackLineSnapshot(
          currentLines: listed,
          snapshotLines: [selected],
          authoritative: complete,
        );
        expect(decisions.preferredPlayableLine(changed)?.id, selected.id);
      }
      final unconfirmed = _line(
        'raw',
        url: url,
        episodeId: episode.id,
        serverVerified: true,
      ).withEvidence(adaptive: true);
      expect(decisions.preferredPlayableLine([wrong, unconfirmed]), isNull);
      final foreign = row('foreign', slot: 3).withEvidence(reviewedHls: known);
      expect(
        mergePlaybackLineMediaMetadata(
          current: alias,
          metadata: foreign,
        ).reviewedHls,
        isNull,
      );
      expect(
        mergePlaybackLineMediaMetadata(
          current: wrong,
          metadata: foreign.withEvidence(isLive: true),
        ).reviewedHls,
        same(known),
      );
    });

    test('duplicates cannot claim warmup and backup slots', () async {
      final controller = discover((_) => [wrong, alias, good]);
      final backup = await controller.prepareSingleBackupForEpisode(
        subject,
        episode,
        currentLine: active,
      );
      final decisions = policy();
      expect(
        decisions.nextPlayableLine(currentLine: active, lines: backup),
        same(good),
      );
      await controller.prefetchPlaybackForEpisode(subject, episode);
      expect(controller.prefetchedLineForEpisode(subject, episode), same(good));
      expect(
        controller.prefetchedWarmupBundleForEpisode(subject, episode)?.allLines,
        [good],
      );
    });
    test('a wrong stream cannot win a probe race', () async {
      for (final backup in [false, true]) {
        final tried = <String>[];
        final candidates = [
          for (final row in [wrong, good])
            _line(
              row.id,
              url: row.url,
              episodeId: episode.id,
              available: false,
              requiresClientProbe: true,
            ),
        ];
        final controller = discover(
          (_) => candidates,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                tried.add(line.id);
                if (line.id == good.id) {
                  await Future<void>.delayed(Duration.zero);
                }
                return line.withEvidence(
                  outcome: ClientProbeOutcome.passed,
                  reviewedHls: line.id == wrong.id ? known : null,
                );
              },
        );
        final rows = backup
            ? await controller.prepareSingleBackupForEpisode(
                subject,
                episode,
                currentLine: active,
              )
            : await controller.linesForEpisode(subject, episode);
        final decisions = policy();
        expect(
          decisions.nextPlayableLine(currentLine: active, lines: rows)?.id,
          good.id,
        );
        expect(tried, [wrong.id, good.id]);
      }
    });
    test('quick and full refresh work in either order', () async {
      for (final firstFull in [true, false]) {
        final controller = discover((full) => [full ? wrong : alias, good]);
        if (!firstFull) {
          await controller.prefetchPlaybackForEpisode(subject, episode);
        }
        await controller.linesForEpisodeMode(
          subject,
          episode,
          expandAll: true,
          forceRefresh: true,
        );
        if (firstFull) {
          await controller.prefetchPlaybackForEpisode(subject, episode);
        }
        expect(
          controller
              .prefetchedWarmupBundleForEpisode(subject, episode)
              ?.allLines,
          [good],
        );
        expect(
          controller.prefetchedLineForEpisode(subject, episode),
          same(good),
        );
      }
    });
    test('live and VOD checks cannot authorize one another', () {
      final live = row('first').withEvidence(isLive: true);
      PlaybackLine merge(PlaybackLine before, PlaybackLine after) =>
          mergePlaybackLineSnapshot(
            currentLines: [before],
            snapshotLines: [after],
            authoritative: true,
          ).single;
      final pending = _line(
        'first',
        provider: 'first',
        episodeId: episode.id,
        url: url,
        available: false,
        requiresClientProbe: true,
      );
      final server = _line(
        'first',
        provider: 'first',
        episodeId: episode.id,
        url: url,
        serverVerified: true,
      ).withEvidence(reviewedHls: ReviewedHls.other);
      for (final next in [
        merge(live, pending.withEvidence(reviewedHls: ReviewedHls.other)),
        merge(live, server),
        merge(wrong, pending.withEvidence(isLive: true)),
      ]) {
        expect(next.clientVerified, isFalse);
        expect(next.requiresClientProbe, isTrue);
        expect(
          automaticDownloadCandidates(
            [next],
            subject: subject,
            episode: episode,
            now: DateTime.utc(2026),
          ),
          isEmpty,
        );
      }
      final measured = server.withEvidence(
        outcome: ClientProbeOutcome.passed,
        vodSeconds: 6500,
      );
      expect(merge(live, measured), same(measured));
      expect(
        mergePlaybackLineMediaMetadata(current: live, metadata: measured),
        same(live),
      );
    });

    test('only an actual device choice separates an adaptive child', () {
      final decisions = policy();
      final hint = _line(
        'hint',
        url: url,
        episodeId: episode.id,
        serverVerified: true,
      ).withEvidence(adaptive: true);
      PlaybackLine choose() => hint.withEvidence(
        outcome: ClientProbeOutcome.passed,
        replaceRendition: true,
        adaptive: true,
      );
      final chosen = choose();
      final receipt = chosen.probeReceipt;
      final displayed = chosen.withEvidence(videoHeight: 720);
      expect(displayed.probeReceipt, same(receipt));
      expect(
        decisions.preferredPlayableLine([wrong, displayed]),
        same(displayed),
      );
      expect(choose().probeReceipt, isNot(same(receipt)));
      for (final row in [
        hint.withEvidence(outcome: ClientProbeOutcome.passed),
        chosen.withEvidence(outcome: ClientProbeOutcome.passed),
        chosen.withEvidence(replaceRendition: true),
        chosen.withEvidence(cacheState: 'stale'),
        chosen.withEvidence(format: 'MP4'),
        chosen.withEvidence(expiresAt: DateTime.utc(2100)),
      ]) {
        expect(row.probeReceipt, isNot(same(receipt)));
        expect(decisions.preferredPlayableLine([wrong, row]), isNull);
      }
    });

    test('recent replay checks only current, scoped evidence', () async {
      var calls = 0;
      final controller = discover((_) {
        calls++;
        return [wrong];
      });
      await controller.linesForEpisode(subject, episode);
      expect(controller.allowsRecentRoute(subject, episode, alias), isFalse);
      expect(controller.allowsRecentRoute(subject, episode, good), isTrue);
      expect(
        controller.allowsRecentRoute(
          subject,
          episode,
          row('signed', headers: const {'Accept': 'video/*'}),
        ),
        isTrue,
      );
      expect(
        controller.allowsRecentRoute(subject, episode, row('other', slot: 2)),
        isTrue,
      );
      expect(controller.allowsRecentRoute(_subject, episode, alias), isTrue);
      _load(controller, accountId: 'changed', contextVersion: 1);
      expect(controller.allowsRecentRoute(subject, episode, alias), isTrue);
      expect(calls, 1);
    });
  });

  test('two verified feature cuts cannot crowd out the next episode', () async {
    final checked = <String>[];
    final pending = Completer<List<PlaybackLine>>();
    PlaybackLine cut(String id, double seconds) => _line(
      id,
      provider: id,
      serverVerified: true,
      animeMirror: true,
      url: 'https://a.byteimg.com/$id.m3u8',
    ).withEvidence(catalogRuntime: '00:20:26', vodSeconds: seconds);
    final rows = [
      cut('long-a', 6739),
      cut('long-b', 6739),
      cut('episode', 1227),
    ];
    final controller = _controller(
      activeVersion: () => 1,
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => rows,
      ),
      rule: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) => pending.future,
      ),
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            checked.add(line.id);
            return line.withEvidence(outcome: ClientProbeOutcome.passed);
          },
    );
    addTearDown(controller.dispose);
    addTearDown(() => pending.complete([]));
    _load(
      controller,
      accountId: 'a',
      contextVersion: 1,
      ruleState: const RulePluginState(enabledIds: {'slow'}),
    );
    await controller
        .prefetchPlaybackForEpisode(
          _subject,
          _episode,
          preferredProviderId: 'long-a',
        )
        .timeout(const Duration(seconds: 2));
    final warmup = controller.prefetchedWarmupBundleForEpisode(
      _subject,
      _episode,
    );
    expect(checked, ['episode']);
    expect(warmup?.allLines.map((line) => line.id), ['episode']);
    expect(
      controller
          .prefetchedLineForEpisode(
            _subject,
            _episode,
            preferredProviderId: 'long-a',
          )
          ?.id,
      'episode',
    );
    expect(rows.every((line) => line.available), isTrue);
  });

  group('a provisional cold-start route belongs to one confirmed snapshot', () {
    const candidate = <String, Object>{
      'provider_id': 'crawler.anich',
      'source': 'anich',
      'line_id': 'shared',
      'tag': '源C-3',
      'url': 'https://a.byteimg.com/early.mp4',
      'format': 'mp4',
      'status': 'client_probe_required',
      'early_probe': true,
      'quick': true,
      'available': false,
      'discovery_pending': true,
    };
    test(
      'another reader filling the cache cannot confirm a pending route',
      () async {
        late final PlaybackDiscoveryController controller;
        final cursors = <String?>[];
        final backend = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example',
          client: MockClient((request) async {
            if (!request.url.path.contains('/playback/')) {
              return http.Response('[]', 200);
            }
            final query = request.url.queryParameters;
            if (query['early_probe'] == null) {
              return http.Response(
                jsonEncode([
                  {
                    'url': 'https://cdn.example/final.mp4',
                    'source': 'other',
                    'available': true,
                    'status': 'server_verified',
                    'format': 'mp4',
                  },
                ]),
                200,
              );
            }
            cursors.add(query['progress_since']);
            if (cursors.length == 1) {
              // A non-opted-in reader gets a terminal result before our first
              // provisional snapshot arrives. It has no authority to revoke it.
              final sibling = await controller.linesForEpisodeMode(
                _subject,
                _episode,
                expandAll: true,
              );
              expect(sibling.single.url, endsWith('final.mp4'));
            }
            return http.Response.bytes(
              utf8.encode(jsonEncode(cursors.length == 1 ? [candidate] : [])),
              200,
              headers: {
                if (cursors.length == 1) 'x-zeluna-discovery': 'pending',
                'x-zeluna-progress': '${cursors.length}',
                'x-zeluna-early-probe': 'snapshot',
              },
            );
          }),
        );
        addTearDown(backend.dispose);
        controller = _controller(
          backend: backend,
          activeVersion: () => 1,
          backendFullRefreshAttempts: 2,
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final token = RulePlaybackCancellationToken();
        await controller.linesForEpisodeMode(
          _subject,
          _episode,
          cancellationToken: token,
        );
        final updates = await controller
            .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
            .toList();
        expect(cursors, ['0', '1']);
        expect(
          updates.expand((u) => u.withdrawn).single.url,
          endsWith('early.mp4'),
        );
        expect(updates.last.lines, isEmpty);
        expect(updates.last.timedOut, isFalse);
      },
    );

    for (final change in [
      'empty',
      'late',
      'server',
      'device',
      'replacement',
      'unavailable',
      'header',
      'badbody',
      'expired',
    ]) {
      test('device check and removal on $change', () async {
        final second = Completer<void>();
        final hold = Completer<void>();
        var cancelled = false;
        final polls = <String?>[];
        final optIn = <String?>[];
        final checks = <PlaybackLine>[];
        final updates = <PlaybackLineLookupUpdate>[];
        final backend = ZelunaBackendPlaybackRepository(
          baseUrl: 'https://backend.example',
          client: MockClient((request) async {
            final q = request.url.queryParameters;
            optIn.add(q['early_probe']);
            if (!request.url.path.contains('/playback/')) {
              return http.Response('[]', 200);
            }
            polls.add(q['progress_since']);
            final first = polls.length == 1;
            if (!first) await second.future;
            final finalRow = Map.of(candidate)
              ..remove('early_probe')
              ..remove('quick')
              ..remove('discovery_pending');
            final promoted = {
              ...finalRow,
              'status': 'server_verified',
              'available': true,
            };
            final rows = switch (change) {
              'empty' || 'late' || 'header' => [],
              'device' => [finalRow],
              'server' => [promoted],
              'replacement' => [
                {...promoted, 'url': 'https://a.byteimg.com/final.mp4'},
              ],
              'expired' => [
                {...promoted, 'expires_at': 1},
              ],
              _ => [
                {...finalRow, 'status': 'unavailable'},
              ],
            };
            return http.Response.bytes(
              utf8.encode(
                !first && change == 'badbody'
                    ? '{}'
                    : jsonEncode(first ? [candidate] : rows),
              ),
              200,
              headers: {
                if (first) 'x-zeluna-discovery': 'pending',
                if (first || change != 'header')
                  'x-zeluna-early-probe': 'snapshot',
                'x-zeluna-progress': '${polls.length}',
              },
            );
          }),
        );
        final controller = _controller(
          backend: backend,
          activeVersion: () => 1,
          backendFullRefreshAttempts: 2,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                checks.add(line);
                if (change == 'late') {
                  cancellationToken?.register(() => cancelled = true);
                  await hold.future;
                }
                return line.withEvidence(outcome: ClientProbeOutcome.passed);
              },
        );
        addTearDown(backend.dispose);
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final token = RulePlaybackCancellationToken();
        await controller.linesForEpisodeMode(
          _subject,
          _episode,
          cancellationToken: token,
        );
        final stream = controller.lineUpdatesForEpisode(
          _subject,
          _episode,
          cancellationToken: token,
        );
        final done = stream.listen(updates.add).asFuture<void>();
        await _waitUntil(
          () =>
              polls.length == 2 &&
              checks.isNotEmpty &&
              updates.isNotEmpty &&
              (change == 'late' ||
                  updates.last.lines.any((l) => l.clientVerified)),
        );
        final early = updates.last.lines;
        second.complete();
        await Future<void>.delayed(Duration.zero);
        final released = cancelled;
        hold.complete();
        await done;
        if (change == 'late') {
          expect(
            released,
            isTrue,
            reason: 'Retire a pending transfer before it completes',
          );
        }
        expect(polls, ['0', '1']);
        expect(early.single.available, change != 'late');
        expect(checks.first.publicHttpOnly, isTrue);
        expect(checks.first.serverVerified, isFalse);
        expect(checks.first.available, isFalse);
        expect(checks.first.animeMirror, isTrue);
        expect(checks.first.providerName, '源C-3');
        final end = updates.last.lines;
        final withdrawn = updates.expand((u) => u.withdrawn);
        if ([
          'empty',
          'late',
          'replacement',
          'unavailable',
          'expired',
        ].contains(change)) {
          expect(withdrawn.single.url, endsWith('early.mp4'));
        } else {
          expect(withdrawn, isEmpty);
        }
        if (['empty', 'late', 'expired'].contains(change)) {
          expect(end, isEmpty);
        } else if (change == 'unavailable') {
          expect(
            end.where((l) => l.available || l.requiresClientProbe),
            isEmpty,
          );
        } else if (change == 'replacement') {
          expect(end.single.url, endsWith('final.mp4'));
        } else {
          expect(
            end.single.clientVerified,
            isTrue,
            reason: 'do not discard local evidence',
          );
          expect(checks, hasLength(1));
        }
        expect(optIn, [null, '1', '1']);
      });
    }
  });
  test(
    'progress cursors follow pending empty pages and restart with the account scope',
    () async {
      final cursors = <String?>[];
      var version = 1;
      final backend = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example',
        client: MockClient((request) async {
          if (!request.url.path.contains('/playback/')) {
            expect(
              request.url.queryParameters,
              isNot(contains('progress_since')),
            );
            return http.Response('[]', 200);
          }
          cursors.add(request.url.queryParameters['progress_since']);
          final step = (cursors.length - 1) % 3;
          return http.Response(
            jsonEncode([
              if (step > 0)
                {
                  'url': 'https://cdn.example/episode.mp4',
                  'source': 'one',
                  'available': true,
                  'status': 'server_verified',
                  'format': 'mp4',
                },
            ]),
            200,
            headers: {
              if (step != 2) 'x-zeluna-discovery': 'pending',
              'x-zeluna-progress': ['4', '9', '11'][step],
            },
          );
        }),
      );
      addTearDown(backend.dispose);
      final controller = _controller(
        backend: backend,
        activeVersion: () => version,
      );
      addTearDown(controller.dispose);
      for (version = 1; version <= 2; version++) {
        _load(
          controller,
          accountId: 'account-$version',
          contextVersion: version,
        );
        final updates = await controller
            .lineUpdatesForEpisode(_subject, _episode)
            .toList();
        expect(updates.last.timedOut, isFalse);
        expect(updates.last.lines.single.available, isTrue);
      }
      expect(cursors, ['0', '4', '9', '0', '4', '9']);
    },
  );
  group('episode lookup identity', () {
    final second = AnimeEpisode.fromJson({
      ...(_episode.toJson()..remove('stableKey')),
      'seasonNumber': 2,
      'seasonEpisodeNumber': 1,
    });
    late PlaybackDiscoveryController controller;
    late List<AnimeEpisode> calls;
    setUp(() {
      calls = [];
      controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) async {
            calls.add(episode);
            return [
              _line('candidate-${calls.length}', provider: 'aggregate.maccms'),
            ];
          },
        ),
      );
      _load(controller, accountId: 'account-a', contextVersion: 1);
    });
    tearDown(() => controller.dispose());

    void history(AnimeEpisode episode) => controller.updateHistory([
      LibraryEntry(
        subject: _subject,
        episode: episode,
        updatedAt: DateTime.utc(2026),
      ),
    ], contextVersion: 1);

    test(
      'same ID with new season metadata invalidates a cached route',
      () async {
        await controller.linesForEpisodeMode(_subject, _episode);
        await controller.linesForEpisodeMode(_subject, second);
        await controller.linesForEpisodeMode(_subject, second);
        expect(calls, [_episode, second]);
      },
    );
    test(
      'prefetch uses the richer episode object from the current catalog',
      () async {
        history(_episode);
        controller.prefetchPlayback(_subject, [second]);
        await _waitUntil(() => calls.isNotEmpty);
        expect(calls.single, same(second));
      },
    );
    test(
      'a gap in the catalog never redirects a history prefetch to episode one',
      () async {
        history(
          AnimeEpisode.fromJson({
            ...(_episode.toJson()..remove('stableKey')),
            'id': 9,
            'number': 9,
          }),
        );
        controller.prefetchPlayback(_subject, [_episode]);
        await Future<void>.delayed(Duration.zero);
        expect(calls, isEmpty);
      },
    );
  });
  for (final host in ['play.modujx16.test', 'cdn.ryplay9.test']) {
    test('quick video lookup checks rules before accepting $host', () async {
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'source': 'tmdb:movie:7',
        'platform': '电影',
      });
      final risky = _line(
        'early',
        url: 'https://$host/index.m3u8',
        serverVerified: true,
      );
      final normal = _line('normal', provider: _rule.id, clientVerified: true);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            risky,
          ],
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            normal,
          ],
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final lines = await controller.linesForEpisodeMode(movie, _episode);
      expect(lines.map((line) => line.id), ['normal', 'early']);
    });
  }

  for (final (pending, preferred) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    test('unconfirmed server mirror does not suppress the ordinary rule '
        '(pending=$pending preferred=$preferred)', () async {
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'source': 'tmdb:movie:7',
        'platform': '电影',
      });
      final backend = Completer<List<PlaybackLine>>();
      final unchecked = _line(
        'unchecked',
        serverVerified: true,
        requiresClientProbe: pending,
        cacheState: pending ? 'partial' : 'stale',
      );
      final mirrors = [
        unchecked,
        _line(
          'captioned',
          serverVerified: true,
          url: 'https://play.modujx16.test/index.m3u8',
        ),
      ];
      final verification = Completer<PlaybackLine>();
      final controller = _controller(
        interactivePreferredHeadStart: const Duration(milliseconds: 10),
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              pending ? backend.future : mirrors,
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            if (pending) {
              backend.complete(mirrors);
              await Future<void>.delayed(Duration.zero);
            }
            return [
              _line('ordinary', provider: _rule.id, clientVerified: true),
            ];
          },
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) => verification.future,
        activeVersion: () => 1,
      );
      addTearDown(() {
        verification.complete(_verified(unchecked));
        controller.dispose();
      });
      _load(
        controller,
        accountId: 'a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final lines = await controller.linesForEpisodeMode(
        movie,
        _episode,
        preferredProviderId: preferred ? unchecked.providerId : null,
      );
      expect(lines.map((line) => line.id), contains('ordinary'));
    });
  }

  test(
    'two flagged rules cannot cancel a pending normal video server',
    () async {
      final video = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'source': 'tmdb:tv:7',
        'platform': '电视剧',
      });
      final backend = Completer<List<PlaybackLine>>();
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) =>
              backend.future,
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            Timer.run(
              () => backend.complete([_line('ordinary', serverVerified: true)]),
            );
            return [
              for (final id in ['one', 'two'])
                _line(
                  id,
                  provider: _rule.id,
                  url: 'https://play.modujx16.test/$id.m3u8',
                  clientVerified: true,
                ),
            ];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final lines = await controller.linesForEpisodeMode(video, _episode);
      expect(lines.first.id, 'ordinary');
      expect(lines.map((line) => line.id), containsAll(['one', 'two']));
    },
  );

  for (final animated in [true, false]) {
    for (final path in ['parallel', 'cached', 'warmup']) {
      test(
        'correcting film animation isolates $path routes (was $animated)',
        () async {
          final before = _subject.copyWith(
            source: 'tmdb:movie:7',
            animation: animated,
          );
          final after = before.copyWith(animation: !animated);
          expect(after.identityKey, before.identityKey);
          final first = Completer<void>();
          var calls = 0;
          final controller = _controller(
            activeVersion: () => 1,
            backend: _FakePlaybackRepository(
              load:
                  (subject, _, {required expandAll, cancellationToken}) async {
                    if (++calls == 1 && path == 'parallel') await first.future;
                    final primary = subject.animation!;
                    return [
                      _line(
                        primary ? 'primary' : 'ordinary',
                        clientVerified: true,
                        animeMirror: primary,
                        provider: primary ? '源C' : 'standard',
                        url: primary
                            ? 'https://a.byteimg.com/7.mp4'
                            : 'https://example.org/7.mp4',
                        format: 'mp4',
                      ),
                    ];
                  },
            ),
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'A', contextVersion: 1);
          Future<List<PlaybackLine>> lookup(AnimeSubject s) =>
              controller.linesForEpisode(s, _episode);
          if (path == 'parallel') {
            final a = lookup(before);
            final b = lookup(after);
            first.complete();
            expect((await a).single.animeMirror, animated);
            expect((await b).single.animeMirror, !animated);
          } else {
            if (path == 'warmup') {
              await controller.prefetchPlaybackForEpisode(before, _episode);
              expect(
                controller.prefetchedWarmupBundleForEpisode(after, _episode),
                isNull,
              );
            } else {
              await lookup(before);
            }
            expect(
              controller
                  .prefetchedLineForEpisode(before, _episode)
                  ?.animeMirror,
              animated,
            );
            expect(
              controller.prefetchedLineForEpisode(after, _episode),
              isNull,
            );
            expect((await lookup(after)).single.animeMirror, !animated);
          }
          await lookup(after.copyWith(summary: 'Unrelated metadata'));
          expect(calls, 2);
        },
      );
    }
  }

  for (final movie in [false, true]) {
    for (final path in ['cached', 'autonext', 'reopen', 'interrupted']) {
      test(
        'a saved fallback cannot bypass a ready animation source ($path, film=$movie)',
        () async {
          final subject = movie
              ? _subject.copyWith(
                  source: 'tmdb:movie:615453',
                  categories: const [AnimeCategory(name: '动画')],
                )
              : _subject;
          final saved = _line(
            'ordinary',
            provider: 'zeluna:saved',
            clientVerified: true,
          );
          final primary = _line(
            'domestic',
            provider: '源D',
            animeMirror: true,
            format: 'mp4',
            clientVerified: true,
            url: 'https://a.byteimg.com/m.mp4',
          );
          final controller = _controller(
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async => [
                saved,
                primary,
              ],
            ),
            activeVersion: () => 1,
          );
          addTearDown(controller.dispose);
          final ranker = LocalRouteRanker.instance;
          addTearDown(ranker.resetForTesting);
          _load(controller, accountId: 'account-a', contextVersion: 1);
          if (path == 'cached') {
            await controller.linesForEpisode(subject, _episode);
          } else {
            await controller.prefetchPlaybackForEpisode(
              subject,
              _episode,
              preferredProviderId: saved.providerId,
            );
          }
          if (path == 'autonext') {
            final bundle = controller.prefetchedWarmupBundleForEpisode(
              subject,
              _episode,
            );
            expect(bundle?.primary.id, primary.id);
            expect(bundle?.fallback?.id, saved.id);
            return;
          }
          if (path == 'interrupted') ranker.recordInterruption(primary);
          final row = controller.prefetchedLineForEpisode(
            subject,
            _episode,
            preferredProviderId: saved.providerId,
          );
          expect(row?.id, path == 'interrupted' ? saved.id : primary.id);
        },
      );
    }
  }

  test(
    'feedback overrides provider memory during discovery and after warmup',
    () async {
      final bad = _line('bad', provider: 'rule:latest', clientVerified: true);
      final good = _line('good', provider: 'rule:other', clientVerified: true);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            bad,
            good,
          ],
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      addTearDown(LocalRouteRanker.instance.resetForTesting);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      await controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        preferredProviderId: bad.providerId,
      );
      expect(
        controller.prefetchedLineForEpisode(_subject, _episode)?.id,
        bad.id,
      );
      LocalRouteRanker.instance.markLineAsAd(bad);
      expect(
        controller
            .prefetchedLineForEpisode(
              _subject,
              _episode,
              preferredProviderId: bad.providerId,
            )
            ?.id,
        good.id,
      );
      final inventory = await controller.linesForEpisode(
        _subject,
        _episode,
        preferredProviderId: bad.providerId,
      );
      expect(inventory.first.id, good.id);
    },
  );

  test(
    'single backup skips duplicate requests and checks lower risk media first',
    () async {
      final current = _line('main', clientVerified: true);
      final mirror = _line(
        'mirror',
        url: current.url,
        available: false,
        requiresClientProbe: true,
      );
      final other = _line(
        'other',
        url: current.url,
        headers: const {'Referer': 'https://other.example/'},
        available: false,
        requiresClientProbe: true,
      );
      final flagged = _line(
        'flagged',
        provider: 'HG资源',
        url: 'https://shared.example/api/v3/playlist/one',
        available: false,
        requiresClientProbe: true,
      );
      final attempts = <String>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            mirror,
            flagged,
            other,
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              attempts.add(line.id);
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final result = await controller.prepareSingleBackupForEpisode(
        _subject,
        _episode,
        currentLine: current,
      );
      expect(attempts, ['other']);
      expect(result.singleWhere((line) => line.available).id, 'other');
    },
  );

  test('a backup probe can reveal a caption host behind a redirect', () async {
    final checked = await probeSinglePlaybackBackupSequentially(
      [
        _line('gateway'),
        _line('mirror', url: 'https://v.bfvvs.example/second.m3u8'),
        _line('alternative'),
        _line('unused'),
      ],
      verify: (line) async => line.id == 'gateway'
          ? _line(
              line.id,
              url: 'https://v.bfvvs.example/first.m3u8',
              clientVerified: true,
            )
          : _verified(line),
    );
    expect(checked.map((line) => line.id), ['gateway', 'alternative']);
  });

  test(
    'a partial snapshot with only risky backups gets one follow-up',
    () async {
      var polls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(
              'risky',
              url: 'https://video.bfvvs.example/a.m3u8',
              serverVerified: true,
              cacheState: 'partial',
            ),
            if (++polls == 2) _line('later', serverVerified: true),
          ],
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'a', contextVersion: 1);
      final lines = await controller.prepareSingleBackupForEpisode(
        _subject,
        _episode,
        currentLine: _line('playing'),
      );
      expect(polls, 2);
      expect(lines.map((line) => line.id), contains('later'));
    },
  );

  group('backup from an enabled community rule', () {
    final current = _line(
      'current',
      provider: 'rule:current',
      clientVerified: true,
    );
    final spare = _line('new', provider: 'rule:new', clientVerified: true);
    const sources = RulePluginState(enabledIds: {'rule:current', 'rule:new'});
    late _FakePreferredPlaybackRepository rules;
    PlaybackDiscoveryController setup({
      required Future<List<PlaybackLine>> Function() backend,
      required Future<List<PlaybackLine>> Function(
        RulePlaybackCancellationToken?,
      )
      alternate,
      RulePluginState state = sources,
      String? activeProvider,
    }) {
      rules = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async =>
            throw StateError('no full scan'),
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async => throw StateError('no repeat'),
        loadFallback: (_, _, {required excludedProviderId, cancellationToken}) {
          expect(excludedProviderId, activeProvider ?? current.providerId);
          return alternate(cancellationToken);
        },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) => backend(),
        ),
        rule: rules,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'a', contextVersion: 1, ruleState: state);
      return controller;
    }

    test(
      'a flagged server line may also need a verified rule backup',
      () async {
        final playing = _line(
          'playing',
          provider: 'crawler.animeko',
          url: 'https://video.bfvvs.example/a.m3u8',
          clientVerified: true,
        );
        final controller = setup(
          backend: () async => [playing],
          alternate: (_) async => [spare],
          activeProvider: playing.providerId,
        );
        final result = await controller.prepareSingleBackupForEpisode(
          _subject,
          _episode,
          currentLine: playing,
        );
        expect(result.single.id, spare.id);
        expect(rules.fallbackForceRefreshCalls, [false]);
      },
    );

    test('a silent server cannot hold up a verified rule backup', () async {
      final pending = Completer<List<PlaybackLine>>();
      final controller = setup(
        backend: () => pending.future,
        alternate: (_) async => [spare],
      );
      try {
        final lines = await controller
            .prepareSingleBackupForEpisode(
              _subject,
              _episode,
              currentLine: current,
            )
            .timeout(const Duration(seconds: 3));
        expect(lines.single.id, spare.id);
        expect(rules.fallbackForceRefreshCalls, [false]);
      } finally {
        pending.complete([]);
      }
    });

    test(
      'filters ad, stale, wrong episode and duplicate rule results',
      () async {
        final flagged = _line(
          'flagged',
          provider: 'rule:new',
          clientVerified: true,
          url: 'https://v.bfvvs.example/playlist.m3u8',
        );
        final controller = setup(
          backend: () async => [current],
          alternate: (_) async => [
            _line(
              'alias',
              provider: 'rule:new',
              url: current.url,
              clientVerified: true,
            ),
            _line(
              'wrong',
              provider: 'rule:new',
              episodeId: 9999,
              clientVerified: true,
            ),
            _line('unchecked', provider: 'rule:new'),
            _line(
              'expired',
              provider: 'rule:new',
              expiresAt: DateTime(2000),
              clientVerified: true,
            ),
            flagged,
            spare,
          ],
        );
        final lines = await controller.prepareSingleBackupForEpisode(
          _subject,
          _episode,
          currentLine: current,
        );
        expect(lines.map((line) => line.id), contains(spare.id));
        expect(
          lines.where((line) => line != current && line != spare),
          isEmpty,
        );
      },
    );

    test(
      'no extra rule lookup after a usable server reply or opt-out',
      () async {
        for (final enabled in [true, false]) {
          final controller = setup(
            backend: () async => enabled ? [spare] : [],
            alternate: (_) async => [spare],
            state: enabled ? sources : const RulePluginState(),
          );
          final lines = await controller.prepareSingleBackupForEpisode(
            _subject,
            _episode,
            currentLine: current,
          );
          expect(lines.length, enabled ? 1 : 0);
          expect(rules.fallbackForceRefreshCalls, isEmpty);
        }
      },
    );

    test('cancelling an episode releases a late alternate', () async {
      final waiting = Completer<List<PlaybackLine>>();
      final started = Completer<RulePlaybackCancellationToken?>();
      final parent = RulePlaybackCancellationToken();
      final controller = setup(
        backend: () async => [],
        alternate: (token) {
          started.complete(token);
          return waiting.future;
        },
      );
      final lookup = controller.prepareSingleBackupForEpisode(
        _subject,
        _episode,
        currentLine: current,
        cancellationToken: parent,
      );
      final token = await started.future.timeout(const Duration(seconds: 2));
      parent.cancel();
      expect(await lookup.timeout(const Duration(seconds: 1)), isEmpty);
      expect(token?.isCancelled, isTrue);
      waiting.complete([spare]);
    });
  });

  test(
    'single backup collects a later verified route from a partial scan',
    () async {
      var polls = 0;
      final attempts = <String>[];
      final current = _line('playing', clientVerified: true);
      final blocked = _line(
        'blocked',
        available: false,
        requiresClientProbe: true,
        cacheState: 'partial',
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            expect(expandAll, isTrue);
            polls++;
            return [
              current,
              blocked,
              if (polls > 1)
                _line('ready', serverVerified: true, cacheState: 'partial'),
            ];
          },
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              attempts.add(line.id);
              return line;
            },
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final lines = await controller.prepareSingleBackupForEpisode(
        _subject,
        _episode,
        currentLine: current,
      );
      expect(polls, 2);
      expect(attempts, ['blocked']);
      expect(lines.singleWhere((l) => l.id == 'ready').available, isTrue);
      expect(controller.cachedBackendEntries, 0);
    },
  );

  test('single backup shares its probe cap across partial replies', () async {
    var polls = 0;
    final attempts = <String>[];
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async {
          polls++;
          return [
            for (var n = 0; n < polls * 2; n++)
              _line(
                'blocked-$n',
                available: false,
                requiresClientProbe: true,
                cacheState: 'partial',
              ),
          ];
        },
      ),
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            attempts.add(line.id);
            return line;
          },
      activeVersion: () => 1,
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    await controller.prepareSingleBackupForEpisode(
      _subject,
      _episode,
      currentLine: _line('playing'),
    );
    expect(polls, 2);
    expect(attempts, ['blocked-0', 'blocked-1', 'blocked-2']);
  });

  testWidgets('single backup cancels a pending follow-up on episode change', (
    tester,
  ) async {
    var polls = 0;
    final token = RulePlaybackCancellationToken();
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async {
          polls++;
          return [
            _line('playing', serverVerified: true, cacheState: 'partial'),
          ];
        },
      ),
      backendFullRefreshDelay: const Duration(seconds: 2),
      activeVersion: () => 1,
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final result = controller.prepareSingleBackupForEpisode(
      _subject,
      _episode,
      currentLine: _line('playing'),
      cancellationToken: token,
    );
    await tester.pump();
    token.cancel();
    await tester.pump(const Duration(seconds: 3));
    expect(await result, isEmpty);
    expect(polls, 1);
  });

  for (final mode in [
    'empty',
    'manual only',
    'separate action',
    'already open',
    'ordinary',
    'duplicate',
    'single',
    'cancelled',
    'live action',
  ]) {
    test(
      'expanded cold mirrors race exactly once for the waiting viewer ($mode)',
      () async {
        final subject = mode == 'live action'
            ? _subject.copyWith(source: 'tmdb:tv:777')
            : _subject;
        final token = RulePlaybackCancellationToken();
        PlaybackLine route(String id, {String? object}) => _line(
          id,
          provider: id,
          serverVerified: true,
          animeMirror: mode != 'ordinary',
          format: 'mp4',
          latency: const Duration(milliseconds: 3440),
          url: 'https://same.byteimg.com/${object ?? id}.mp4',
        );
        final pending = Completer<PlaybackLine>();
        final slow = route('silent');
        final fast = route('ready');
        final probes = <String>[];
        var released = false;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async =>
                expandAll
                ? [
                    slow,
                    if (mode == 'duplicate') route('alias', object: 'silent'),
                    if (mode != 'single') fast,
                  ]
                : [
                    if (mode == 'already open') route('playing'),
                    if (mode == 'manual only')
                      _line(
                        'ad',
                        url: 'https://v.bfvvs.example/v.m3u8',
                        serverVerified: true,
                        latency: const Duration(milliseconds: 80),
                      ),
                  ],
          ),
          activeVersion: () => 1,
          createStartupProbeClient: () =>
              MockClient((_) async => throw StateError('not a transport race')),
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes.add(line.id);
                if (line.id == 'ready' && mode != 'cancelled') {
                  return _verified(line);
                }
                cancellationToken!.register(() => released = true);
                return pending.future;
              },
        );
        addTearDown(controller.dispose);
        addTearDown(() => pending.complete(slow));
        _load(controller, accountId: 'account-a', contextVersion: 1);
        await controller.linesForEpisode(
          subject,
          _episode,
          cancellationToken: token,
        );
        final stream = controller.lineUpdatesForEpisode(
          subject,
          _episode,
          cancellationToken: mode == 'separate action'
              ? RulePlaybackCancellationToken()
              : token,
        );
        final result = stream.toList();
        if (mode == 'cancelled') {
          await pumpEventQueue();
          token.cancel();
        }
        final updates = await result.timeout(const Duration(seconds: 3));
        final race = const {
          'empty',
          'manual only',
          'duplicate',
          'cancelled',
        }.contains(mode);
        expect(probes, race ? unorderedEquals(['silent', 'ready']) : isEmpty);
        expect(released, race);
        if (mode == 'cancelled') {
          expect(
            updates.expand((u) => u.lines).where((l) => l.animeMirror),
            isEmpty,
          );
        } else if (race) {
          final first = updates.firstWhere(
            (u) => u.lines.any((l) => l.animeMirror),
          );
          expect(first.lines.first.id, fast.id);
          expect(first.lines.first.clientVerified, isTrue);
          expect(first.lines.any((l) => l.id == slow.id), isTrue);
          expect(updates.last.lines.first.clientVerified, isTrue);
        }
      },
    );
  }

  test(
    'verified anime CDN payload wins over an unreachable server favourite',
    () async {
      PlaybackLine mirror(String id, {required int ms, bool checked = false}) =>
          _line(
            id,
            provider: id,
            serverVerified: true,
            animeMirror: true,
            format: 'mp4',
            clientVerified: checked,
            latency: Duration(milliseconds: ms),
            url: 'https://same.byteimg.com/$id.mp4',
          );
      final slow = mirror('originA', ms: 1);
      final fast = mirror('originC', ms: 450);
      final verified = mirror('originC', ms: 60, checked: true);
      final blocked = Completer<PlaybackLine>();
      final probes = <String>[];
      bool released = false;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            slow,
            fast,
            _line('unrelated', serverVerified: true),
          ],
        ),
        activeVersion: () => 1,
        createStartupProbeClient: () => MockClient(
          (_) async => http.Response(
            'not media',
            200,
            headers: {'content-type': 'text/html'},
          ),
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              probes.add(line.id);
              if (identical(line, slow)) {
                cancellationToken!.register(() => released = true);
                return blocked.future;
              }
              return verified;
            },
      );
      addTearDown(controller.dispose);
      addTearDown(() => blocked.complete(slow));
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final result = await controller.linesForEpisode(_subject, _episode);
      expect(probes, unorderedEquals([slow.id, fast.id]));
      expect(result.first, same(verified));
      expect(released, isTrue);
      expect(
        result.map((l) => l.id),
        unorderedEquals([slow.id, fast.id, 'unrelated']),
      );
    },
  );

  for (final mode in [
    'ready',
    'late-server',
    'hung',
    'cancel',
    'failed',
    'film',
    'peer',
  ]) {
    testWidgets(
      'a ready ordinary server line does not race past a domestic device check ($mode)',
      (tester) async {
        final token = RulePlaybackCancellationToken();
        final waiting = Completer<PlaybackLine>();
        final backend = Completer<List<PlaybackLine>>();
        final current = _line(
          'fresh',
          serverVerified: true,
          animeMirror: mode == 'peer',
          url: mode == 'peer' ? 'https://b.byteimg.com/live.mp4' : null,
          latency: const Duration(milliseconds: 2950),
        );
        final domestic = _line(
          'local',
          provider: '源C',
          serverVerified: true,
          animeMirror: true,
          url: 'https://a.byteimg.com/delivery',
          format: 'mp4',
          cacheState: 'stale',
        );
        final entries = [
          current,
          domestic,
          _line('fresh2', serverVerified: true),
        ];
        final probes = <String>[];
        var cancelled = false;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async =>
                mode == 'late-server' ? backend.future : entries,
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes.add(line.id);
                cancellationToken?.register(() => cancelled = true);
                return waiting.future;
              },
        );
        final valid = _verified(domestic);
        addTearDown(() {
          token.cancel();
          if (!waiting.isCompleted) waiting.complete(valid);
          controller.dispose();
        });
        _load(controller, accountId: 'account-a', contextVersion: 1);
        List<PlaybackLine>? chosen;
        final movie = _subject.copyWith(
          source: 'tmdb:movie:615453',
          categories: const [AnimeCategory(name: '动画')],
        );
        final result = controller
            .linesForEpisodeMode(
              mode == 'film' ? movie : _subject,
              _episode,
              cancellationToken: token,
            )
            .then((v) => chosen = v);
        await tester.pump();
        if (mode == 'late-server') {
          await tester.pump(const Duration(milliseconds: 925));
          backend.complete(entries);
          await tester.pump();
        }
        if (mode == 'peer') {
          expect(chosen, isNotEmpty);
          return;
        }
        expect(probes, ['local']);
        expect(chosen, isNull);
        await tester.pump(const Duration(milliseconds: 120));
        if (mode == 'film') {
          await tester.pump(const Duration(milliseconds: 850));
          expect(chosen, isNull);
        }
        if (mode == 'cancel') {
          token.cancel();
        } else if (mode == 'hung') {
          await tester.pump(const Duration(milliseconds: 2279));
          expect(chosen, isNull);
          await tester.pump(const Duration(milliseconds: 1));
        } else {
          waiting.complete(
            mode == 'failed' ? _line('local', available: false) : valid,
          );
        }
        await tester.pump();
        expect(chosen, isNotNull);
        if (mode == 'cancel') {
          expect(chosen, isEmpty);
        } else if (mode == 'hung' || mode == 'failed') {
          expect(chosen!.map((v) => v.id), contains(current.id));
        } else {
          expect(chosen!.where((v) => v.clientVerified).map((v) => v.id), [
            domestic.id,
          ]);
        }
        if (mode == 'hung' || mode == 'cancel') expect(cancelled, isTrue);
        await result;
      },
    );
  }

  for (final outcome in ['healthy', 'interrupted', 'alone', 'stalled']) {
    testWidgets(
      'a recently interrupted primary leaves room for a rule ($outcome)',
      (tester) async {
        final primary = _line(
          'domestic',
          provider: '源B-5',
          animeMirror: true,
          clientVerified: true,
          format: 'mp4',
          url: 'https://a.byteimg.com/m.mp4',
        );
        final backup = _line(
          'alternative',
          provider: _rule.id,
          clientVerified: true,
        );
        final ranker = LocalRouteRanker.instance;
        addTearDown(ranker.resetForTesting);
        if (outcome != 'healthy') ranker.recordInterruption(primary);
        final hung = Completer<List<PlaybackLine>>();
        var rules = 0;
        final controller = _controller(
          activeVersion: () => 1,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              primary,
            ],
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              rules++;
              if (outcome == 'stalled') return hung.future;
              return outcome == 'alone' ? [] : [backup];
            },
          ),
        );
        _load(
          controller,
          accountId: 'A',
          contextVersion: 1,
          ruleState: _ruleState,
        );
        List<PlaybackLine>? selected;
        final work = controller
            .linesForEpisode(_subject, _episode)
            .then((lines) => selected = lines);
        try {
          await tester.pump();
          if (outcome == 'stalled') {
            expect(selected, isNull);
            await tester.pump(LocalRouteRanker.alternativeWait);
          }
          expect(rules, outcome == 'healthy' ? 0 : 1);
          expect(
            selected?.first.id,
            outcome == 'interrupted' ? backup.id : primary.id,
          );
        } finally {
          hung.complete([]);
          await tester.pump();
          await tester.pump(const Duration(seconds: 25));
          await work;
          controller.dispose();
        }
      },
    );
  }

  for (final winner in ['A', 'HD', 'already ready']) {
    testWidgets(
      'fresh HD and stale anime routes share the first wave: $winner',
      (tester) async {
        final started = <String>[];
        final stalled = Completer<void>();
        final winnerReady = Completer<void>();
        final old = [
          for (final id in ['A', 'B', 'C', 'D'])
            _line(
              id,
              provider: '源$id',
              animeMirror: true,
              format: 'mp4',
              url: 'https://$id.byteimg.com/$id.mp4',
              serverVerified: true,
              cacheState: 'stale',
            ),
        ];
        final hd = PlaybackLine(
          id: 'HD',
          episodeId: _episode.id,
          providerId: 'new-hd',
          providerName: '源K-23',
          title: 'HD',
          url: 'https://static.yximgs.com/episode.mp4',
          quality: '1080P',
          format: 'mp4',
          startupProfile: PlaybackStartupProfile.mp4FastStart,
          latency: const Duration(milliseconds: 88),
          sizeBytes: 220000000,
          vodSeconds: 1440,
          animeMirror: true,
          animeEpisodeMirror: true,
          serverVerified: true,
          available: true,
        );
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              ...old,
              hd,
              _line('spare', serverVerified: true, cacheState: 'stale'),
            ],
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              await stalled.future;
              return const [];
            },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                started.add(line.id);
                await (line.id == winner ? winnerReady.future : stalled.future);
                return line.withEvidence(
                  outcome: ClientProbeOutcome.passed,
                  latency: const Duration(milliseconds: 30),
                  cacheState: 'fresh',
                );
              },
        );
        addTearDown(() {
          if (!winnerReady.isCompleted) winnerReady.complete();
          if (!stalled.isCompleted) stalled.complete();
          controller.dispose();
        });
        _load(
          controller,
          accountId: 'account-a',
          contextVersion: 1,
          ruleState: winner == 'already ready'
              ? const RulePluginState()
              : _ruleState,
        );
        List<PlaybackLine>? result;
        final lookup = controller
            .linesForEpisodeMode(_subject, _episode)
            .then((rows) => result = rows);
        await tester.pump();
        expect(started, hasLength(4));
        expect(started, containsAll(['A', 'HD', 'spare']));
        if (winner == 'already ready') {
          expect(
            result,
            isNotNull,
            reason: 'no extra wait for optional checks',
          );
          expect(
            (await lookup)
                .where((row) => row.id == hd.id)
                .single
                .serverVerified,
            isTrue,
          );
          return;
        }
        expect(result, isNull);
        winnerReady.complete();
        await tester.pump();
        expect(
          result,
          isNotNull,
          reason: 'a ready winner must not wait on the other three probes',
        );
        expect((await lookup).where((r) => r.clientVerified).map((r) => r.id), [
          winner,
        ]);
      },
    );
  }

  for (final outcome in ['ready', 'hung', 'cancel', 'invalid', 'remembered']) {
    testWidgets('stale domestic probe keeps an independent exit ($outcome)', (
      tester,
    ) async {
      final hold = Completer<PlaybackLine>();
      final probes = <String>[];
      final cancelled = <String>{};
      final token = RulePlaybackCancellationToken();
      final ordinary = _line(
        'normal',
        provider: 'usual',
        serverVerified: true,
        cacheState: 'stale',
      );
      final group = [
        for (final code in ['A', 'B', 'C', 'D'])
          _line(
            code,
            provider: '源$code',
            animeMirror: true,
            format: 'mp4',
            url: 'https://$code.byteimg.com/$code.mp4',
            serverVerified: true,
            cacheState: 'stale',
          ),
      ];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            if (outcome != 'hung') ordinary,
            for (var i = 0; i < 4; i++)
              if (outcome == 'ready')
                _line('other$i', serverVerified: true, cacheState: 'stale'),
            ...group,
            if (outcome == 'hung') ordinary,
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              probes.add(line.id);
              cancellationToken?.register(() => cancelled.add(line.id));
              if (line == ordinary) return _verified(line);
              if (outcome == 'invalid') return _line(line.id, available: false);
              await hold.future;
              return _verified(line);
            },
      );
      addTearDown(() {
        token.cancel();
        if (!hold.isCompleted) hold.complete(group.first);
        controller.dispose();
      });
      _load(controller, accountId: 'account-a', contextVersion: 1);
      List<PlaybackLine>? snapshot;
      final done = controller
          .linesForEpisodeMode(
            _subject,
            _episode,
            cancellationToken: token,
            preferredProviderId: outcome == 'remembered' ? 'usual' : null,
          )
          .then((v) => snapshot = v);
      await tester.pump();
      expect(probes.take(4), contains('normal'));
      if (outcome == 'ready' || outcome == 'cancel') {
        expect(probes.take(4), containsAll(['A', 'B', 'C']));
        expect(snapshot, isNull);
        await tester.pump(const Duration(milliseconds: 100));
        if (outcome == 'cancel') {
          token.cancel();
        } else {
          hold.complete(_verified(group.first));
        }
      } else if (outcome == 'hung' || outcome == 'remembered') {
        await tester.pump(const Duration(milliseconds: 2399));
        expect(snapshot, isNull);
        await tester.pump(const Duration(milliseconds: 1));
      }
      await tester.pump();
      expect(snapshot, isNotNull);
      final result = await done;
      if (outcome == 'cancel') {
        expect(result, isEmpty);
        expect(cancelled, contains('A'));
      } else {
        final checked = rankPlaybackLinesForStartup(
          result.where((l) => l.clientVerified),
        );
        expect(checked.first.id, outcome == 'ready' ? 'A' : 'normal');
        if (outcome == 'ready') expect(checked.first.animeMirror, isTrue);
      }
    });
  }

  testWidgets('a stalled mirror race never spends the whole opening deadline', (
    tester,
  ) async {
    final wait = Completer<PlaybackLine>();
    final attempts = <String>{};
    final cancelled = <String>{};
    final lines = [
      for (final id in ['a', 'b', 'c', 'd'])
        _line(
          id,
          provider: id,
          serverVerified: true,
          animeMirror: true,
          format: 'mp4',
          url: 'https://$id.xhscdn.com/video.mp4',
        ),
    ];
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => lines,
      ),
      activeVersion: () => 1,
      createStartupProbeClient: () =>
          MockClient((_) async => http.Response('', 404)),
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) {
            attempts.add(line.id);
            cancellationToken!.register(() => cancelled.add(line.id));
            return wait.future;
          },
    );
    addTearDown(controller.dispose);
    addTearDown(() => wait.complete(lines.first));
    _load(controller, accountId: 'account-a', contextVersion: 1);
    var settled = false;
    final pending = controller
        .linesForEpisode(_subject, _episode)
        .whenComplete(() => settled = true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 950));
    expect(settled, isTrue);
    expect(attempts, hasLength(3));
    expect(cancelled, attempts);
    expect(await pending, orderedEquals(lines));
  });

  for (final sameHost in [false, true]) {
    test(
      'only device verification replaces the route race (same host=$sameHost)',
      () async {
        final rows = [
          for (final id in ['first', 'second'])
            _line(
              id,
              provider: 'maccms:$id',
              url: sameHost ? 'https://shared.example/$id.m3u8' : null,
              serverVerified: true,
              clientVerified: !sameHost,
            ),
        ];
        var requests = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => rows,
          ),
          activeVersion: () => 1,
          createStartupProbeClient: () => MockClient((request) async {
            requests++;
            return request.url.path.endsWith('/second.m3u8')
                ? http.Response('#EXTM3U', 206)
                : http.Response('', 503);
          }),
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'guest', contextVersion: 1);
        expect(
          await controller.linesForEpisode(_subject, _episode),
          orderedEquals(sameHost ? rows.reversed : rows),
        );
        expect(requests, sameHost ? 2 : 0);
      },
    );
  }

  test(
    'a faster route cannot lower known resolution in a timing race',
    () async {
      final rows = [
        for (final id in ['best', 'lower'])
          _line(
            id,
            provider: 'maccms:$id',
            serverVerified: true,
          ).withEvidence(videoHeight: id == 'best' ? 1080 : 720),
      ];
      var requests = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => rows,
        ),
        activeVersion: () => 1,
        createStartupProbeClient: () => MockClient((request) async {
          requests++;
          return request.url.host == 'lower.example'
              ? http.Response('#EXTM3U', 206)
              : http.Response('', 503);
        }),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'guest', contextVersion: 1);
      expect(
        await controller.linesForEpisode(_subject, _episode),
        orderedEquals(rows),
      );
      expect(requests, isZero);
    },
  );

  test(
    'quick playback races at most four verified peers, returning the winner without changing its evidence',
    () async {
      final ids = ['slow', 'fast', 'peer-a', 'peer-b', 'fifth', 'ad'];
      final candidates = [
        for (final id in ids)
          _line(id, provider: 'maccms:$id', serverVerified: true),
      ];
      LocalRouteRanker.instance.markLineAsAd(candidates.last);
      addTearDown(LocalRouteRanker.instance.resetForTesting);
      final pending = <String, Completer<http.StreamedResponse>>{};
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              candidates,
        ),
        activeVersion: () => 1,
        createStartupProbeClient: () => MockClient.streaming((request, _) {
          return (pending[request.url.host] =
                  Completer<http.StreamedResponse>())
              .future;
        }),
      );
      addTearDown(() {
        for (final request in pending.values) {
          if (!request.isCompleted) {
            request.complete(http.StreamedResponse(const Stream.empty(), 503));
          }
        }
        controller.dispose();
      });
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final playback = controller.linesForEpisode(_subject, _episode);
      await _waitUntil(() => pending.length >= 4);
      expect(
        pending.keys,
        unorderedEquals([
          'slow.example',
          'fast.example',
          'peer-a.example',
          'peer-b.example',
        ]),
      );
      pending['fast.example']!.complete(
        http.StreamedResponse(Stream.value('#EXTM3U'.codeUnits), 206),
      );
      final routes = await playback;
      expect(routes.first, same(candidates[1]));
      expect(routes.first.clientVerified, isFalse);
      expect(routes.map((line) => line.id), unorderedEquals(ids));
    },
  );

  test(
    'quick playback leaves a remembered ready route alone and survives an unsuccessful race',
    () async {
      final first = _line(
        'first',
        provider: 'maccms:first',
        serverVerified: true,
      );
      final remembered = _line(
        'remembered',
        provider: 'maccms:remembered',
        serverVerified: true,
      );
      var probeRequests = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            first,
            remembered,
          ],
        ),
        activeVersion: () => 1,
        createStartupProbeClient: () => MockClient((_) async {
          probeRequests++;
          return http.Response('', 503);
        }),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final preferred = await controller.linesForEpisode(
        _subject,
        _episode,
        preferredProviderId: remembered.providerId,
      );
      expect(preferred, [remembered, first]);
      expect(probeRequests, 0);
      final fallback = await controller.linesForEpisode(_subject, _episode);
      expect(fallback, [first, remembered]);
      expect(probeRequests, 2);
    },
  );

  test(
    'real rule producer completion leaves backend probes alive and closes page scan',
    () async {
      final rule = _rule.copyWith(
        id: 'fixture:owned-scan-token',
        engine: 'tvbox-json-api',
      );
      final state = _enabledReviewRules([rule]);
      final started = Completer<void>();
      final release = Completer<PlaybackLine>();
      final backendLine = _line(
        'backend-slow',
        available: false,
        requiresClientProbe: true,
      );
      final realRules = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: state,
        resolver: _ReviewRuleResolver(
          (rule, episode) async => [
            _line('rule-ready', provider: rule.id, clientVerified: true),
          ],
        ),
        cacheNamespace: 'owned-scan-controller',
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            backendLine,
          ],
        ),
        rule: realRules,
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) {
              if (!started.isCompleted) started.complete();
              return release.future;
            },
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: state,
      );
      final parent = RulePlaybackCancellationToken();
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode, cancellationToken: parent)
          .forEach(snapshots.add);
      await started.future;
      await _waitUntil(
        () => snapshots.any(
          (update) => update.lines.any((line) => line.id == 'rule-ready'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final cancelledByRule = parent.isCancelled;
      release.complete(_verified(backendLine));
      await done.timeout(const Duration(seconds: 1));
      expect(cancelledByRule, isFalse);
      expect(parent.isCancelled, isFalse);
      expect(snapshots.last.isComplete, isTrue);
      expect(
        snapshots.last.lines.map((line) => line.id),
        containsAll(['rule-ready', 'backend-slow']),
      );
      expect(
        snapshots.last.lines
            .singleWhere((line) => line.id == 'backend-slow')
            .clientVerified,
        isTrue,
      );
    },
  );

  for (final end in ['cancel', 'clear', 'dispose']) {
    test(
      '$end promptly retires four hung background verifiers and observes late errors',
      () async {
        final gates = <Completer<PlaybackLine>>[];
        final tokens = <RulePlaybackCancellationToken>[];
        final candidates = [
          for (var i = 0; i < 5; i++)
            _line('hung-$i', available: false, requiresClientProbe: true),
        ];
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async =>
                candidates,
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) {
                tokens.add(cancellationToken!);
                final gate = Completer<PlaybackLine>();
                gates.add(gate);
                return gate.future;
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final caller = RulePlaybackCancellationToken();
        final snapshots = <PlaybackLineLookupUpdate>[];
        final done = controller
            .lineUpdatesForEpisode(
              _subject,
              _episode,
              cancellationToken: caller,
            )
            .forEach(snapshots.add);
        await _waitUntil(() => gates.length == 4);
        if (end == 'cancel') {
          caller.cancel();
        } else if (end == 'clear') {
          controller.clearCaches();
        } else {
          controller.dispose();
        }
        await done.timeout(const Duration(seconds: 1));
        expect(gates, hasLength(4));
        expect(tokens.every((token) => token.isCancelled), isTrue);
        expect(snapshots.every((update) => !update.isComplete), isTrue);
        final count = snapshots.length;
        for (final gate in gates) {
          gate.completeError(StateError('retired late verifier'));
        }
        await Future<void>.delayed(Duration.zero);
        expect(snapshots, hasLength(count));
      },
    );
  }

  test(
    'a burst of probes preserves completion order, not input order',
    () async {
      final probes = <Completer<PlaybackLine>>[];
      final results = probePlaybackLinesProgressively(
        [_line('a'), _line('b'), _line('c')],
        maxConcurrent: 3,
        verify: (_) {
          final probe = Completer<PlaybackLine>();
          probes.add(probe);
          return probe.future;
        },
      ).toList();
      await _waitUntil(() => probes.length == 3);
      probes[2].complete(_line('c'));
      probes[1].complete(_line('b'));
      probes[0].complete(_line('a'));
      expect((await results).map((line) => line.id), ['c', 'b', 'a']);
    },
  );

  test('one throwing probe does not discard peers or stop the queue', () async {
    final lines = [
      for (final id in ['throws', 'works', 'throws-sync']) _line(id),
    ];
    final results = await probePlaybackLinesProgressively(
      lines,
      maxConcurrent: 2,
      verify: (line) {
        if (line.id == 'throws-sync') throw StateError('synchronous failure');
        if (line.id == 'throws') {
          return Future.error(StateError('async failure'));
        }
        return Future.value(_verified(line));
      },
    ).toList();
    expect(
      results.map((line) => line.id).toSet(),
      lines.map((line) => line.id).toSet(),
    );
    expect(results.singleWhere((line) => line.id == 'works').available, isTrue);
    for (final line in results.where((line) => line.id != 'works')) {
      expect(line.available, isFalse);
      expect(line.url, lines.singleWhere((old) => old.id == line.id).url);
      expect(line.sourceErrorCategory, 'probe_error');
    }
  });

  test(
    'cancelled progressive probes stop without waiting for a stuck verifier',
    () async {
      final token = RulePlaybackCancellationToken();
      final pending = Completer<PlaybackLine>();
      final done = probePlaybackLinesProgressively(
        [_line('stuck')],
        cancellationToken: token,
        verify: (_) => pending.future,
      ).toList();
      await Future<void>.delayed(Duration.zero);
      token.cancel();
      expect(await done.timeout(const Duration(seconds: 1)), isEmpty);
      pending.completeError(StateError('late failure is observed'));
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'first play reaches the fifth host even when the first four probes hang',
    () async {
      final blocked = Completer<PlaybackLine>();
      final tokens = <RulePlaybackCancellationToken>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            for (var i = 0; i < 5; i++)
              _line('host-$i', available: false, requiresClientProbe: true),
          ],
        ),
        activeVersion: () => 1,
        interactiveProbeBudget: const Duration(milliseconds: 300),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              if (line.id == 'host-4') return _verified(line);
              tokens.add(cancellationToken!);
              return blocked.future;
            },
      );
      addTearDown(() {
        controller.dispose();
        if (!blocked.isCompleted) blocked.complete(_line('late'));
      });
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final result = await controller
          .linesForEpisode(_subject, _episode)
          .timeout(const Duration(seconds: 1));
      expect(result.where((l) => l.available).single.id, 'host-4');
      expect(tokens, hasLength(4));
      expect(tokens.every((t) => t.isCancelled), isTrue);
    },
  );

  test('a late verifier cannot credit a different scheduled request', () async {
    final first = _line('first', available: false, requiresClientProbe: true);
    final peer = _line('peer', available: false, requiresClientProbe: true);
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [
          first,
          peer,
        ],
      ),
      activeVersion: () => 1,
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            if (line.id == first.id) return _verified(peer);
            await Future<void>.delayed(Duration.zero);
            throw StateError('the peer itself did not verify');
          },
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final snapshots = await controller
        .lineUpdatesForEpisode(_subject, _episode)
        .toList();
    expect(snapshots.last.lines, hasLength(2));
    expect(
      snapshots.expand((s) => s.lines).where((line) => line.clientVerified),
      isEmpty,
    );
  });

  test(
    'background deadline frees four stuck slots and preserves retryable routes',
    () async {
      final gates = <String, Completer<PlaybackLine>>{};
      final probeTokens = <RulePlaybackCancellationToken>[];
      final lines = [
        for (var i = 0; i < 4; i++)
          _line(
            'stuck-$i',
            available: false,
            requiresClientProbe: true,
            headers: const {'Referer': 'https://site.example/episode'},
          ),
        _line('fast-after-four', available: false, requiresClientProbe: true),
      ];
      final calls = <String>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => lines,
        ),
        activeVersion: () => 1,
        backgroundProbeTimeout: const Duration(milliseconds: 60),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls.add(line.id);
              if (line.id == 'fast-after-four') return _verified(line);
              probeTokens.add(cancellationToken!);
              return (gates[line.id] = Completer<PlaybackLine>()).future;
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList()
          .timeout(const Duration(seconds: 2));
      expect(calls.toSet(), lines.map((line) => line.id).toSet());
      expect(probeTokens.every((token) => token.isCancelled), isTrue);
      final last = snapshots.last;
      expect(last.phase, PlaybackLineLookupPhase.complete);
      expect(last.lines, hasLength(5));
      expect(
        last.lines
            .singleWhere((line) => line.id == 'fast-after-four')
            .clientVerified,
        isTrue,
      );
      for (final line in last.lines.where(
        (line) => line.id.startsWith('stuck-'),
      )) {
        expect(line.available, isFalse);
        expect(line.sourceErrorCategory, 'probe_timeout');
        expect(line.requiresClientProbe, isTrue);
        expect(line.headers, const {'Referer': 'https://site.example/episode'});
        expect(line.url, lines.singleWhere((old) => old.id == line.id).url);
        expect(line.latency, isNull);
      }
      final snapshotCount = snapshots.length;
      for (final entry in gates.entries) {
        entry.value.complete(
          _verified(lines.singleWhere((line) => line.id == entry.key)),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(snapshots.length, snapshotCount);
      expect(
        last.lines
            .where((line) => line.id.startsWith('stuck-'))
            .every((line) => !line.clientVerified),
        isTrue,
      );
    },
  );

  test(
    'background exceptions remain visible and let later candidates run',
    () async {
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line('bad', available: false, requiresClientProbe: true),
            _line('good', available: false, requiresClientProbe: true),
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              if (line.id == 'bad') throw StateError('bad parser');
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      expect(snapshots.last.phase, PlaybackLineLookupPhase.complete);
      expect(
        snapshots.last.lines
            .singleWhere((line) => line.id == 'bad')
            .sourceErrorCategory,
        'probe_error',
      );
      expect(
        snapshots.last.lines
            .singleWhere((line) => line.id == 'good')
            .clientVerified,
        isTrue,
      );
    },
  );

  for (final category in [
    'short_clip',
    'incomplete_episode',
    'http_404',
    'http_410',
    'policy',
    'invalid_media',
    'manifest_invalid',
    'hls_segment_failed',
  ]) {
    test(
      'a device rejection belongs to its submitted request: $category',
      () async {
        final retry = category == 'hls_segment_failed';
        final stale = _line(
          'same',
          headers: const {'X-Fixture': 'stale'},
          serverVerified: true,
          requiresClientProbe: true,
          cacheState: 'stale',
        );
        final other = _line(
          stale.id,
          headers: const {'X-Fixture': 'other'},
          clientVerified: true,
        );
        final next = _line(
          stale.id,
          headers: stale.headers,
          serverVerified: true,
        );
        final full = Completer<List<PlaybackLine>>();
        var calls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              if (expandAll) return full.future;
              return [stale, other];
            },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                calls++;
                return line.withEvidence(
                  outcome: retry
                      ? ClientProbeOutcome.retryable
                      : ClientProbeOutcome.rejected,
                  sourceErrorCategory: category,
                );
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final results = await controller
            .lineUpdatesForEpisode(_subject, _episode)
            .map((update) {
              if (!full.isCompleted &&
                  update.phase == PlaybackLineLookupPhase.verification) {
                full.complete([next, other]);
              }
              return update;
            })
            .toList()
            .timeout(const Duration(seconds: 3));
        expect(calls, 1);
        final probe = results.firstWhere(
          (u) => u.phase == PlaybackLineLookupPhase.verification,
        );
        final partial = mergePlaybackLineSnapshot(
          currentLines: [stale, other],
          snapshotLines: probe.lines,
        );
        for (final rows in [probe.lines, partial, results.last.lines]) {
          expect(rows, hasLength(2));
          final sibling = rows.singleWhere(
            (l) => l.headers['X-Fixture'] == 'other',
          );
          expect(sibling.clientVerified, isTrue);
          final own = rows.singleWhere(
            (l) => l.headers['X-Fixture'] == 'stale',
          );
          expect(own.available, retry && identical(rows, results.last.lines));
          expect(own.url, retry ? stale.url : isNull);
        }
      },
    );
  }

  group('quick to expanded device evidence', () {
    for (final fault in ['hls_segment_failed', 'probe_timeout', 'http_410']) {
      test(
        '$fault never exposes the old row while a manual backup exists',
        () async {
          PlaybackLine stale() =>
              _line('stale', serverVerified: true, cacheState: 'stale');
          final manual = _line(
            'manual',
            serverVerified: true,
            cacheState: 'stale',
          ).withEvidence(captionEvidence: RouteAdRisk.recurringOverlay);
          final release = Completer<void>();
          final calls = <bool>[];
          final controller = _controller(
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async => [
                stale(),
                if (!expandAll)
                  manual
                else
                  _line('marker', available: false, url: ''),
              ],
            ),
            activeVersion: () => 1,
            verify:
                (
                  line, {
                  enrichMetadata = true,
                  forceRefresh = false,
                  cancellationToken,
                }) async {
                  if (line.id == 'manual') {
                    return line.withEvidence(
                      outcome: ClientProbeOutcome.passed,
                    );
                  }
                  calls.add(enrichMetadata);
                  if (enrichMetadata) {
                    await release.future;
                    return line.withEvidence(
                      outcome: ClientProbeOutcome.passed,
                    );
                  }
                  if (fault == 'probe_timeout') {
                    throw TimeoutException('fixture');
                  }
                  return line.withEvidence(
                    outcome: fault == 'http_410'
                        ? ClientProbeOutcome.rejected
                        : ClientProbeOutcome.retryable,
                    sourceErrorCategory: fault,
                  );
                },
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'a', contextVersion: 1);
          final owner = RulePlaybackCancellationToken();
          final quick = await controller.linesForEpisode(
            _subject,
            _episode,
            cancellationToken: owner,
          );
          expect(quick.singleWhere((l) => l.id == 'stale').available, isFalse);
          expect(
            quick.singleWhere((l) => l.id == 'manual').clientVerified,
            isTrue,
          );
          final updates = await controller
              .lineUpdatesForEpisode(
                _subject,
                _episode,
                cancellationToken: owner,
              )
              .map((u) {
                if (!release.isCompleted &&
                    u.lines.any((l) => l.id == 'marker')) {
                  release.complete();
                }
                return u;
              })
              .toList()
              .timeout(const Duration(seconds: 3));
          final all = updates
              .expand((u) => u.lines)
              .where((l) => l.id == 'stale');
          expect(all.any((l) => l.available && !l.clientVerified), isFalse);
          final restored = updates.last.lines.singleWhere(
            (l) => l.id == 'stale',
          );
          expect(restored.clientVerified, fault != 'http_410');
          expect(calls, [false, if (fault != 'http_410') true]);
        },
      );
    }
    for (final change in [
      'repeat',
      'public',
      'headers',
      'signed',
      'provider',
      'renewed',
      'device',
      'server',
      'owner',
      'same response',
      'disabled',
      'runtime',
      'live',
      'risk',
    ]) {
      test('a rejected quick request stays scoped on $change', () async {
        final first = _line(
          'request',
          serverVerified: true,
          cacheState: 'stale',
        );
        var probes = 0, full = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              if (!expandAll) {
                return [first];
              }
              full++;
              final confirm = [
                'device',
                'server',
                'same response',
              ].contains(change);
              if (confirm && full == 1 && change != 'same response') {
                return [
                  first,
                  _line(
                    'marker',
                    available: false,
                    url: '',
                    cacheState: 'partial',
                  ),
                ];
              }
              return [
                if (change == 'same response') first,
                _line(
                  first.id,
                  url: change == 'signed'
                      ? 'https://request.example/video.m3u8?edition=2'
                      : first.url,
                  headers: change == 'headers'
                      ? const {'X-Fixture': 'other'}
                      : first.headers,
                  provider: change == 'provider'
                      ? 'zeluna:other'
                      : first.providerId,
                  expiresAt: change == 'renewed'
                      ? DateTime.now().add(const Duration(minutes: 3))
                      : null,
                  available: change != 'public' && change != 'disabled',
                  publicHttpOnly: change == 'public',
                  requiresClientProbe: change == 'public',
                  serverVerified: change != 'public' && change != 'disabled',
                  clientVerified: change == 'device',
                  cacheState: confirm ? 'fresh' : 'stale',
                  latency: confirm ? const Duration(milliseconds: 12) : null,
                ).withEvidence(
                  isLive: change == 'live',
                  catalogRuntime: change == 'runtime' ? '00:24:00' : null,
                  adFallback: change == 'risk',
                ),
              ];
            },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes++;
                if (!enrichMetadata) {
                  return line.withEvidence(
                    outcome: ClientProbeOutcome.rejected,
                    sourceErrorCategory: 'http_404',
                  );
                }
                return line.withEvidence(outcome: ClientProbeOutcome.passed);
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'a', contextVersion: 1);
        final owner = RulePlaybackCancellationToken();
        final quick = await controller.linesForEpisode(
          _subject,
          _episode,
          cancellationToken: owner,
        );
        expect(quick.single.url, isNull);
        Future<PlaybackLine> scan(RulePlaybackCancellationToken token) async {
          final last = await controller
              .lineUpdatesForEpisode(
                _subject,
                _episode,
                cancellationToken: token,
              )
              .last;
          return last.lines.singleWhere((l) => l.id == first.id);
        }

        final result = await scan(
          change == 'owner' ? RulePlaybackCancellationToken() : owner,
        );
        expect(result.available, !['repeat', 'disabled'].contains(change));
        expect(
          result.clientVerified,
          !['repeat', 'server', 'disabled', 'same response'].contains(change),
        );
        if (change == 'disabled') {
          expect(result.url, first.url);
        }
        if (change == 'risk') {
          expect(result.adFallback, isTrue);
        }
        expect(result.publicHttpOnly, change == 'public');
        expect(
          probes,
          [
                'repeat',
                'device',
                'server',
                'same response',
                'disabled',
              ].contains(change)
              ? 1
              : 2,
        );
        if (change == 'repeat') {
          expect((await scan(owner)).clientVerified, isTrue);
          expect(probes, 2);
        }
      });
    }
  });

  for (final refused in [true, false]) {
    for (final refusedFirst in [true, false]) {
      test(
        'same URL probes keep their own policy, refusedPublic=$refused first=$refusedFirst',
        () async {
          final candidates = [
            for (final policy in [
              refusedFirst ? refused : !refused,
              refusedFirst ? !refused : refused,
            ])
              _line(
                'paired',
                publicHttpOnly: policy,
                available: !policy,
                serverVerified: !policy,
                cacheState: policy ? 'cold' : 'stale',
                requiresClientProbe: policy,
              ),
          ];
          final calls = <bool>[];
          final controller = _controller(
            backend: _FakePlaybackRepository(
              load: (_, _, {required expandAll, cancellationToken}) async =>
                  candidates,
            ),
            activeVersion: () => 1,
            verify:
                (
                  line, {
                  enrichMetadata = true,
                  forceRefresh = false,
                  cancellationToken,
                }) async {
                  calls.add(line.publicHttpOnly);
                  return line.publicHttpOnly == refused
                      ? line.withEvidence(
                          outcome: ClientProbeOutcome.rejected,
                          sourceErrorCategory: 'http_410',
                        )
                      : line.withEvidence(outcome: ClientProbeOutcome.passed);
                },
          );
          addTearDown(controller.dispose);
          _load(controller, accountId: 'account-a', contextVersion: 1);
          final last = await controller
              .lineUpdatesForEpisode(_subject, _episode)
              .last
              .timeout(const Duration(seconds: 3));
          expect(calls, unorderedEquals([true, false]));
          expect(last.lines, hasLength(2));
          final live = last.lines.singleWhere((line) => line.clientVerified);
          final dead = last.lines.singleWhere((line) => line.url == null);
          expect(live.publicHttpOnly, !refused);
          expect(live.url, candidates.first.url);
          expect(dead.publicHttpOnly, refused);
          expect(dead.available, isFalse);
        },
      );
    }
  }

  test(
    'a rejected clip replaces only the exact request whose URL was removed',
    () async {
      final pending = _line('one', available: false, requiresClientProbe: true);
      final other = _line(
        'one',
        available: false,
        url: 'https://other.example/episode.m3u8',
      );
      final rejected = PlaybackLine(
        id: pending.id,
        episodeId: pending.episodeId,
        providerId: pending.providerId,
        providerName: pending.providerName,
        title: pending.title,
        quality: '',
        format: 'HLS',
        available: false,
        sourceErrorCategory: 'incomplete_episode',
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            pending,
            other,
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              bool enrichMetadata = true,
              bool forceRefresh = false,
              cancellationToken,
            }) async => rejected,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final result = await controller.linesForEpisode(_subject, _episode);
      expect(result, contains(same(other)));
      expect(result, contains(same(rejected)));
      expect(result, hasLength(2));
      expect(result.any((l) => l.requiresClientProbe), isFalse);
    },
  );

  test(
    'distinct rejected addresses must not collapse into a single empty row',
    () async {
      final first = _line('same');
      final second = _line('same', url: 'https://other.example/video.m3u8');
      final live = _line(
        'same',
        url: 'https://ready.example/video.m3u8',
        clientVerified: true,
      );
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => line.withEvidence(
              outcome: ClientProbeOutcome.rejected,
              sourceErrorCategory: 'http_404',
            ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final rows = [
        await controller.verifyPlaybackLine(first),
        await controller.verifyPlaybackLine(second),
        live,
      ];
      final partial = mergePlaybackLineSnapshot(
        currentLines: [first, second, live],
        snapshotLines: rows,
      );
      for (final result in [mergePlaybackLines(rows), partial]) {
        expect(result.where((l) => l.url == null), hasLength(2));
        expect(result.where((l) => l.available).single.url, live.url);
      }
    },
  );

  test(
    'URL-less chapter task is probed and replaced in ordinary lookup and updates',
    () async {
      final descriptor = ClientMediaResolverDescriptor.fromJson({
        'kind': 'kazumi_page_v1',
        'page_url': 'https://chapter.example/play/1.html',
        'referer': 'https://chapter.example/detail/1.html',
        'rule_id': 'independent',
        'rule_name': '独立规则',
        'user_agent': '',
        'page_hosts': ['chapter.example'],
        'media_hosts': ['cdn.example'],
      })!;
      for (final mode in ['ordinary', 'updates', 'updates with sibling']) {
        final pending = PlaybackLine(
          id: 'client-resolver:one',
          episodeId: _episode.id,
          providerId: 'crawler.kazumi',
          providerName: '独立规则',
          title: '本集章节',
          quality: '',
          format: 'auto',
          clientResolver: descriptor,
          requiresClientProbe: true,
          diagnosticStatus: PlaybackDiscoveryStatus.clientResolverRequired,
        );
        final ready = PlaybackLine(
          id: pending.id,
          episodeId: _episode.id,
          providerId: pending.providerId,
          providerName: pending.providerName,
          title: pending.title,
          quality: '',
          format: 'MP4',
          url: 'https://cdn.example/episode.mp4',
          available: true,
          clientVerified: true,
        );
        final sibling = PlaybackLine(
          id: pending.id,
          episodeId: _episode.id,
          providerId: pending.providerId,
          providerName: pending.providerName,
          title: pending.title,
          quality: '',
          format: 'MP4',
          url: ready.url,
          headers: const {'Origin': 'https://other.example'},
          available: true,
          clientVerified: true,
          serverVerified: true,
          latency: const Duration(milliseconds: 55),
        );
        var probeCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              pending,
              if (mode == 'updates with sibling') sibling,
            ],
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                expect(line.clientResolver, same(descriptor));
                probeCalls++;
                return ready;
              },
        );
        try {
          _load(controller, accountId: 'account-a', contextVersion: 1);
          final List<PlaybackLine> result;
          if (mode == 'ordinary') {
            result = await controller.linesForEpisode(_subject, _episode);
          } else {
            result =
                (await controller
                        .lineUpdatesForEpisode(_subject, _episode)
                        .toList())
                    .last
                    .lines;
          }
          expect(
            result.where((l) => l.id == pending.id),
            unorderedEquals([
              same(ready),
              if (mode == 'updates with sibling') same(sibling),
            ]),
            reason: mode,
          );
          expect(
            result.where((l) => l.clientResolver != null),
            isEmpty,
            reason: mode,
          );
          expect(probeCalls, 1, reason: mode);
        } finally {
          controller.dispose();
        }
      }
    },
  );

  for (final mode in ['backup', 'progressive']) {
    test(
      '$mode uses the discovery clock at the 15-second expiry boundary',
      () async {
        final now = DateTime.utc(2100);
        final checked = <String>[];
        final controller = _controller(
          activeVersion: () => 1,
          now: () => now,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              if (expandAll)
                for (final seconds in [14, 15, 16])
                  _line(
                    'expires-$seconds',
                    available: false,
                    requiresClientProbe: true,
                    expiresAt: now.add(Duration(seconds: seconds)),
                  ),
            ],
          ),
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                checked.add(line.id);
                return _verified(line);
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'fixture', contextVersion: 1);
        if (mode == 'backup') {
          await controller.prepareSingleBackupForEpisode(
            _subject,
            _episode,
            currentLine: _line('playing'),
          );
        } else {
          await controller
              .lineUpdatesForEpisode(_subject, _episode)
              .drain<void>();
        }
        expect(checked, ['expires-16']);
      },
    );
  }

  test(
    'background checks reach independent hosts before duplicate mirrors and optional timing',
    () async {
      final calls = <String>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            if (expandAll) ...[
              for (var i = 0; i < 12; i++)
                _line(
                  'already-verified-$i',
                  serverVerified: true,
                  cacheState: 'fresh',
                ),
              for (var i = 0; i < 14; i++)
                _line(
                  'mirror-$i',
                  url: 'https://slow.example/$i.m3u8',
                  available: false,
                  requiresClientProbe: true,
                ),
              _line('independent', available: false, requiresClientProbe: true),
            ],
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls.add(line.id);
              return line.id == 'independent' ? _verified(line) : line;
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'a', contextVersion: 1);
      final last = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .last;
      expect(calls.length, 12);
      expect(calls.take(2), ['mirror-0', 'independent']);
      expect(last.lines.where((line) => line.available), hasLength(13));
      expect(last.lines, hasLength(27));
    },
  );

  test(
    'stale server timings cannot skip concurrent device verification',
    () async {
      final slow = Completer<void>();
      final fast = Completer<void>();
      final calls = <String>[];
      final candidates = [
        for (final id in ['slow', 'fast'])
          _line(
            id,
            provider: 'aggregate.maccms',
            serverVerified: true,
            cacheState: 'stale',
            latency: const Duration(milliseconds: 200),
          ),
      ];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              candidates,
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls.add(line.id);
              await (line.id == 'slow' ? slow.future : fast.future);
              return _verified(line);
            },
      );
      addTearDown(() {
        if (!slow.isCompleted) slow.complete();
        if (!fast.isCompleted) fast.complete();
        controller.dispose();
      });
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      await _waitUntil(() => calls.length == 2);
      fast.complete();
      await _waitUntil(
        () => snapshots.any(
          (s) => s.lines.any((l) => l.id == 'fast' && l.clientVerified),
        ),
      );
      expect(slow.isCompleted, isFalse);
      expect(calls, ['slow', 'fast']);
      slow.complete();
      await done;
    },
  );

  for (final intent in PlaybackLookupIntent.values) {
    test(
      '${intent.name} with a remembered provider reaches the third candidate',
      () async {
        final checked = <String>[];
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              for (var i = 0; i < 6; i++)
                _line(
                  'remembered-candidate-$i',
                  provider: 'aggregate.maccms',
                  available: false,
                  requiresClientProbe: true,
                ),
            ],
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                checked.add(line.id);
                return line.id == 'remembered-candidate-2'
                    ? _verified(line)
                    : line;
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final lines = await controller.linesForEpisodeMode(
          _subject,
          _episode,
          preferredProviderId: 'aggregate.maccms',
          lookupIntent: intent,
        );
        expect(checked, contains('remembered-candidate-2'));
        expect(lines.single.id, 'remembered-candidate-2');
        expect(lines.single.available, isTrue);
      },
    );
  }

  test(
    'quick discovery reaches a working fifth route after four rejected routes',
    () async {
      final checked = <String>[];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            for (var i = 0; i < 6; i++)
              _line(
                'candidate-$i',
                provider: 'aggregate.maccms',
                available: false,
                requiresClientProbe: true,
              ),
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              checked.add(line.id);
              return line.id == 'candidate-4' ? _verified(line) : line;
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final lines = await controller.linesForEpisodeMode(_subject, _episode);
      expect(checked, contains('candidate-4'));
      expect(lines.any((l) => l.available && l.id == 'candidate-4'), isTrue);
    },
  );

  for (final local in [true, false]) {
    testWidgets('detail keeps a late domestic result for Play (local=$local)', (
      tester,
    ) async {
      final source = Completer<List<PlaybackLine>>();
      final rule = Completer<List<PlaybackLine>>();
      final primary = _line(
        'domestic',
        provider: 'zeluna:primary',
        format: 'mp4',
        animeMirror: true,
        url: 'https://a.byteimg.com/m.mp4',
        clientVerified: true,
      );
      var lookups = 0;
      var rules = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) {
            lookups++;
            return source.future;
          },
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) {
            rules++;
            return rule.future;
          },
        ),
        activeVersion: () => 1,
      );
      _load(
        controller,
        accountId: 'guest',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      controller.prefetchPlayback(_subject, const [_episode]);
      try {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 899));
        expect(rules, 0);
        await tester.pump(const Duration(milliseconds: 1));
        expect(rules, 1);
        if (local) {
          rule.complete([
            _line('local', provider: _rule.id, clientVerified: true),
          ]);
        }
        await tester.pump(const Duration(milliseconds: 200));
        expect(controller.prefetchedLineForEpisode(_subject, _episode), isNull);
        List<PlaybackLine>? selected;
        final click = controller
            .linesForEpisode(_subject, _episode)
            .then((rows) => selected = rows);
        source.complete([primary]);
        await tester.pump();
        expect(selected, contains(same(primary)));
        expect(
          controller.prefetchedLineForEpisode(_subject, _episode),
          same(primary),
        );
        expect(lookups, 1);
        expect(rules, 1);
        await click;
      } finally {
        controller.dispose();
        if (!source.isCompleted) source.complete([]);
        if (!rule.isCompleted) rule.complete([]);
        await tester.pump();
      }
    });
  }

  test(
    'a ready domestic mirror needs no extra rule for a lower tier probe',
    () async {
      final primary = _line(
        'domestic',
        provider: 'zeluna:primary',
        format: 'mp4',
        animeMirror: true,
        url: 'https://a.byteimg.com/m.mp4',
        clientVerified: true,
      );
      var rules = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            primary,
            _line('ordinary', serverVerified: true, cacheState: 'stale'),
          ],
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            rules++;
            return [];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'guest',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final result = await controller.linesForEpisode(_subject, _episode);
      expect(result.first, same(primary));
      expect(rules, 0);
    },
  );

  testWidgets(
    'private library warmup keeps its match when Play remembers a public line',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final listing = Completer<http.Response>();
      final library = MediaLibraryAdapter(
        createClient: () => MockClient((_) => listing.future),
      );
      expect(
        await library.saveLibrary(
          kind: MediaLibraryKind.webdav,
          name: 'Fixture',
          secret: '',
          endpoint: 'https://nas.invalid/',
        ),
        isTrue,
      );
      final remembered = _line('ordinary', serverVerified: true);
      final domestic = _line(
        'domestic',
        provider: 'zeluna:primary',
        format: 'mp4',
        animeMirror: true,
        url: 'https://a.byteimg.com/m.mp4',
        serverVerified: true,
        cacheState: 'stale',
      );
      final verification = Completer<PlaybackLine>();
      final probes = <PlaybackLine>[];
      final controller = _controller(
        activeVersion: () => 1,
        mediaLibrary: library,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            remembered,
            domestic,
          ],
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) {
              probes.add(line);
              return verification.future;
            },
      );
      _load(controller, accountId: 'guest', contextVersion: 1);
      try {
        controller.prefetchPlayback(_subject, const [_episode]);
        await tester.pump();
        expect(probes, [domestic]);
        final click = controller.linesForEpisode(
          _subject,
          _episode,
          preferredProviderId: remembered.providerId,
        );
        await tester.pump();
        // The private match wins the detail lookup before the mirror settles.
        listing.complete(
          http.Response(
            '<D:multistatus xmlns:D="DAV:"><D:response>'
            '<D:href>/Test.subject.S01E01.mkv</D:href><D:propstat>'
            '<D:prop><D:resourcetype/></D:prop>'
            '<D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
            '</D:response></D:multistatus>',
            207,
          ),
        );
        await tester.pump();
        verification.complete(_verified(domestic));
        await tester.pump();
        final lines = await click;
        final matches = lines.whereType<MediaLibraryPlaybackLine>();
        expect(matches, hasLength(1));
        expect(matches.single.episodeId, _episode.id);
        expect(
          matches.single.url,
          'https://nas.invalid/Test.subject.S01E01.mkv',
        );
        expect(probes, [domestic]);
      } finally {
        controller.dispose();
        if (!listing.isCompleted) listing.complete(http.Response('', 503));
        if (!verification.isCompleted) {
          verification.complete(_verified(domestic));
        }
        await tester.pump();
      }
    },
  );

  for (final outcome in [
    'success',
    'remembered',
    'stalled',
    'remembered-stalled',
  ]) {
    testWidgets(
      'Play joins a pending domestic check, not its raw fallback ($outcome)',
      (tester) async {
        final ordinary = _line('ordinary', serverVerified: true);
        final primary = _line(
          'domestic',
          provider: 'zeluna:primary',
          format: 'mp4',
          animeMirror: true,
          url: 'https://a.byteimg.com/m.mp4',
          serverVerified: true,
          cacheState: 'stale',
        );
        final verification = Completer<PlaybackLine>();
        final preferred = outcome.startsWith('remembered')
            ? ordinary.providerId
            : null;
        final stalled = outcome.endsWith('stalled');
        var lookups = 0;
        var probes = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              lookups++;
              return [
                if (stalled && preferred != null)
                  _line(
                    'other',
                    provider: 'zeluna:other',
                    serverVerified: true,
                  ),
                ordinary,
                primary,
              ];
            },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) {
                if (line != primary) return Future.value(_verified(line));
                probes++;
                return verification.future;
              },
        );
        _load(controller, accountId: 'guest', contextVersion: 1);
        controller.prefetchPlayback(_subject, const [_episode]);
        try {
          await tester.pump();
          expect(probes, 1);
          await tester.pump(const Duration(milliseconds: 1100));
          expect(
            controller.prefetchedLineForEpisode(
              _subject,
              _episode,
              preferredProviderId: preferred,
            ),
            isNull,
          );
          List<PlaybackLine>? selected;
          final click = controller
              .linesForEpisode(
                _subject,
                _episode,
                preferredProviderId: preferred,
              )
              .then((rows) => selected = rows);
          await tester.pump(const Duration(milliseconds: 1299));
          expect(selected, isNull);
          expect(probes, 1);
          if (!stalled) {
            verification.complete(_verified(primary));
            await tester.pump();
            expect(
              selected?.where((line) => line.clientVerified).single.id,
              'domestic',
            );
          } else {
            await tester.pump(const Duration(milliseconds: 1));
            expect(selected?.first, same(ordinary));
          }
          expect(lookups, 1);
          expect(probes, 1);
          expect(
            controller
                .prefetchedLineForEpisode(
                  _subject,
                  _episode,
                  preferredProviderId: preferred,
                )
                ?.id,
            stalled ? 'ordinary' : 'domestic',
          );
          await click;
        } finally {
          controller.dispose();
          if (!verification.isCompleted) {
            verification.complete(_verified(primary));
          }
          await tester.pump();
        }
      },
    );
  }

  group('overlapping warmup and Play', () {
    for (final exit in ['warmup', 'play', 'both', 'timeout', 'clear']) {
      testWidgets('one stale request, independent owners ($exit)', (
        tester,
      ) async {
        final row = _line('shared', serverVerified: true, cacheState: 'stale');
        final gate = Completer<PlaybackLine>();
        final tokens = <RulePlaybackCancellationToken>[];
        var lookups = 0;
        final controller = _controller(
          activeVersion: () => 1,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              lookups++;
              return [row];
            },
          ),
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) {
                tokens.add(cancellationToken!);
                return gate.future;
              },
        );
        _load(controller, accountId: 'guest', contextVersion: 1);
        final warm = RulePlaybackCancellationToken();
        final play = RulePlaybackCancellationToken();
        final prefetch = controller.prefetchPlaybackForEpisode(
          _subject,
          _episode,
          cancellationToken: warm,
        );
        try {
          await tester.pump();
          expect(tokens, hasLength(1));
          await tester.pump(const Duration(milliseconds: 4500));
          final tap = controller.linesForEpisode(
            _subject,
            _episode,
            cancellationToken: play,
          );
          await tester.pump();
          expect(lookups, 1);
          expect(
            tokens,
            hasLength(1),
            reason: 'the same row is still being checked',
          );
          if (exit == 'warmup' || exit == 'both') warm.cancel();
          if (exit == 'play') play.cancel();
          if (exit == 'timeout') {
            // The first owner's 12 s deadline expires 4.5 s before Play's.
            await tester.pump(const Duration(milliseconds: 7500));
          }
          await tester.pump();
          expect(tokens.single.isCancelled, isFalse);
          if (exit == 'both') play.cancel();
          if (exit == 'clear') controller.clearCaches();
          await tester.pump();
          expect(tokens.single.isCancelled, exit == 'both' || exit == 'clear');
          gate.complete(_verified(row));
          await tester.pump();
          await prefetch;
          final chosen = await tap;
          if (exit == 'warmup' || exit == 'timeout') {
            expect(chosen.single.clientVerified, isTrue);
          } else {
            expect(chosen, isEmpty);
          }
          expect(controller.cachedWarmupEntries, exit == 'play' ? 1 : 0);
        } finally {
          controller.dispose();
          if (!gate.isCompleted) gate.complete(_verified(row));
          await tester.pump();
        }
      });
    }

    for (final change in ['none', 'headers', 'row', 'subject', 'refresh']) {
      testWidgets('exact request only, never completed work ($change)', (
        tester,
      ) async {
        final headers = {'Referer': 'https://one.example/'};
        // A partial snapshot is not reusable, so a later call must recheck it.
        final row = _line(
          'same',
          available: false,
          requiresClientProbe: true,
          publicHttpOnly: true,
          cacheState: 'partial',
          headers: headers,
        );
        var next = row;
        final gate = Completer<void>();
        final calls = <PlaybackLine>[];
        final controller = _controller(
          activeVersion: () => 1,
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              next,
            ],
          ),
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                calls.add(line);
                await gate.future;
                return _verified(line);
              },
        );
        _load(controller, accountId: 'guest', contextVersion: 1);
        final warm = controller.prefetchPlaybackForEpisode(_subject, _episode);
        try {
          await tester.pump();
          expect(calls, [row]);
          if (change == 'headers') headers['Referer'] = 'https://two.example/';
          if (change == 'row') next = row.withEvidence(quality: '720p');
          final tap = controller.linesForEpisode(
            change == 'subject'
                ? _subject.copyWith(source: 'tmdb:tv:7')
                : _subject,
            _episode,
            forceRefresh: change == 'refresh',
          );
          await tester.pump();
          expect(calls, change == 'none' ? [row] : [row, next]);
          gate.complete();
          await tester.pump();
          await warm;
          expect((await tap).single.clientVerified, isTrue);
          final count = calls.length;
          final later = controller.linesForEpisode(_subject, _episode);
          await tester.pump();
          expect((await later).single.clientVerified, isTrue);
          expect(calls, hasLength(count + 1));
        } finally {
          controller.dispose();
          if (!gate.isCompleted) gate.complete();
          await tester.pump();
        }
      });
    }
  });

  for (final animated in [false, true]) {
    testWidgets(
      'verified managed movie detail lookup is reusable only for live action (animation=$animated)',
      (tester) async {
        final film = _subject.copyWith(
          source: 'tmdb:movie:400602',
          categories: animated ? const [AnimeCategory(name: '动画')] : const [],
        );
        const line = PlaybackLine(
          id: 'device',
          episodeId: 400602001,
          providerId: 'managed',
          providerName: 'Film',
          title: '正片',
          quality: '1080P',
          format: 'HLS',
          available: true,
          clientVerified: true,
          managedLiveAction: true,
          url: 'https://film.example.com/watch.m3u8',
        );
        var lookups = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository.empty(),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              lookups++;
              return const [line];
            },
          ),
          activeVersion: () => 1,
        );
        addTearDown(controller.dispose);
        _load(
          controller,
          accountId: 'viewer',
          contextVersion: 1,
          ruleState: const RulePluginState(
            enabledIds: {'managed', 'custom:tvbox:remembered'},
            installedIds: {'managed', 'custom:tvbox:remembered'},
          ),
        );
        controller.prefetchPlayback(film, const [_episode]);
        await tester.pump();
        await tester.pump(const Duration(seconds: 8));
        expect(lookups, 1);
        expect(
          controller.prefetchedLineForEpisode(film, _episode)?.id,
          animated ? null : line.id,
        );
        expect(
          controller
              .prefetchedLineForEpisode(
                film,
                _episode,
                preferredProviderId: 'managed',
              )
              ?.id,
          animated ? null : line.id,
        );
        expect(
          controller.prefetchedLineForEpisode(
            film,
            _episode,
            preferredProviderId: 'custom:tvbox:remembered',
          ),
          isNull,
        );
        expect(
          controller.prefetchedLineForEpisode(film, _episodeFor(2)),
          isNull,
        );
        controller.applyRuleState(const RulePluginState(), contextVersion: 1);
        expect(controller.prefetchedLineForEpisode(film, _episode), isNull);
      },
    );
  }

  test(
    'detail prefetch and foreground share the same in-flight candidate probe',
    () async {
      final probe = Completer<void>();
      var probes = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(
              'shared-candidate',
              provider: 'aggregate.maccms',
              available: false,
              requiresClientProbe: true,
            ),
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              probes++;
              await probe.future;
              return _verified(line);
            },
      );
      addTearDown(() {
        if (!probe.isCompleted) probe.complete();
        controller.dispose();
      });
      _load(controller, accountId: 'account-a', contextVersion: 1);
      controller.prefetchPlayback(_subject, const [_episode]);
      await _waitUntil(() => probes == 1);
      final foreground = controller.linesForEpisodeMode(_subject, _episode);
      await Future<void>.delayed(Duration.zero);
      probe.complete();
      final lines = await foreground;
      expect(lines.any((line) => line.clientVerified), isTrue);
      expect(
        probes,
        1,
        reason:
            'detail warmup and Play must not compete for the same probe slots',
      );
    },
  );

  for (final provider in ['aggregate.maccms', 'crawler.xifan']) {
    test(
      'detail prefetch client-verifies current backend namespace $provider',
      () async {
        var probes = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              _line('modern-backend', provider: provider, serverVerified: true),
            ],
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                probes++;
                return _verified(line);
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        controller.prefetchPlayback(_subject, const [_episode]);
        await _waitUntil(
          () =>
              controller
                  .prefetchedLineForEpisode(_subject, _episode)
                  ?.clientVerified ==
              true,
        );
        expect(probes, 1);
      },
    );
  }

  for (final preferred in [false, true]) {
    test(
      'verified partial response is not cached as a full scan preferred=$preferred',
      () async {
        var fullCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              if (!expandAll) return [];
              fullCalls++;
              return [
                _line(
                  'full-$fullCalls',
                  available: false,
                  requiresClientProbe: true,
                  cacheState: fullCalls == 1 ? 'partial' : 'cold',
                ),
              ];
            },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async => _verified(line),
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        Future<List<PlaybackLine>> lookup() => controller.linesForEpisodeMode(
          _subject,
          _episode,
          expandAll: true,
          preferredProviderId: preferred ? 'rule:missing' : null,
        );
        final first = await lookup();
        expect(first.any((line) => line.available), isTrue);
        await lookup();
        expect(
          fullCalls,
          2,
          reason: 'a usable route does not make a partial source scan complete',
        );
      },
    );
  }

  test(
    'quick and full producers share a four-probe concurrency limit',
    () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      var active = 0;
      var peak = 0;
      var calls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            for (var i = 0; i < (expandAll ? 8 : 4); i++)
              _line(
                'candidate-$i',
                available: false,
                requiresClientProbe: true,
              ),
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls++;
              active++;
              if (active > peak) peak = active;
              if (calls == 4) entered.complete();
              await release.future;
              active--;
              return _verified(line);
            },
      );
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await done;
        controller.dispose();
      });
      await entered.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, 4);
      release.complete();
      final updates = await done;
      expect(calls, 8);
      expect(peak, 4);
      expect(updates.last.lines.every((line) => line.clientVerified), isTrue);
    },
  );

  test(
    'partial full responses are not cached as completed discovery',
    () async {
      var fullCalls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            if (!expandAll) return [];
            fullCalls++;
            return [
              _line(
                'full-$fullCalls',
                clientVerified: true,
                cacheState: fullCalls == 1 ? 'partial' : 'cold',
              ),
            ];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final first = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      expect(fullCalls, 2);
      expect(
        first.any((update) => update.lines.any((line) => line.id == 'full-1')),
        isTrue,
      );
      expect(first.last.lines.map((line) => line.id), contains('full-2'));
      expect(first.last.timedOut, isFalse);
      final second = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      expect(fullCalls, 2, reason: 'only the completed result is cached');
      expect(second.last.lines.map((line) => line.id), ['full-2']);
    },
  );

  test(
    'partial full discovery stays retryable when its budget is exhausted',
    () async {
      var fullCalls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            if (!expandAll) return [];
            fullCalls++;
            return [
              _line(
                'pending-$fullCalls',
                clientVerified: true,
                cacheState: 'partial',
              ),
            ];
          },
        ),
        activeVersion: () => 1,
        backendFullRefreshAttempts: 3,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final updates = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      expect(fullCalls, 3);
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.timedOut, isTrue);
      expect(
        controller.cachedBackendEntries,
        0,
        reason: 'partial routes and empty quick responses are not cached',
      );
      expect(updates.last.lines.map((line) => line.id), contains('pending-3'));
    },
  );

  test('cancelling partial discovery interrupts the refresh delay', () async {
    var fullCalls = 0;
    final token = RulePlaybackCancellationToken();
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async {
          if (!expandAll) return [];
          fullCalls++;
          return [
            _line('pending', clientVerified: true, cacheState: 'partial'),
          ];
        },
      ),
      activeVersion: () => 1,
      backendFullRefreshDelay: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final done = controller
        .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
        .toList();
    await _waitUntil(() => fullCalls == 1);
    token.cancel();
    await done.timeout(const Duration(seconds: 2));
    expect(fullCalls, 1);
  });

  test(
    'next episode publishes ready preferred route while fallback is pending',
    () async {
      final fallback = Completer<List<PlaybackLine>>();
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async => [
              _line(
                'ready-next',
                provider: 'rule:preferred',
                clientVerified: true,
              ),
            ],
        loadFallback:
            (_, _, {required excludedProviderId, cancellationToken}) =>
                fallback.future,
      );
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        rule: rule,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final warmup = controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'rule:preferred',
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final early = controller.prefetchedWarmupBundleForEpisode(
        _subject,
        _episode,
      );
      fallback.complete([]);
      await warmup;
      expect(
        early?.primary.id,
        'ready-next',
        reason: 'a slow backup must not hide a ready next episode',
      );
    },
  );

  for (final remembered in ['zeluna:one', 'zeluna:missing']) {
    test(
      'warmup keeps a distinct backup even when only one source responds ($remembered)',
      () async {
        final routes = [
          for (final id in ['first', 'second', 'third'])
            _line(id, provider: 'zeluna:one', clientVerified: true),
        ];
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async =>
                routes,
          ),
          activeVersion: () => 1,
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        await controller.prefetchPlaybackForEpisode(
          _subject,
          _episode,
          preferredProviderId: remembered,
        );
        final bundle = controller.prefetchedWarmupBundleForEpisode(
          _subject,
          _episode,
        );
        expect(bundle?.allLines, [same(routes.first), same(routes[1])]);
      },
    );
  }

  testWidgets('detail hands the checked animation winner directly to Play', (
    tester,
  ) async {
    PlaybackLine mirror(String id) => PlaybackLine(
      id: id,
      episodeId: _episode.id,
      providerId: id,
      providerName: id,
      title: id,
      quality: '1080P',
      format: 'mp4',
      url: 'https://$id.byteimg.com/video.mp4',
      available: true,
      animeMirror: true,
      animeEpisodeMirror: true,
      serverVerified: true,
      startupProfile: PlaybackStartupProfile.mp4FastStart,
      sizeBytes: 230000000,
      latency: const Duration(milliseconds: 80),
      vodSeconds: 1440,
    );
    final old = mirror('a');
    final extra = mirror('mi-15');
    final slow = Completer<void>();
    final probes = <String>[];
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [
          old,
          extra,
        ],
      ),
      activeVersion: () => 1,
      createStartupProbeClient: () =>
          MockClient((_) async => http.Response('', 404)),
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            probes.add(line.id);
            if (line == old) await slow.future;
            return line.withEvidence(outcome: ClientProbeOutcome.passed);
          },
    );
    addTearDown(() {
      slow.complete();
      controller.dispose();
    });
    _load(controller, accountId: 'account-a', contextVersion: 1);
    controller.prefetchPlayback(_subject, [_episode]);
    await tester.pump();
    expect(probes, unorderedEquals([old.id, extra.id]));
    final hit = controller.prefetchedLineForEpisode(_subject, _episode);
    expect(hit?.id, extra.id);
    expect(hit?.clientVerified, isTrue);
    expect(
      controller.prefetchedLineForEpisode(_subject, _episodeFor(2)),
      isNull,
    );
    expect(
      controller
          .prefetchedLineForEpisode(
            _subject,
            _episode,
            preferredProviderId: old.providerId,
          )
          ?.id,
      old.id,
    );
  });

  test(
    'a raw backend cache hit cannot downgrade an on-device warmup',
    () async {
      final server = _line('warm', serverVerified: true, cacheState: 'stale');
      final local = _verified(server);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            server,
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => local,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      await controller.prefetchPlaybackForEpisode(_subject, _episode);
      expect(
        controller
            .prefetchedWarmupBundleForEpisode(_subject, _episode)
            ?.primary,
        same(local),
      );
      expect(
        controller.prefetchedLineForEpisode(_subject, _episode),
        same(local),
      );
    },
  );

  test(
    'warmup preserves successful provider ahead of a faster fallback',
    () async {
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async => [
              _line(
                'preferred-next',
                provider: 'rule:preferred',
                clientVerified: true,
                latency: const Duration(milliseconds: 300),
              ),
            ],
        loadFallback:
            (_, _, {required excludedProviderId, cancellationToken}) async => [
              _line(
                'fast-fallback',
                provider: 'rule:other',
                clientVerified: true,
                latency: const Duration(milliseconds: 5),
              ),
            ],
      );
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        rule: rule,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      await controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'rule:preferred',
      );
      final bundle = controller.prefetchedWarmupBundleForEpisode(
        _subject,
        _episode,
      )!;
      expect(bundle.primary.providerId, 'rule:preferred');
      expect(bundle.fallback?.providerId, 'rule:other');
    },
  );

  test('a retirement callback cannot overwrite a newer account restore', () {
    late PlaybackDiscoveryController controller;
    var nested = false;
    controller = _controller(
      backend: _FakePlaybackRepository.empty(),
      activeVersion: () => 3,
      clearRuleRuntimeCaches: () {
        if (nested) {
          nested = false;
          _load(controller, accountId: 'C', contextVersion: 3);
        }
      },
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'A', contextVersion: 1);
    nested = true;
    expect(
      () => _load(controller, accountId: 'B', contextVersion: 2),
      throwsStateError,
    );
    expect(controller.accountId, 'C');
    expect(controller.contextVersion, 3);
    expect(controller.prefetchedLineForEpisode(_subject, _episode), isNull);
  });

  test(
    'cache cancellation leaves a synchronously restarted prefetch alive',
    () async {
      final current = RulePlaybackCancellationToken();
      final latest = RulePlaybackCancellationToken();
      final first = Completer<List<PlaybackLine>>();
      var calls = 0;
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) async {
            if (++calls == 1) return first.future;
            return [
              _line('restart', episodeId: episode.id, clientVerified: true),
            ];
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'A', contextVersion: 1);
      late Future<void> second;
      current.register(() {
        second = controller.prefetchPlaybackForEpisode(
          _subject,
          _episode,
          cancellationToken: latest,
        );
      });
      final pending = controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        cancellationToken: current,
      );
      await _waitUntil(() => calls == 1);
      try {
        controller.clearCaches();
      } finally {
        first.complete([]);
      }
      await Future.wait([pending, second]);
      expect(current.isCancelled, isTrue);
      expect(latest.isCancelled, isFalse);
      expect(
        controller.prefetchedLineForEpisode(_subject, _episode)?.id,
        'restart',
      );
    },
  );

  group('REVIEW-SPEC-001 rule-state retirement', () {
    for (final available in [true, false]) {
      test(
        'retires ${available ? 'positive' : 'negative'} cache before reset',
        () async {
          final rule = _rule.copyWith(
            id: 'fixture:review-cache',
            engine: 'tvbox-json-api',
          );
          final enabled = _enabledReviewRules([rule]);
          final disabled = enabled.copyWith(enabledIds: {});
          var resolutions = 0;
          final resolver = _ReviewRuleResolver(
            (rule, episode) async => [
              _line(
                'resolution-${++resolutions}',
                provider: rule.id,
                available: available,
              ),
            ],
          );
          final repository = RulePlaybackSourceRepository(
            repository: RulePluginRepository(extraRules: [rule]),
            ruleState: enabled,
            resolver: resolver,
            cacheNamespace: 'review-state-$available',
          );
          Future<List<PlaybackLine>> lookup() => repository.linesForEpisodeMode(
            _subject,
            _episode,
            expandAll: true,
          );
          final resets = <Future<List<PlaybackLine>>>[];
          final controller = _controller(
            backend: _FakePlaybackRepository.empty(),
            rule: repository,
            activeVersion: () => 1,
            clearRuleRuntimeCaches: () => resets.add(lookup()),
          );
          addTearDown(controller.dispose);
          _load(
            controller,
            accountId: 'account-a',
            contextVersion: 1,
            ruleState: enabled,
          );
          expect((await resets.single).single.id, 'resolution-1');
          expect((await lookup()).single.id, 'resolution-1');
          controller.applyRuleState(disabled, contextVersion: 2);
          controller.applyRuleState(enabled, contextVersion: 1);
          controller.clearCaches();
          expect(resets, hasLength(1));
          expect((await lookup()).single.id, 'resolution-1');
          controller.applyRuleState(disabled, contextVersion: 1);
          expect((await resets.last).single.id, 'resolution-2');
          controller.applyRuleState(enabled, contextVersion: 1);
          expect((await resets.last).single.id, 'resolution-3');
          expect((await lookup()).single.id, 'resolution-3');
          expect(resets, hasLength(3));
        },
      );
    }

    for (final oldFirst in [true, false]) {
      test(
        'retired flight cannot populate active cache, oldFirst=$oldFirst',
        () async {
          final rule = _rule.copyWith(
            id: 'fixture:review-flight',
            engine: 'tvbox-json-api',
          );
          final enabled = _enabledReviewRules([rule]);
          final oldEntered = Completer<void>();
          final newEntered = Completer<void>();
          final oldResult = Completer<List<PlaybackLine>>();
          final newResult = Completer<List<PlaybackLine>>();
          var calls = 0;
          final resolver = _ReviewRuleResolver((rule, episode) {
            calls++;
            if (calls == 1) {
              oldEntered.complete();
              return oldResult.future;
            }
            if (calls == 2) {
              newEntered.complete();
              return newResult.future;
            }
            return Future.value([_line('unexpected-reparse')]);
          });
          final repository = RulePlaybackSourceRepository(
            repository: RulePluginRepository(extraRules: [rule]),
            ruleState: enabled,
            resolver: resolver,
            cacheNamespace: 'review-flight-$oldFirst',
          );
          final controller = _controller(
            backend: _FakePlaybackRepository.empty(),
            rule: repository,
            activeVersion: () => 1,
          );
          addTearDown(controller.dispose);
          _load(
            controller,
            accountId: 'account-a',
            contextVersion: 1,
            ruleState: enabled,
          );
          // Keep the public caller token and request context identical; old
          // completion must never supply the new lookup's result cache.
          final token = RulePlaybackCancellationToken();
          Future<List<PlaybackLine>> lookup() =>
              repository.verifiedLinesForProvider(
                _subject,
                _episode,
                providerId: rule.id,
                cancellationToken: token,
              );
          final oldLookup = lookup();
          addTearDown(() async {
            if (!oldResult.isCompleted) oldResult.complete([_line('old')]);
            if (!newResult.isCompleted) newResult.complete([_line('new')]);
            await oldLookup;
          });
          await oldEntered.future;
          controller.applyRuleState(
            enabled.copyWith(enabledIds: {}),
            contextVersion: 1,
          );
          controller.applyRuleState(enabled, contextVersion: 1);
          if (oldFirst) {
            oldResult.complete([
              _line('old', provider: rule.id, clientVerified: true),
            ]);
            await oldLookup;
          }
          final newLookup = lookup();
          await newEntered.future.timeout(const Duration(seconds: 1));
          newResult.complete([
            _line('new', provider: rule.id, clientVerified: true),
          ]);
          expect((await newLookup).single.id, 'new');
          if (!oldFirst) {
            oldResult.complete([
              _line('old', provider: rule.id, clientVerified: true),
            ]);
            await oldLookup;
          }
          expect((await lookup()).single.id, 'new');
          expect(calls, 2);
        },
      );
    }

    test('rule-state change retires failure health demotion', () async {
      final preferred = _rule.copyWith(
        id: 'fixture:review-health-a',
        engine: 'tvbox-json-api',
        baseUrl: 'https://health-a.example',
        priority: 1,
      );
      final fallback = _rule.copyWith(
        id: 'fixture:review-health-b',
        engine: 'tvbox-json-api',
        baseUrl: 'https://health-b.example',
        priority: 2,
      );
      final rules = [preferred, fallback];
      final state = _enabledReviewRules(rules);
      final order = <String>[];
      final resolver = _ReviewRuleResolver((rule, episode) async {
        order.add(rule.id);
        return [_line('failure', provider: rule.id, available: false)];
      });
      RulePlaybackSourceRepository repository(List<RulePlugin> selected) =>
          RulePlaybackSourceRepository(
            repository: RulePluginRepository(extraRules: selected),
            ruleState: _enabledReviewRules(selected),
            resolver: resolver,
            cacheNamespace: 'review-health',
          );
      final all = repository(rules);
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        rule: all,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: state,
      );
      final preferredOnly = repository([preferred]);
      for (final number in [1, 2]) {
        await preferredOnly.linesForEpisodeMode(
          _subject,
          _episodeFor(number),
          expandAll: true,
        );
      }
      order.clear();
      await all.linesForEpisodeMode(_subject, _episodeFor(3));
      expect(
        order,
        [fallback.id],
        reason:
            'two failures cool down and skip the preferred rule in quick lookup',
      );
      controller.applyRuleState(
        state.copyWith(enabledIds: {}),
        contextVersion: 1,
      );
      controller.applyRuleState(state, contextVersion: 1);
      order.clear();
      await all.linesForEpisodeMode(_subject, _episodeFor(4));
      expect(order, [
        preferred.id,
        fallback.id,
      ], reason: 'retirement restores configured priority');
    });
  });

  test(
    'CORE-003 discovery owns repository retirement before resolver reset',
    () async {
      final rule = _rule.copyWith(
        id: 'fixture:scope-cache',
        engine: 'tvbox-json-api',
      );
      final rules = RulePluginRepository(extraRules: [rule]);
      final state = RulePluginState(
        installedIds: {rule.id},
        enabledIds: {rule.id},
        customRules: [rule],
        approvedPermissionDigests: {
          rule.id: rule.effectiveManifest.permissionDigest,
        },
      );
      final resolver = _ScopeCacheResolver();
      final repository = RulePlaybackSourceRepository(
        repository: rules,
        ruleState: state,
        resolver: resolver,
        cacheNamespace: 'discovery-scope-retirement-fixture',
      );
      Future<List<PlaybackLine>> lookup() =>
          repository.linesForEpisodeMode(_subject, _episode, expandAll: true);
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      expect((await lookup()).single.id, 'resolve-1');
      expect((await lookup()).single.id, 'resolve-1');

      var activeVersion = 1;
      final resetLookups = <Future<List<PlaybackLine>>>[];
      final controller = PlaybackDiscoveryController(
        backendRepository: (_) => _FakePlaybackRepository.empty(),
        ruleRepository: (_) => repository,
        verifyLine:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => line,
        isContextCurrent: (version) => version == activeVersion,
        clearRuleRuntimeCaches: () => resetLookups.add(lookup()),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: state,
      );
      expect((await resetLookups.single).single.id, 'resolve-2');
      controller.clearCaches();
      expect((await lookup()).single.id, 'resolve-2');
      expect(resetLookups, hasLength(1));

      activeVersion = 2;
      _load(
        controller,
        accountId: 'account-b',
        contextVersion: 2,
        ruleState: state,
      );
      expect((await resetLookups.last).single.id, 'resolve-3');
      expect(resetLookups, hasLength(2));
      controller.dispose();
      expect((await resetLookups.last).single.id, 'resolve-4');
      controller.dispose();
      expect(resetLookups, hasLength(3));
      expect(resolver.calls, 4);
    },
  );

  group('REVIEW-SPEC-002 progressive route versions', () {
    const url = 'https://media.example/video.mp4?b=2&a=1';
    const headers = {'Referer': 'https://request.example/'};
    for (final hasRules in [false, true]) {
      for (final verifiedFirst in [false, true]) {
        for (final staleProbeSucceeds in [false, true]) {
          for (final rulesFirst in hasRules ? [false, true] : [false]) {
            test(
              'rules=$hasRules verifiedFirst=$verifiedFirst staleSuccess=$staleProbeSucceeds rulesFirst=$rulesFirst',
              () async {
                final candidate = _line(
                  'route',
                  url: url,
                  headers: headers,
                  available: false,
                  requiresClientProbe: true,
                  publicHttpOnly: true,
                );
                final verified = _line(
                  'route',
                  url: url,
                  headers: headers,
                  serverVerified: true,
                  latency: const Duration(milliseconds: 10),
                );
                final pending = _line(
                  'pending',
                  available: false,
                  requiresClientProbe: true,
                );
                final before = _line('before', clientVerified: true);
                final after = _line('after', clientVerified: true);
                final added = _line('full-only', clientVerified: true);
                final ruleLine = _line('rule-line', clientVerified: true);
                final fullEntered = Completer<void>();
                final releaseFull = Completer<void>();
                final probeEntered = Completer<void>();
                final releaseProbes = Completer<void>();
                final releaseRules = Completer<void>();
                final probePublished = Completer<void>();
                final rulePublished = Completer<void>();
                final snapshots = <List<PlaybackLine>>[];
                final probeIds = <String>[];
                final modes = <bool>[];
                final controller = _controller(
                  backend: _FakePlaybackRepository(
                    load:
                        (_, _, {required expandAll, cancellationToken}) async {
                          modes.add(expandAll);
                          if (!expandAll) {
                            return [
                              before,
                              verifiedFirst ? verified : candidate,
                              pending,
                              after,
                            ];
                          }
                          fullEntered.complete();
                          await releaseFull.future;
                          return [added, verifiedFirst ? candidate : verified];
                        },
                  ),
                  rule: _FakePlaybackRepository(
                    load:
                        (_, _, {required expandAll, cancellationToken}) async =>
                            [],
                    updates: (_, _, {cancellationToken}) async* {
                      await releaseRules.future;
                      yield PlaybackLineLookupUpdate(
                        lines: [ruleLine],
                        completedRules: 1,
                        totalRules: 1,
                        phase: PlaybackLineLookupPhase.complete,
                      );
                    },
                  ),
                  activeVersion: () => 1,
                  verify:
                      (
                        line, {
                        enrichMetadata = true,
                        forceRefresh = false,
                        cancellationToken,
                      }) async {
                        probeIds.add(line.id);
                        if (line.id == 'pending') probeEntered.complete();
                        await releaseProbes.future;
                        final success =
                            line.id == 'pending' || staleProbeSucceeds;
                        return _line(
                          line.id,
                          provider: line.providerId,
                          url: line.url,
                          headers: line.headers,
                          publicHttpOnly: line.publicHttpOnly,
                          available: success,
                          clientVerified: success,
                        );
                      },
                );
                addTearDown(controller.dispose);
                _load(
                  controller,
                  accountId: 'account-a',
                  contextVersion: 1,
                  ruleState: hasRules ? _ruleState : const RulePluginState(),
                );
                final done = Completer<void>();
                final subscription = controller
                    .lineUpdatesForEpisode(_subject, _episode)
                    .listen(
                      (update) {
                        snapshots.add(update.lines);
                        if (update.lines.any(
                              (line) =>
                                  line.id == 'pending' && line.clientVerified,
                            ) &&
                            !probePublished.isCompleted) {
                          probePublished.complete();
                        }
                        if (update.lines.any(
                              (line) => line.id == ruleLine.id,
                            ) &&
                            !rulePublished.isCompleted) {
                          rulePublished.complete();
                        }
                      },
                      onError: done.completeError,
                      onDone: done.complete,
                    );
                addTearDown(() async {
                  if (!releaseFull.isCompleted) releaseFull.complete();
                  if (!releaseProbes.isCompleted) releaseProbes.complete();
                  if (!releaseRules.isCompleted) releaseRules.complete();
                  await subscription.cancel();
                });
                await fullEntered.future.timeout(const Duration(seconds: 3));
                expect(snapshots.single.map((line) => line.id), [
                  'before',
                  'route',
                  'pending',
                  'after',
                ]);
                releaseFull.complete();
                await probeEntered.future.timeout(const Duration(seconds: 3));
                if (hasRules && rulesFirst) {
                  releaseRules.complete();
                  await rulePublished.future.timeout(
                    const Duration(seconds: 3),
                  );
                }
                releaseProbes.complete();
                await probePublished.future.timeout(const Duration(seconds: 3));
                if (!releaseRules.isCompleted) releaseRules.complete();
                await done.future.timeout(const Duration(seconds: 3));
                final authoritative = snapshots.last;
                expect(authoritative.where((line) => line.id == 'route'), [
                  same(verified),
                ]);
                expect(
                  probeIds,
                  [if (!verifiedFirst) 'route', 'pending'],
                  reason:
                      'quick probes start immediately but a superseded probe cannot overwrite the full result',
                );
                expect(modes, [false, true]);
                expect(authoritative.map((line) => line.id), [
                  'before',
                  'route',
                  'pending',
                  'after',
                  'full-only',
                  if (hasRules) 'rule-line',
                ]);
                for (final snapshot in snapshots.skip(1)) {
                  expect(snapshot.where((line) => line.id == 'route'), [
                    same(verified),
                  ]);
                }
                expect(verified.url, url);
                expect(verified.headers, headers);
              },
            );
          }
        }
      }
    }

    for (final hasRules in [false, true]) {
      for (final distinct in ['headers', 'signed-url', 'provider', 'episode']) {
        test(
          'rules=$hasRules same ID keeps distinct $distinct request while its peer probe fails',
          () async {
            final candidate = _line(
              'shared-id',
              url: url,
              headers: headers,
              available: false,
              requiresClientProbe: true,
              publicHttpOnly: true,
            );
            final full = _line(
              'shared-id',
              url: distinct == 'signed-url'
                  ? 'https://media.example/video.mp4?a=1&b=2'
                  : url,
              headers: distinct == 'headers'
                  ? {'Referer': 'https://other.example/'}
                  : headers,
              provider: distinct == 'provider'
                  ? 'zeluna:other'
                  : candidate.providerId,
              episodeId: distinct == 'episode' ? _episode.id + 1 : _episode.id,
              serverVerified: true,
              latency: const Duration(milliseconds: 10),
            );
            final probeEntered = Completer<void>();
            final releaseProbe = Completer<void>();
            final controller = _controller(
              backend: _FakePlaybackRepository(
                load: (_, _, {required expandAll, cancellationToken}) async => [
                  expandAll ? full : candidate,
                ],
              ),
              rule: _FakePlaybackRepository.empty(),
              activeVersion: () => 1,
              verify:
                  (
                    line, {
                    enrichMetadata = true,
                    forceRefresh = false,
                    cancellationToken,
                  }) async {
                    expect(line, same(candidate));
                    probeEntered.complete();
                    await releaseProbe.future;
                    return candidate;
                  },
            );
            addTearDown(controller.dispose);
            _load(
              controller,
              accountId: 'account-a',
              contextVersion: 1,
              ruleState: hasRules ? _ruleState : const RulePluginState(),
            );
            final updates = controller
                .lineUpdatesForEpisode(_subject, _episode)
                .toList();
            addTearDown(() async {
              if (!releaseProbe.isCompleted) releaseProbe.complete();
              await updates;
            });
            await probeEntered.future.timeout(const Duration(seconds: 3));
            releaseProbe.complete();
            final inventory = (await updates).last.lines;
            expect(inventory, [
              same(candidate),
              if (distinct != 'episode') same(full),
            ]);
            expect(full.available, isTrue);
            if (distinct == 'episode') {
              // The other episode keeps its own route and original evidence.
              final other = await controller.linesForEpisodeMode(
                _subject,
                _episodeFor(2),
                expandAll: true,
              );
              expect(other, [same(full)]);
            }
          },
        );
      }
    }
  });

  group('REVIEW-STD-002 ordinary request writeback', () {
    const url = 'https://media.example/video.mp4?b=2&a=1';
    const headers = {'Referer': 'https://request.example/'};
    for (final mode in ['full', 'warmup']) {
      for (final distinct in [
        'headers',
        'signed-url',
        'provider',
        'episode',
        'same-request',
      ]) {
        for (final probeSucceeds in [false, true]) {
          test('$mode $distinct probeSuccess=$probeSucceeds', () async {
            final warmup = mode == 'warmup';
            final hasPeer = distinct != 'same-request';
            final sameEpisodePeer = hasPeer && distinct != 'episode';
            // A single already-available route still awaits its real probe;
            // with a peer, only B is initially playable, so warmup cannot exit.
            final initiallyVerified = !hasPeer && !probeSucceeds;
            final candidate = _line(
              'shared-id',
              url: url,
              headers: headers,
              available: initiallyVerified,
              serverVerified: initiallyVerified,
              requiresClientProbe: true,
              publicHttpOnly: true,
            );
            final peer = _line(
              'shared-id',
              url: distinct == 'signed-url'
                  ? 'https://media.example/video.mp4?a=1&b=2'
                  : url,
              headers: distinct == 'headers'
                  ? {'Referer': 'https://other.example/'}
                  : headers,
              provider: distinct == 'provider'
                  ? 'zeluna:other'
                  : candidate.providerId,
              episodeId: distinct == 'episode' ? _episode.id + 1 : _episode.id,
              serverVerified: true,
              latency: const Duration(milliseconds: 10),
            );
            final probed = _line(
              candidate.id,
              provider: candidate.providerId,
              episodeId: candidate.episodeId,
              url: url,
              headers: headers,
              publicHttpOnly: true,
              available: probeSucceeds,
              clientVerified: probeSucceeds,
              latency: const Duration(milliseconds: 5),
            );
            final probeEntered = Completer<void>();
            final releaseProbe = Completer<void>();
            var backendCalls = 0;
            var probeCalls = 0;
            final controller = _controller(
              backend: _FakePlaybackRepository(
                load: (_, _, {required expandAll, cancellationToken}) async {
                  backendCalls++;
                  expect(expandAll, !warmup);
                  return [candidate, if (hasPeer) peer];
                },
              ),
              activeVersion: () => 1,
              verify:
                  (
                    line, {
                    enrichMetadata = true,
                    forceRefresh = false,
                    cancellationToken,
                  }) async {
                    expect(line, same(candidate));
                    probeCalls++;
                    if (!probeEntered.isCompleted) probeEntered.complete();
                    await releaseProbe.future;
                    return probed;
                  },
            );
            addTearDown(controller.dispose);
            _load(controller, accountId: 'account-a', contextVersion: 1);
            Future<List<PlaybackLine>> lookup() =>
                controller.linesForEpisodeMode(
                  _subject,
                  _episode,
                  expandAll: !warmup,
                  lookupIntent: warmup
                      ? PlaybackLookupIntent.warmup
                      : PlaybackLookupIntent.interactive,
                );
            var returned = false;
            final first = lookup().then((lines) {
              returned = true;
              return lines;
            });
            addTearDown(() async {
              if (!releaseProbe.isCompleted) releaseProbe.complete();
              await first;
            });
            await probeEntered.future.timeout(const Duration(seconds: 3));
            expect(returned, isFalse, reason: 'must reach the probe writeback');
            releaseProbe.complete();
            final expected = [
              if (!warmup || probeSucceeds) same(probed),
              if (sameEpisodePeer) same(peer),
            ];
            final result = await first.timeout(const Duration(seconds: 3));
            expect(result, expected);
            expect(result.where((line) => line.available), [
              if (probeSucceeds) same(probed),
              if (sameEpisodePeer) same(peer),
            ]);
            // Read the same public lookup again. The cache retains a distinct
            // peer for the same episode. No other episode can prop up a warmup.
            final evicted = warmup && !sameEpisodePeer && !probeSucceeds;
            expect(controller.cachedBackendEntries, evicted ? 0 : 1);
            expect(
              await lookup().timeout(const Duration(seconds: 3)),
              expected,
            );
            expect(backendCalls, evicted ? 2 : 1);
            // Full lookup retains its existing success-only cache-write policy;
            // warmup caches only reusable results. Do not broaden semantics.
            expect(probeCalls, evicted || (!warmup && !probeSucceeds) ? 2 : 1);
            if (distinct == 'episode') {
              expect(peer.available, isTrue);
              final other = await controller.linesForEpisodeMode(
                _subject,
                _episodeFor(2),
                expandAll: !warmup,
                lookupIntent: warmup
                    ? PlaybackLookupIntent.warmup
                    : PlaybackLookupIntent.interactive,
              );
              expect(other, [same(peer)]);
            }
          });
        }
      }
    }
  });

  group('CORE-002 request equivalence', () {
    const url = 'https://media.example/video.m3u8?b=2&a=1';
    for (final name in ['Referer', 'Origin', 'Authorization', 'Cookie']) {
      test('retains distinct $name contexts and original IDs in order', () {
        final first = _line('first', url: url, headers: {name: 'fixture-a'});
        final second = _line('second', url: url, headers: {name: 'fixture-b'});
        final merged = mergePlaybackLines([first, second, first]);
        expect(merged, [first, second]);
        expect(merged.map((line) => line.id), ['first', 'second']);
      });
    }

    test('preserves source names, request bytes and episode boundaries', () {
      final first = _line(
        'slot',
        provider: '源A',
        url: url,
        headers: const {'Range': 'bytes=0-99'},
      );
      final others = [
        _line('slot', provider: '源C-3', url: url, headers: first.headers),
        _line(
          'slot',
          provider: '源A',
          url: url,
          episodeId: first.episodeId + 1,
          headers: first.headers,
        ),
        _line(
          'slot',
          provider: '源A',
          url: url,
          headers: const {'range': 'bytes=100-199'},
        ),
      ];
      final result = mergePlaybackLines([first, ...others, first]);
      expect(result, [same(first), ...others]);
      final checked = _line(
        'slot',
        provider: '源A',
        url: url,
        headers: first.headers,
        clientVerified: true,
      );
      expect(upsertPlaybackLine(result, checked), [same(checked), ...others]);
    });

    test('retains distinct trust constraints', () {
      final lines = [
        _line('unverified', url: url),
        _line('public-only', url: url, publicHttpOnly: true),
        _line('server-verified', url: url, serverVerified: true),
        _line('client-verified', url: url, clientVerified: true),
        _line('needs-probe', url: url, requiresClientProbe: true),
      ];
      expect(mergePlaybackLines(lines), lines);
    });

    test('equivalent headers upgrade in place without changing signed URL', () {
      final first = _line(
        'first',
        url: url,
        available: false,
        headers: {'Referer': 'https://example.com/', 'X-Test': 'yes'},
      );
      final other = _line('other');
      final upgraded = _line(
        'upgraded',
        url: url,
        headers: {'x-test': 'yes', 'referer': 'https://example.com/'},
      );
      final duplicate = _line(
        'duplicate',
        url: url,
        headers: {'X-TEST': 'yes', 'REFERER': 'https://example.com/'},
      );
      expect(mergePlaybackLines([first, other, upgraded, duplicate]), [
        upgraded,
        other,
      ]);
      expect(upgraded.url, url);
      expect(
        mergePlaybackLines([
          upgraded,
          _line('reordered', url: 'https://media.example/video.m3u8?a=1&b=2'),
        ]),
        hasLength(2),
      );
    });

    test('empty URLs retain provider and line placeholder identity', () {
      final first = _line('missing', url: '');
      final second = _line('missing', url: '', provider: 'other');
      final third = _line('another', url: '');
      expect(mergePlaybackLines([first, second, third, first]), [
        first,
        second,
        third,
      ]);
    });
  });

  test(
    'a batch of probes only revisits headers for matching route IDs',
    () async {
      Future<int> run(int count) async {
        final observed = _ObservedHeaders();
        final untouched = _line(
          'peer',
          serverVerified: true,
          headers: observed,
        );
        final backend = _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            for (var i = 0; i < count; i++)
              _line(
                'shared',
                headers: {'X-Slot': '$i'},
                available: false,
                requiresClientProbe: true,
              ),
            untouched,
          ],
        );
        final controller = _controller(
          backend: backend,
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                final slot = line.headers['X-Slot']!;
                return _line(
                  line.id,
                  headers: {'x-slot': slot},
                  available: false,
                  cacheState: 'checked-$slot',
                );
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'fixture', contextVersion: 1);
        final result = await controller.downloadLinesForEpisode(
          _subject,
          _episode,
        );
        expect(result.last, same(untouched));
        expect(result.map((line) => line.cacheState), [
          for (var i = 0; i < count; i++) 'checked-$i',
          '',
        ]);
        return observed.scans;
      }

      final single = await run(1);
      final batch = await run(12);
      expect(batch, lessThanOrEqualTo(single + 1));
    },
  );

  test(
    'CORE-002 verification updates a route without duplicating its ID',
    () async {
      final candidate = _line(
        'candidate',
        available: false,
        requiresClientProbe: true,
      );
      final verified = _line('candidate', clientVerified: true);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            candidate,
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => verified,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      expect(await controller.linesForEpisodeMode(_subject, _episode), [
        verified,
      ]);
    },
  );

  for (final mode in ['expanded', 'progressive', 'warmup']) {
    test('CORE-002 $mode retains distinct header variants', () async {
      final variants = [
        _line(
          'first-context',
          url: 'https://media.example/video.mp4',
          headers: {'Referer': 'https://first.example/'},
          clientVerified: true,
        ),
        _line(
          'second-context',
          url: 'https://media.example/video.mp4',
          headers: {'Referer': 'https://second.example/'},
          clientVerified: true,
        ),
      ];
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              variants,
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final List<PlaybackLine> lines;
      if (mode == 'progressive') {
        final updates = await controller
            .lineUpdatesForEpisode(_subject, _episode)
            .toList();
        lines = updates.last.lines;
      } else {
        lines = await controller.linesForEpisodeMode(
          _subject,
          _episode,
          expandAll: mode == 'expanded',
          lookupIntent: mode == 'warmup'
              ? PlaybackLookupIntent.warmup
              : PlaybackLookupIntent.interactive,
        );
      }
      expect(lines.map((line) => line.id), ['first-context', 'second-context']);
    });
  }

  for (final preferred in <String?>[null, 'zeluna:preferred']) {
    test(
      'expanded lookup retains all routes with preference $preferred',
      () async {
        final requestedModes = <bool>[];
        final backend = _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            requestedModes.add(expandAll);
            if (preferred != null) {
              await Future<void>.delayed(const Duration(seconds: 7));
            }
            return List.generate(
              58,
              (i) => _line(
                'route-$i',
                provider: i == 0 ? 'zeluna:preferred' : 'zeluna:anich',
                available: i < 2,
                serverVerified: i < 2,
              ),
            );
          },
        );
        final controller = _controller(
          backend: backend,
          activeVersion: () => 1,
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final lines = await controller.linesForEpisodeMode(
          _subject,
          _episode,
          expandAll: true,
          preferredProviderId: preferred,
        );
        expect(requestedModes, [true]);
        expect(
          lines.map((line) => line.id).toSet(),
          List.generate(58, (i) => 'route-$i').toSet(),
        );
      },
    );
  }

  test(
    'old-account backend result cannot publish or populate the cache',
    () async {
      var activeVersion = 1;
      var calls = 0;
      final oldResult = Completer<List<PlaybackLine>>();
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) {
          calls++;
          return calls == 1
              ? oldResult.future
              : Future.value(<PlaybackLine>[_line('new-account')]);
        },
      );
      final controller = _controller(
        backend: backend,
        activeVersion: () => activeVersion,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      final oldLookup = controller.linesForEpisodeMode(_subject, _episode);
      await _waitUntil(() => calls == 1);
      activeVersion = 2;
      _load(controller, accountId: 'account-b', contextVersion: 2);
      oldResult.complete(<PlaybackLine>[_line('old-account')]);

      expect(await oldLookup, isEmpty);
      expect(controller.cachedBackendEntries, 0);
      final current = await controller.linesForEpisodeMode(_subject, _episode);
      expect(current.single.id, 'new-account');
      expect(
        calls,
        2,
        reason: 'the same episode must not reuse account A cache',
      );
    },
  );

  test('old-account rule result is rejected after a scope switch', () async {
    var activeVersion = 1;
    final ruleResult = Completer<List<PlaybackLine>>();
    var ruleCalls = 0;
    final controller = _controller(
      backend: _FakePlaybackRepository.empty(),
      rule: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) {
          ruleCalls++;
          return ruleResult.future;
        },
      ),
      activeVersion: () => activeVersion,
    );
    addTearDown(controller.dispose);
    _load(
      controller,
      accountId: 'account-a',
      contextVersion: 1,
      ruleState: _ruleState,
    );

    final lookup = controller.linesForEpisodeMode(_subject, _episode);
    await _waitUntil(() => ruleCalls == 1);
    activeVersion = 2;
    _load(controller, accountId: 'account-b', contextVersion: 2);
    ruleResult.complete(<PlaybackLine>[_line('old-rule', provider: 'rule')]);

    expect(await lookup, isEmpty);
  });

  test(
    'expanded lookup includes enabled rule lines when backend is already playable',
    () async {
      var ruleCalls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              <PlaybackLine>[_line('backend-line', provider: 'zeluna:backend')],
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            ruleCalls++;
            return <PlaybackLine>[
              _line('enabled-rule-line', provider: 'rule:enabled'),
            ];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );

      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        expandAll: true,
      );

      expect(ruleCalls, 1);
      expect(
        lines.map((line) => line.id),
        containsAll(<String>['backend-line', 'enabled-rule-line']),
      );
    },
  );

  for (final preferred in <String?>[null, 'zeluna:preferred']) {
    testWidgets('cold quick reply survives the server budget ($preferred)', (
      tester,
    ) async {
      final reply = Completer<List<PlaybackLine>>();
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) => reply.future,
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final lookup = controller.linesForEpisode(
        _subject,
        _episode,
        preferredProviderId: preferred,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 7800));
      final route = _line(
        'late',
        provider: 'zeluna:preferred',
        serverVerified: true,
      );
      reply.complete([route]);
      await tester.pump();
      expect(await lookup, [route]);
    });
  }

  for (final remembered in [false, true]) {
    testWidgets(
      'animation waits for a late primary with a verified backup (saved=$remembered)',
      (tester) async {
        final backend = Completer<List<PlaybackLine>>();
        final ordinary = _line(
          'rule',
          provider: _rule.id,
          clientVerified: true,
        );
        final primary = _line(
          'domestic',
          provider: '源C-1',
          serverVerified: true,
          animeMirror: true,
          format: 'mp4',
          url: 'https://a.byteimg.com/m.mp4',
        );
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) =>
                backend.future,
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              ordinary,
            ],
          ),
          activeVersion: () => 1,
        );
        addTearDown(controller.dispose);
        _load(
          controller,
          accountId: 'a',
          contextVersion: 1,
          ruleState: _ruleState,
        );
        List<PlaybackLine>? result;
        final lookup = controller
            .linesForEpisode(
              _subject.copyWith(
                source: 'tmdb:movie:7',
                categories: const [AnimeCategory(name: '动画')],
              ),
              _episode,
              preferredProviderId: remembered ? _rule.id : null,
            )
            .then((lines) => result = lines);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1000));
        await tester.pump(const Duration(milliseconds: 2400));
        expect(result, isNull);
        backend.complete([primary]);
        await tester.pump();
        expect(result, isNotNull);
        expect(rankPlaybackLinesForStartup(await lookup).first.id, primary.id);
      },
    );
  }

  for (final remembered in [false, true]) {
    testWidgets(
      'single verified route escapes a stalled peer (remembered=$remembered)',
      (tester) async {
        final backend = Completer<List<PlaybackLine>>();
        final rule = Completer<List<PlaybackLine>>();
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) =>
                backend.future,
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) =>
                rule.future,
          ),
          activeVersion: () => 1,
        );
        _load(
          controller,
          accountId: 'account-a',
          contextVersion: 1,
          ruleState: _ruleState,
        );
        List<PlaybackLine>? result;
        final lookup = controller
            .linesForEpisode(
              _subject.copyWith(source: 'tmdb:tv:7'),
              _episode,
              preferredProviderId: remembered ? 'zeluna:previous' : null,
            )
            .then((lines) {
              result = lines;
            });
        try {
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          if (remembered) {
            rule.complete([
              _line('ready', provider: _rule.id, clientVerified: true),
            ]);
          } else {
            backend.complete([_line('ready', serverVerified: true)]);
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 700));
          expect(result?.single.id, 'ready');
          expect((remembered ? backend : rule).isCompleted, isFalse);
        } finally {
          if (!backend.isCompleted) backend.complete([]);
          if (!rule.isCompleted) rule.complete([]);
          await tester.pump();
          await tester.pump(const Duration(seconds: 22));
          await lookup;
          controller.dispose();
        }
      },
    );
  }

  for (final saved in [false, true]) {
    testWidgets(
      'a late ordinary rule cannot restart the primary clock (saved=$saved)',
      (tester) async {
        final backend = Completer<List<PlaybackLine>>();
        final rule = Completer<List<PlaybackLine>>();
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) =>
                backend.future,
          ),
          rule: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) =>
                rule.future,
          ),
          activeVersion: () => 1,
        );
        _load(
          controller,
          accountId: 'guest',
          contextVersion: 1,
          ruleState: _ruleState,
        );
        List<PlaybackLine>? result;
        final lookup = controller
            .linesForEpisode(
              _subject,
              _episode,
              preferredProviderId: saved ? _rule.id : null,
            )
            .then((lines) => result = lines);
        try {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 1000));
          await tester.pump(const Duration(milliseconds: 3800));
          rule.complete([
            _line('ordinary', provider: _rule.id, clientVerified: true),
          ]);
          await tester.pump();
          expect(result, isNull);
          await tester.pump(const Duration(milliseconds: 201));
          expect(result?.first.id, 'ordinary');
          expect(backend.isCompleted, isFalse);
        } finally {
          backend.complete([]);
          await tester.pump();
          await tester.pump(const Duration(seconds: 21));
          await lookup;
          controller.dispose();
        }
      },
    );
  }

  testWidgets('cold quick reply still has a bounded deadline', (tester) async {
    final reply = Completer<List<PlaybackLine>>();
    RulePlaybackCancellationToken? request;
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) {
          request = cancellationToken;
          return reply.future;
        },
      ),
      activeVersion: () => 1,
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    List<PlaybackLine>? result;
    final lookup = controller.linesForEpisode(_subject, _episode).then((lines) {
      result = lines;
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(result, isEmpty);
    expect(request?.isCancelled, isTrue);
    reply.complete([_line('late', serverVerified: true)]);
    await tester.pump();
    await lookup;
    expect(controller.cachedBackendEntries, 0);
  });

  test(
    'quick lookup still returns a playable backend line without waiting for rules',
    () async {
      var ruleCalls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              <PlaybackLine>[_line('backend-line', provider: 'zeluna:backend')],
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            ruleCalls++;
            return <PlaybackLine>[
              _line('enabled-rule-line', provider: 'rule:enabled'),
            ];
          },
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );

      final lines = await controller.linesForEpisodeMode(_subject, _episode);

      expect(ruleCalls, 0);
      expect(lines.map((line) => line.id), <String>['backend-line']);
    },
  );

  test(
    'cancellation suppresses a late progressive verification result',
    () async {
      final verification = Completer<void>();
      var verifyCalls = 0;
      final candidate = _line(
        'candidate',
        available: false,
        serverVerified: true,
      );
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [
          candidate,
        ],
      );
      final controller = _controller(
        backend: backend,
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              verifyCalls++;
              await verification.future;
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final token = RulePlaybackCancellationToken();
      final updates = controller
          .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
          .toList();
      await _waitUntil(() => verifyCalls == 1);

      token.cancel();
      verification.complete();
      final snapshots = await updates;

      expect(snapshots, hasLength(2));
      expect(
        snapshots.every((update) => !update.lines.single.clientVerified),
        isTrue,
      );
    },
  );

  test(
    'progressive verification publishes in completion order then completes',
    () async {
      final firstGate = Completer<void>();
      final secondGate = Completer<void>();
      var verifyCalls = 0;
      final first = _line('first', available: false, serverVerified: true);
      final second = _line('second', available: false, serverVerified: true);
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [
          first,
          second,
        ],
      );
      final controller = _controller(
        backend: backend,
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              verifyCalls++;
              await (line.id == 'first' ? firstGate.future : secondGate.future);
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      await _waitUntil(() => verifyCalls == 2);

      secondGate.complete();
      await _waitUntil(
        () => snapshots.any(
          (update) => update.lines.any(
            (line) => line.id == 'second' && line.clientVerified,
          ),
        ),
      );
      firstGate.complete();
      await done;

      final verifiedSnapshots = snapshots
          .where((update) => update.lines.any((line) => line.clientVerified))
          .toList(growable: false);
      expect(
        verifiedSnapshots.first.lines
            .singleWhere((line) => line.id == 'second')
            .clientVerified,
        isTrue,
      );
      expect(
        verifiedSnapshots.first.lines
            .singleWhere((line) => line.id == 'first')
            .clientVerified,
        isFalse,
      );
      expect(
        verifiedSnapshots.last.lines.every((line) => line.clientVerified),
        isTrue,
      );
      expect(snapshots.last.phase, PlaybackLineLookupPhase.complete);
    },
  );

  test(
    'retiring an account stops its expanded rules without cancelling the caller',
    () async {
      var version = 1;
      final release = Completer<void>();
      RulePlaybackCancellationToken? rules;
      final caller = RulePlaybackCancellationToken();
      final controller = _controller(
        activeVersion: () => version,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              const [],
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              const [],
          updates: (_, _, {cancellationToken}) async* {
            rules = cancellationToken;
            await release.future;
            yield PlaybackLineLookupUpdate(
              lines: [_line('retired', provider: 'rule:enabled')],
              completedRules: 1,
              totalRules: 1,
              phase: PlaybackLineLookupPhase.complete,
            );
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final updates = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode, cancellationToken: caller)
          .forEach(updates.add);
      await _waitUntil(() => rules != null && updates.isNotEmpty);
      version = 2;
      _load(
        controller,
        accountId: 'account-b',
        contextVersion: 2,
        ruleState: _ruleState,
      );
      final retired = rules!.isCancelled;
      release.complete();
      await done;
      expect(caller.isCancelled, isFalse);
      expect(retired, isTrue);
      expect(updates.expand((u) => u.lines), isEmpty);
    },
  );

  test(
    'leaving an expanded scan releases both sources while neither replies',
    () async {
      final backendRelease = Completer<void>();
      final rulesRelease = Completer<void>();
      final caller = RulePlaybackCancellationToken();
      final active = <RulePlaybackCancellationToken>[];
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            active.add(cancellationToken!);
            await backendRelease.future;
            return const [];
          },
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              const [],
          updates: (_, _, {cancellationToken}) async* {
            active.add(cancellationToken!);
            await rulesRelease.future;
            yield const PlaybackLineLookupUpdate(
              lines: [],
              completedRules: 1,
              totalRules: 1,
              phase: PlaybackLineLookupPhase.complete,
            );
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final subscription = controller
          .lineUpdatesForEpisode(_subject, _episode, cancellationToken: caller)
          .listen((_) {});
      await _waitUntil(() => active.length == 3);
      final done = subscription.cancel();
      await Future<void>.delayed(Duration.zero);
      final retired = active.where((t) => t.isCancelled).length;
      rulesRelease.complete();
      backendRelease.complete();
      await done;
      expect(caller.isCancelled, isFalse);
      expect(retired, 3);
    },
  );

  test(
    'a resolved rule is reported once even when later probes arrive',
    () async {
      final release = Completer<void>();
      final controller = _controller(
        activeVersion: () => 1,
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            await release.future;
            return [_line('fresh', serverVerified: true)];
          },
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              const [],
          updates: (_, _, {cancellationToken}) async* {
            yield PlaybackLineLookupUpdate(
              lines: [_line('local', provider: 'rule:enabled')],
              resolvedProviderId: 'rule:enabled',
              completedRules: 1,
              totalRules: 1,
              phase: PlaybackLineLookupPhase.verification,
            );
          },
        ),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final updates = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(updates.add);
      await _waitUntil(() => updates.isNotEmpty);
      release.complete();
      await done;
      expect(
        updates.last.lines.map((l) => l.id),
        unorderedEquals(['local', 'fresh']),
      );
      expect(updates.map((u) => u.resolvedProviderId).nonNulls, [
        'rule:enabled',
      ]);
    },
  );

  test(
    'enabled rule lookup publishes before slow backend verification completes',
    () async {
      final verification = Completer<void>();
      var verifyCalls = 0;
      var ruleStreamCalls = 0;
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [
          _line('slow-backend', available: false, serverVerified: true),
        ],
      );
      final rule = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        updates: (_, _, {cancellationToken}) async* {
          ruleStreamCalls++;
          yield PlaybackLineLookupUpdate(
            lines: <PlaybackLine>[
              _line('enabled-rule-line', provider: 'rule:enabled'),
            ],
            completedRules: 1,
            totalRules: 1,
            phase: PlaybackLineLookupPhase.complete,
          );
        },
      );
      final controller = _controller(
        backend: backend,
        rule: rule,
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              verifyCalls++;
              await verification.future;
              return _verified(line);
            },
      );
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      addTearDown(() async {
        if (!verification.isCompleted) verification.complete();
        await done;
        controller.dispose();
      });

      await _waitUntil(() => verifyCalls == 1);

      expect(ruleStreamCalls, 1);
      await _waitUntil(
        () => snapshots.any(
          (update) =>
              update.lines.any((line) => line.id == 'enabled-rule-line'),
        ),
      );
      expect(verification.isCompleted, isFalse);

      verification.complete();
      await done;
    },
  );

  test('a new partial route is checked before the next full reply', () async {
    final full = Completer<List<PlaybackLine>>();
    var calls = 0;
    final probed = <String>[];
    final candidate = _line(
      'early',
      available: false,
      requiresClientProbe: true,
      cacheState: 'partial',
    );
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async {
          if (!expandAll) return [];
          if (++calls == 1) return [candidate];
          return full.future;
        },
      ),
      activeVersion: () => 1,
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            probed.add(line.id);
            return _verified(line);
          },
    );
    _load(controller, accountId: 'a', contextVersion: 1);
    final updates = <PlaybackLineLookupUpdate>[];
    final done = controller
        .lineUpdatesForEpisode(_subject, _episode)
        .forEach(updates.add);
    addTearDown(() async {
      if (!full.isCompleted) full.complete([]);
      await done;
      controller.dispose();
    });
    await _waitUntil(
      () =>
          calls == 2 &&
          updates.any((u) => u.lines.any((l) => l.clientVerified)),
    );
    expect(full.isCompleted, isFalse);
    full.complete([
      _line('early', available: false, requiresClientProbe: true),
      _line('extra', clientVerified: true),
    ]);
    await done;
    expect(probed, ['early']);
    expect(
      updates.last.lines.where((l) => l.available).map((l) => l.id),
      unorderedEquals(['early', 'extra']),
    );
    expect(updates.last.timedOut, isFalse);
  });

  test(
    'an empty follow-up is not proof that a pending search is complete',
    () async {
      var calls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            if (!expandAll) return [];
            return switch (++calls) {
              1 => [
                _line('early', clientVerified: true, cacheState: 'partial'),
              ],
              2 => [],
              _ => [_line('late', clientVerified: true)],
            };
          },
        ),
        activeVersion: () => 1,
        backendFullRefreshAttempts: 3,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'a', contextVersion: 1);
      final last = await controller
          .lineUpdatesForEpisode(_subject, _episode)
          .last;
      expect(calls, 3);
      expect(last.lines.map((l) => l.id), unorderedEquals(['early', 'late']));
      expect(last.timedOut, isFalse);
    },
  );

  test(
    'quick candidates become playable while full discovery is pending',
    () async {
      final full = Completer<List<PlaybackLine>>();
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              expandAll
              ? full.future
              : [_line('quick', available: false, requiresClientProbe: true)],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => _verified(line),
      );
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      addTearDown(() async {
        if (!full.isCompleted) full.complete([]);
        await done;
        controller.dispose();
      });
      await _waitUntil(
        () => snapshots.any(
          (update) => update.lines.any(
            (line) => line.id == 'quick' && line.clientVerified,
          ),
        ),
      );
      expect(full.isCompleted, isFalse);
      full.complete([]);
      await done;
      expect(snapshots.last.lines.single.available, isTrue);
      expect(snapshots.last.phase, PlaybackLineLookupPhase.complete);
    },
  );

  test(
    'full routes publish while quick verification is pending without duplicate probes',
    () async {
      final quickProbe = Completer<void>();
      final calls = <String>[];
      final candidate = _line(
        'quick',
        available: false,
        requiresClientProbe: true,
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            candidate,
            if (expandAll) _line('full', clientVerified: true),
          ],
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              calls.add(line.id);
              await quickProbe.future;
              return _verified(line);
            },
      );
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      addTearDown(() async {
        if (!quickProbe.isCompleted) quickProbe.complete();
        await done;
        controller.dispose();
      });
      await _waitUntil(
        () => snapshots.any(
          (update) =>
              update.lines.any((line) => line.id == 'full' && line.available),
        ),
      );
      expect(quickProbe.isCompleted, isFalse);
      quickProbe.complete();
      await done;
      expect(calls, ['quick']);
      expect(snapshots.last.lines.every((line) => line.available), isTrue);
    },
  );

  for (final placeholders in [false, true]) {
    test(
      'expansion reuses a matching empty quick attempt once (placeholders=$placeholders)',
      () async {
        var quickCalls = 0;
        var fullCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async {
              if (expandAll) {
                fullCalls++;
                return [_line('ready', clientVerified: true)];
              }
              quickCalls++;
              return [
                if (placeholders) _line('missing', available: false, url: ''),
              ];
            },
          ),
          activeVersion: () => 1,
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final token = RulePlaybackCancellationToken();
        final quick = await controller.linesForEpisode(
          _subject,
          _episode,
          cancellationToken: token,
        );
        expect(quick.where((line) => line.available), isEmpty);
        expect(quickCalls, 1);
        final result = await controller
            .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
            .last;
        expect(
          quickCalls,
          1,
          reason: 'the first empty lookup was already made',
        );
        expect(fullCalls, 1);
        expect(result.lines.where((line) => line.available).single.id, 'ready');
        await controller
            .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
            .drain<void>();
        expect(quickCalls, 2, reason: 'a new scan must remain retryable');
        await controller.linesForEpisode(
          _subject,
          _episode,
          cancellationToken: token,
        );
        await controller
            .lineUpdatesForEpisode(
              _subject,
              _episode,
              cancellationToken: RulePlaybackCancellationToken(),
            )
            .drain<void>();
        expect(
          quickCalls,
          4,
          reason: 'different player requests stay independent',
        );
      },
    );
  }

  test(
    'expansion publishes rules and full results during a stalled quick request',
    () async {
      final slow = Completer<List<PlaybackLine>>();
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async =>
              expandAll ? [_line('full', clientVerified: true)] : slow.future,
        ),
        rule: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [],
          updates: (_, _, {cancellationToken}) async* {
            yield PlaybackLineLookupUpdate(
              lines: [
                _line(
                  'rule-fast',
                  provider: 'rule:enabled',
                  clientVerified: true,
                ),
              ],
              completedRules: 1,
              totalRules: 1,
              phase: PlaybackLineLookupPhase.complete,
            );
          },
        ),
        activeVersion: () => 1,
      );
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final visible = <String>{};
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(
            (snapshot) => visible.addAll(snapshot.lines.map((l) => l.id)),
          );
      addTearDown(() async {
        if (!slow.isCompleted) slow.complete([]);
        await done;
        controller.dispose();
      });
      await _waitUntil(() => visible.containsAll(['full', 'rule-fast']));
      expect(slow.isCompleted, isFalse);
      slow.complete([_line('quick-later', clientVerified: true)]);
      await done;
      expect(visible, containsAll(['full', 'rule-fast', 'quick-later']));
    },
  );

  test(
    'enabled rules publish before slow full backend discovery completes',
    () async {
      final expanded = Completer<List<PlaybackLine>>();
      var fullCalls = 0;
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async {
          if (expandAll) {
            fullCalls++;
            return expanded.future;
          }
          return [_line('quick', clientVerified: true)];
        },
      );
      final rule = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => [],
        updates: (_, _, {cancellationToken}) async* {
          yield PlaybackLineLookupUpdate(
            lines: [
              _line(
                'early-rule',
                provider: 'rule:enabled',
                clientVerified: true,
              ),
            ],
            completedRules: 1,
            totalRules: 1,
            phase: PlaybackLineLookupPhase.complete,
          );
        },
      );
      final controller = _controller(
        backend: backend,
        rule: rule,
        activeVersion: () => 1,
      );
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final snapshots = <PlaybackLineLookupUpdate>[];
      final done = controller
          .lineUpdatesForEpisode(_subject, _episode)
          .forEach(snapshots.add);
      addTearDown(() async {
        if (!expanded.isCompleted) expanded.complete([]);
        await done;
        controller.dispose();
      });
      await _waitUntil(() => fullCalls == 1);
      await _waitUntil(
        () => snapshots.any((u) => u.lines.any((l) => l.id == 'early-rule')),
      );
      expect(expanded.isCompleted, isFalse);
      expect(snapshots.last.phase, isNot(PlaybackLineLookupPhase.complete));
      expanded.complete([_line('full', clientVerified: true)]);
      await done;
      expect(
        snapshots.last.lines.map((l) => l.id),
        containsAll(['quick', 'full', 'early-rule']),
      );
      expect(snapshots.last.phase, PlaybackLineLookupPhase.complete);
    },
  );

  test('account switch cancels a late detail prefetch write', () async {
    var activeVersion = 1;
    final verification = Completer<void>();
    var verifyCalls = 0;
    final backend = _FakePlaybackRepository(
      load: (_, _, {required expandAll, cancellationToken}) async => [
        _line('prefetch', serverVerified: true),
      ],
    );
    final controller = _controller(
      backend: backend,
      activeVersion: () => activeVersion,
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            verifyCalls++;
            await verification.future;
            return _verified(line);
          },
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    controller.prefetchPlayback(_subject, const <AnimeEpisode>[_episode]);
    await _waitUntil(() => verifyCalls == 1);

    activeVersion = 2;
    _load(controller, accountId: 'account-b', contextVersion: 2);
    verification.complete();
    await Future<void>.delayed(Duration.zero);

    expect(controller.prefetchedLineForEpisode(_subject, _episode), isNull);
    expect(controller.cachedBackendEntries, 0);
  });

  test('backend setting changes invalidate the scoped episode cache', () async {
    var calls = 0;
    final backend = _FakePlaybackRepository(
      load: (_, _, {required expandAll, cancellationToken}) async {
        calls++;
        return <PlaybackLine>[_line('backend-$calls', serverVerified: true)];
      },
    );
    final controller = _controller(backend: backend, activeVersion: () => 1);
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final first = await controller.linesForEpisodeMode(_subject, _episode);
    expect(first.single.id, 'backend-1');
    expect(controller.prefetchedLineForEpisode(_subject, _episode), isNotNull);

    controller.applyServices(
      const ExternalServiceSettings(
        playbackBackendEnabled: true,
        playbackBackendEndpoint: 'https://backend-2.example',
      ),
      contextVersion: 1,
    );

    expect(controller.prefetchedLineForEpisode(_subject, _episode), isNull);
    final second = await controller.linesForEpisodeMode(_subject, _episode);
    expect(second.single.id, 'backend-2');
    expect(calls, 2);
  });

  final warmupInvalidationCases =
      <
        ({
          String name,
          void Function(PlaybackDiscoveryController controller) invalidate,
        })
      >[
        (
          name: 'remember-line cache clear',
          invalidate: (controller) => controller.clearCaches(),
        ),
        (
          name: 'backend configuration change',
          invalidate: (controller) => controller.applyServices(
            const ExternalServiceSettings(
              playbackBackendEnabled: true,
              playbackBackendEndpoint: 'https://backend-2.example',
            ),
            contextVersion: 1,
          ),
        ),
        (
          name: 'rule configuration change',
          invalidate: (controller) => controller.applyRuleState(
            const RulePluginState(installedIds: <String>{'rule:new'}),
            contextVersion: 1,
          ),
        ),
        (
          name: 'controller dispose',
          invalidate: (controller) => controller.dispose(),
        ),
      ];
  for (final invalidationCase in warmupInvalidationCases) {
    test(
      '${invalidationCase.name} rejects an in-flight warmup result',
      () async {
        final verification = Completer<void>();
        var verifyCalls = 0;
        RulePlaybackCancellationToken? verificationToken;
        final nextEpisode = _episodeFor(2);
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, episode, {required expandAll, cancellationToken}) async =>
                <PlaybackLine>[
                  _line(
                    'late-warmup',
                    episodeId: episode.id,
                    serverVerified: true,
                  ),
                ],
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                verifyCalls++;
                verificationToken = cancellationToken;
                await verification.future;
                return _verified(line);
              },
        );
        addTearDown(() {
          if (!verification.isCompleted) verification.complete();
          controller.dispose();
        });
        _load(controller, accountId: 'account-a', contextVersion: 1);
        final prefetch = controller.prefetchPlaybackForEpisode(
          _subject,
          nextEpisode,
        );
        await _waitUntil(() => verifyCalls == 1);

        invalidationCase.invalidate(controller);
        expect(verificationToken?.isCancelled, isTrue);
        verification.complete();
        await prefetch;

        expect(controller.cachedWarmupEntries, 0);
      },
    );
  }

  test('caller cancellation rejects an in-flight warmup result', () async {
    final verification = Completer<void>();
    var verifyCalls = 0;
    RulePlaybackCancellationToken? verificationToken;
    final nextEpisode = _episodeFor(2);
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, episode, {required expandAll, cancellationToken}) async =>
            <PlaybackLine>[
              _line(
                'cancelled-warmup',
                episodeId: episode.id,
                serverVerified: true,
              ),
            ],
      ),
      activeVersion: () => 1,
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            verifyCalls++;
            verificationToken = cancellationToken;
            await verification.future;
            return _verified(line);
          },
    );
    addTearDown(() {
      if (!verification.isCompleted) verification.complete();
      controller.dispose();
    });
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final token = RulePlaybackCancellationToken();
    final prefetch = controller.prefetchPlaybackForEpisode(
      _subject,
      nextEpisode,
      cancellationToken: token,
    );
    await _waitUntil(() => verifyCalls == 1);

    token.cancel();
    expect(verificationToken?.isCancelled, isTrue);
    verification.complete();
    await prefetch;

    expect(controller.cachedWarmupEntries, 0);
  });

  group('REVIEW-SPEC-003 prefetch request writeback', () {
    for (final successFirst in [true, false]) {
      test('different Referer successFirst=$successFirst', () async {
        final episode = _episodeFor(2);
        const url = 'https://media.example/next.m3u8';
        const aHeaders = {'Referer': 'https://a.example/'};
        const bHeaders = {'Referer': 'https://b.example/'};
        final a = _line(
          'shared-id',
          episodeId: episode.id,
          url: url,
          headers: aHeaders,
          publicHttpOnly: true,
          serverVerified: true,
        );
        final b = _line(
          'shared-id',
          episodeId: episode.id,
          url: url,
          headers: bHeaders,
          publicHttpOnly: true,
          serverVerified: true,
        );
        final success = _line(
          a.id,
          episodeId: episode.id,
          url: url,
          headers: aHeaders,
          publicHttpOnly: true,
          serverVerified: true,
          clientVerified: true,
        );
        final failure = _line(
          b.id,
          episodeId: episode.id,
          url: url,
          headers: bHeaders,
          publicHttpOnly: true,
          available: false,
        );
        final entered = [Completer<void>(), Completer<void>()];
        final release = [Completer<PlaybackLine>(), Completer<PlaybackLine>()];
        final completed = [Completer<void>(), Completer<void>()];
        final requests = <PlaybackLine>[];
        final completionOrder = <int>[];
        var backendCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load:
                (_, requested, {required expandAll, cancellationToken}) async {
                  backendCalls++;
                  expect(requested, same(episode));
                  expect(expandAll, isFalse);
                  return [a, b];
                },
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                // Neither route requires the ordinary lookup's client probe.
                // Both callbacks must be the public prefetch's second round.
                expect(enrichMetadata, isFalse);
                expect(line.requiresClientProbe, isFalse);
                expect(line.clientVerified, isFalse);
                expect(line.serverVerified, isTrue);
                final index = identical(line, a) ? 0 : 1;
                expect(line, same(index == 0 ? a : b));
                requests.add(line);
                entered[index].complete();
                final result = await release[index].future;
                completionOrder.add(index);
                completed[index].complete();
                return result;
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        var returned = false;
        final prefetch = controller
            .prefetchPlaybackForEpisode(_subject, episode)
            .then((_) => returned = true);
        addTearDown(() async {
          if (!release[0].isCompleted) release[0].complete(success);
          if (!release[1].isCompleted) release[1].complete(failure);
          await prefetch;
        });
        await Future.wait(
          entered.map((gate) => gate.future),
        ).timeout(const Duration(seconds: 3));
        expect(returned, isFalse);
        expect(requests, [same(a), same(b)]);
        expect(requests.map((line) => line.headers), [aHeaders, bHeaders]);
        expect(backendCalls, 1);
        expect(
          controller.prefetchedWarmupBundleForEpisode(_subject, episode),
          isNull,
        );

        final first = successFirst ? 0 : 1;
        final second = 1 - first;
        final results = [success, failure];
        release[first].complete(results[first]);
        await completed[first].future.timeout(const Duration(seconds: 3));
        // Drain the first probe's async-stream writeback before releasing peer.
        await Future<void>.delayed(Duration.zero);
        expect(completionOrder, [first]);
        expect(returned, isFalse);
        release[second].complete(results[second]);
        await prefetch.timeout(const Duration(seconds: 3));
        expect(completionOrder, [first, second]);
        expect(requests, hasLength(2));
        final bundle = controller.prefetchedWarmupBundleForEpisode(
          _subject,
          episode,
        );
        expect(bundle, isNotNull);
        expect(bundle!.primary, same(success));
        expect(bundle.primary.headers, aHeaders);
        expect(bundle.primary.available, isTrue);
        expect(bundle.primary.serverVerified, isTrue);
        expect(bundle.primary.clientVerified, isTrue);
        expect(bundle.primary.publicHttpOnly, isTrue);
        expect(bundle.primary.requiresClientProbe, isFalse);
        expect(bundle.allLines, [same(success)]);
        expect(controller.cachedWarmupEntries, 1);
      });
    }
  });

  group('REVIEW-SPEC-003 prefetch route versions', () {
    for (final verifiedFirst in [false, true]) {
      for (final staleSucceeds in [false, true]) {
        test(
          'verifiedFirst=$verifiedFirst staleSucceeds=$staleSucceeds',
          () async {
            final episode = _episodeFor(2);
            const headers = {'Referer': 'https://same-request.example/'};
            final obsolete = _line(
              'same-route',
              episodeId: episode.id,
              headers: headers,
              serverVerified: true,
              publicHttpOnly: true,
            );
            final current = _line(
              obsolete.id,
              episodeId: episode.id,
              headers: headers,
              serverVerified: true,
              clientVerified: true,
            );
            final inventory = verifiedFirst
                ? [current, obsolete]
                : [obsolete, current];
            // Route-version qualification must not relax generic trust dedupe.
            expect(mergePlaybackLines(inventory), inventory);
            final probes = <PlaybackLine>[];
            final controller = _controller(
              backend: _FakePlaybackRepository(
                load: (_, _, {required expandAll, cancellationToken}) async =>
                    inventory,
              ),
              activeVersion: () => 1,
              verify:
                  (
                    line, {
                    enrichMetadata = true,
                    forceRefresh = false,
                    cancellationToken,
                  }) async {
                    probes.add(line);
                    return _line(
                      line.id,
                      episodeId: episode.id,
                      headers: headers,
                      publicHttpOnly: true,
                      available: staleSucceeds,
                      clientVerified: staleSucceeds,
                    );
                  },
            );
            addTearDown(controller.dispose);
            _load(controller, accountId: 'account-a', contextVersion: 1);
            await controller
                .prefetchPlaybackForEpisode(_subject, episode)
                .timeout(const Duration(seconds: 3));
            expect(
              probes,
              isEmpty,
              reason:
                  'do not probe obsolete trust versions of a usable request',
            );
            final bundle = controller.prefetchedWarmupBundleForEpisode(
              _subject,
              episode,
            );
            expect(bundle?.primary, same(current));
            expect(bundle?.allLines, [same(current)]);
            expect(bundle?.primary.headers, headers);
            expect(bundle?.primary.clientVerified, isTrue);
            expect(bundle?.primary.publicHttpOnly, isFalse);
            expect(mergePlaybackLines(inventory), inventory);
          },
        );
      }
    }
  });

  test(
    'the prefetch fast path skips stale and other-episode inventory rows',
    () async {
      final stale = _line(
        'slot',
        provider: 'zeluna:preferred',
        serverVerified: true,
        cacheState: 'stale',
      );
      final other = _line(
        'slot',
        provider: 'zeluna:preferred',
        episodeId: _episode.id + 1,
        serverVerified: true,
      );
      final good = _line(
        'slot',
        provider: 'zeluna:available',
        serverVerified: true,
        url: 'https://media.example/this-episode',
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            good,
            stale,
            other,
          ],
        ),
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => line,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      await controller.linesForEpisode(_subject, _episode);
      final cached = controller.prefetchedLineForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'zeluna:preferred',
      );
      expect(cached, same(good));
      await controller.prefetchPlaybackForEpisode(
        _subject,
        _episode,
        preferredProviderId: 'zeluna:preferred',
      );
      final bundle = controller.prefetchedWarmupBundleForEpisode(
        _subject,
        _episode,
      );
      expect(bundle?.allLines, [same(good)]);
    },
  );

  group('REVIEW-SPEC-003 prefetch controls', () {
    for (final succeeds in [false, true]) {
      test('single request real probe succeeds=$succeeds', () async {
        final episode = _episodeFor(2);
        const headers = {'Referer': 'https://single.example/'};
        final candidate = _line(
          'single',
          episodeId: episode.id,
          headers: headers,
          serverVerified: true,
        );
        final result = _line(
          candidate.id,
          episodeId: episode.id,
          headers: headers,
          available: succeeds,
          serverVerified: succeeds,
          clientVerified: succeeds,
        );
        final entered = Completer<void>();
        final release = Completer<PlaybackLine>();
        var probeCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              candidate,
            ],
          ),
          activeVersion: () => 1,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                expect(line, same(candidate));
                expect(line.requiresClientProbe, isFalse);
                probeCalls++;
                entered.complete();
                return release.future;
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: 1);
        var returned = false;
        final prefetch = controller
            .prefetchPlaybackForEpisode(_subject, episode)
            .then((_) => returned = true);
        addTearDown(() async {
          if (!release.isCompleted) release.complete(result);
          await prefetch;
        });
        await entered.future.timeout(const Duration(seconds: 3));
        expect(returned, isFalse);
        release.complete(result);
        await prefetch.timeout(const Duration(seconds: 3));
        expect(probeCalls, 1);
        final bundle = controller.prefetchedWarmupBundleForEpisode(
          _subject,
          episode,
        );
        if (succeeds) {
          expect(bundle?.primary, same(result));
          expect(bundle?.primary.headers, headers);
          expect(bundle?.allLines, [same(result)]);
        } else {
          expect(
            bundle,
            isNull,
            reason: 'a real failure must retire even an available route',
          );
        }
        expect(controller.cachedWarmupEntries, succeeds ? 1 : 0);
      });
    }

    for (final retirement in [
      'caller-cancel',
      'account-switch',
      'cache-epoch',
    ]) {
      test('$retirement rejects a late second-round probe', () async {
        final episode = _episodeFor(2);
        var version = 1;
        final token = RulePlaybackCancellationToken();
        final candidate = _line(
          'late',
          episodeId: episode.id,
          headers: {'Referer': 'https://late.example/'},
          serverVerified: true,
        );
        final result = _line(
          candidate.id,
          episodeId: candidate.episodeId,
          headers: candidate.headers,
          serverVerified: true,
          clientVerified: true,
        );
        final entered = Completer<void>();
        final release = Completer<PlaybackLine>();
        RulePlaybackCancellationToken? probeToken;
        var probeCalls = 0;
        final controller = _controller(
          backend: _FakePlaybackRepository(
            load: (_, _, {required expandAll, cancellationToken}) async => [
              candidate,
            ],
          ),
          activeVersion: () => version,
          verify:
              (
                line, {
                enrichMetadata = true,
                forceRefresh = false,
                cancellationToken,
              }) async {
                expect(line, same(candidate));
                expect(line.requiresClientProbe, isFalse);
                probeToken = cancellationToken;
                probeCalls++;
                entered.complete();
                return release.future;
              },
        );
        addTearDown(controller.dispose);
        _load(controller, accountId: 'account-a', contextVersion: version);
        var returned = false;
        final prefetch = controller
            .prefetchPlaybackForEpisode(
              _subject,
              episode,
              cancellationToken: token,
            )
            .then((_) => returned = true);
        addTearDown(() async {
          if (!release.isCompleted) release.complete(result);
          await prefetch;
        });
        await entered.future.timeout(const Duration(seconds: 3));
        expect(returned, isFalse);
        expect(probeToken, same(token));
        switch (retirement) {
          case 'caller-cancel':
            token.cancel();
          case 'account-switch':
            version = 2;
            _load(controller, accountId: 'account-b', contextVersion: version);
          case 'cache-epoch':
            controller.clearCaches();
        }
        expect(probeToken?.isCancelled, isTrue);
        release.complete(result);
        await prefetch.timeout(const Duration(seconds: 3));
        expect(probeCalls, 1);
        expect(
          controller.prefetchedWarmupBundleForEpisode(_subject, episode),
          isNull,
        );
        expect(controller.cachedWarmupEntries, 0);
        if (retirement == 'account-switch') {
          _load(controller, accountId: 'account-a', contextVersion: version);
          expect(
            controller.prefetchedWarmupBundleForEpisode(_subject, episode),
            isNull,
          );
        }
      });
    }
  });

  test(
    'next-episode prefetch deduplicates and verifies at most two preferred candidates',
    () async {
      final nextEpisode = _episodeFor(2);
      var backendCalls = 0;
      var verifyCalls = 0;
      var inFlight = 0;
      var maxInFlight = 0;
      final requestedEpisodes = <int>[];
      final backend = _FakePlaybackRepository(
        load:
            (subject, episode, {required expandAll, cancellationToken}) async {
              backendCalls++;
              requestedEpisodes.add(episode.id);
              return <PlaybackLine>[
                _line(
                  'fallback',
                  provider: 'zeluna:fallback',
                  episodeId: nextEpisode.id,
                  serverVerified: true,
                ),
                _line(
                  'preferred',
                  provider: 'rule:preferred',
                  episodeId: nextEpisode.id,
                  serverVerified: true,
                ),
                _line(
                  'third',
                  provider: 'zeluna:third',
                  episodeId: nextEpisode.id,
                  serverVerified: true,
                ),
              ];
            },
      );
      final controller = _controller(
        backend: backend,
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              verifyCalls++;
              inFlight++;
              maxInFlight = maxInFlight < inFlight ? inFlight : maxInFlight;
              await Future<void>.delayed(const Duration(milliseconds: 10));
              inFlight--;
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      await Future.wait([
        controller.prefetchPlaybackForEpisode(
          _subject,
          nextEpisode,
          preferredProviderId: 'rule:preferred',
        ),
        controller.prefetchPlaybackForEpisode(
          _subject,
          nextEpisode,
          preferredProviderId: 'rule:preferred',
        ),
      ]);

      expect(backendCalls, 1);
      expect(requestedEpisodes, [nextEpisode.id]);
      expect(verifyCalls, 2);
      expect(maxInFlight, lessThanOrEqualTo(2));
      final bundle = controller.prefetchedWarmupBundleForEpisode(
        _subject,
        nextEpisode,
      );
      expect(
        bundle?.episodeIdentity,
        nextEpisode.identityKey(subjectKey: _subject.identityKey),
      );
      expect(bundle?.primary.providerId, 'rule:preferred');
      expect(bundle?.fallback?.providerId, 'zeluna:fallback');
      expect(bundle?.allLines, hasLength(2));
      expect(controller.cachedWarmupEntries, 1);
      expect(
        controller
            .prefetchedLineForEpisode(
              _subject,
              nextEpisode,
              preferredProviderId: 'rule:preferred',
            )
            ?.providerId,
        'rule:preferred',
      );
    },
  );

  test(
    'direct and offline subjects do not start next-episode prefetch',
    () async {
      var backendCalls = 0;
      final backend = _FakePlaybackRepository(
        load: (_, episode, {required expandAll, cancellationToken}) async {
          backendCalls++;
          return <PlaybackLine>[_line('unexpected', episodeId: episode.id)];
        },
      );
      final controller = _controller(backend: backend, activeVersion: () => 1);
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      for (final source in ['direct', 'offline']) {
        final subject = _subject.copyWith(source: source);
        await controller.prefetchPlaybackForEpisode(subject, _episodeFor(2));
      }

      expect(backendCalls, 0);
    },
  );

  test('account switch cancels a late next-episode prefetch write', () async {
    var activeVersion = 1;
    final verification = Completer<void>();
    var verifyCalls = 0;
    final nextEpisode = _episodeFor(2);
    final controller = _controller(
      backend: _FakePlaybackRepository(
        load: (_, episode, {required expandAll, cancellationToken}) async => [
          _line('next-account-a', episodeId: episode.id, serverVerified: true),
        ],
      ),
      activeVersion: () => activeVersion,
      verify:
          (
            line, {
            enrichMetadata = true,
            forceRefresh = false,
            cancellationToken,
          }) async {
            verifyCalls++;
            await verification.future;
            return _verified(line);
          },
    );
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final oldPrefetch = controller.prefetchPlaybackForEpisode(
      _subject,
      nextEpisode,
    );
    await _waitUntil(() => verifyCalls == 1);

    activeVersion = 2;
    _load(controller, accountId: 'account-b', contextVersion: 2);
    verification.complete();
    await oldPrefetch;

    expect(controller.prefetchedLineForEpisode(_subject, nextEpisode), isNull);
    expect(
      controller.prefetchedWarmupBundleForEpisode(_subject, nextEpisode),
      isNull,
    );
    expect(controller.cachedWarmupEntries, 0);
  });

  test(
    'forced next-episode refresh replaces a cancelled in-flight result',
    () async {
      final oldVerification = Completer<void>();
      var backendCalls = 0;
      final nextEpisode = _episodeFor(2);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) async {
            backendCalls++;
            return <PlaybackLine>[
              _line(
                backendCalls == 1 ? 'old' : 'new',
                episodeId: episode.id,
                serverVerified: true,
              ),
            ];
          },
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async {
              if (line.id == 'old') await oldVerification.future;
              return _verified(line);
            },
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final oldPrefetch = controller.prefetchPlaybackForEpisode(
        _subject,
        nextEpisode,
      );
      await _waitUntil(() => backendCalls == 1);
      final freshPrefetch = controller.prefetchPlaybackForEpisode(
        _subject,
        nextEpisode,
        forceRefresh: true,
      );
      expect(controller.cachedWarmupEntries, 0);
      await freshPrefetch;
      oldVerification.complete();
      await oldPrefetch;

      expect(backendCalls, 2);
      expect(
        controller.prefetchedLineForEpisode(_subject, nextEpisode)?.id,
        'new',
      );
      expect(
        controller
            .prefetchedWarmupBundleForEpisode(_subject, nextEpisode)
            ?.primary
            .id,
        'new',
      );
    },
  );

  test(
    'forced next-episode refresh hides a previously cached bundle',
    () async {
      final forcedResult = Completer<List<PlaybackLine>>();
      var backendCalls = 0;
      final nextEpisode = _episodeFor(2);
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, episode, {required expandAll, cancellationToken}) {
            backendCalls++;
            if (backendCalls == 1) {
              return Future<List<PlaybackLine>>.value(<PlaybackLine>[
                _line(
                  'cached-old',
                  episodeId: episode.id,
                  serverVerified: true,
                ),
              ]);
            }
            return forcedResult.future;
          },
        ),
        activeVersion: () => 1,
        verify:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => _verified(line),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      await controller.prefetchPlaybackForEpisode(_subject, nextEpisode);
      expect(
        controller
            .prefetchedWarmupBundleForEpisode(_subject, nextEpisode)
            ?.primary
            .id,
        'cached-old',
      );

      final forced = controller.prefetchPlaybackForEpisode(
        _subject,
        nextEpisode,
        forceRefresh: true,
      );
      await _waitUntil(() => backendCalls == 2);

      expect(
        controller.prefetchedWarmupBundleForEpisode(_subject, nextEpisode),
        isNull,
      );

      forcedResult.complete(<PlaybackLine>[
        _line('forced-fresh', episodeId: nextEpisode.id, serverVerified: true),
      ]);
      await forced;

      expect(
        controller
            .prefetchedWarmupBundleForEpisode(_subject, nextEpisode)
            ?.primary
            .id,
        'forced-fresh',
      );
      expect(backendCalls, 2);
    },
  );

  test(
    'forced backend lookup owns the cache after an older result arrives late',
    () async {
      final oldResult = Completer<List<PlaybackLine>>();
      RulePlaybackCancellationToken? oldOperationToken;
      var backendCalls = 0;
      final backend = _FakePlaybackRepository(
        load: (_, episode, {required expandAll, cancellationToken}) {
          backendCalls++;
          if (backendCalls == 1) {
            oldOperationToken = cancellationToken;
            return oldResult.future;
          }
          return Future<List<PlaybackLine>>.value(<PlaybackLine>[
            _line('forced-fresh', episodeId: episode.id, serverVerified: true),
          ]);
        },
      );
      final controller = _controller(backend: backend, activeVersion: () => 1);
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      final oldLookup = controller.linesForEpisodeMode(_subject, _episode);
      await _waitUntil(() => backendCalls == 1 && oldOperationToken != null);
      final fresh = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        forceRefresh: true,
      );
      oldResult.complete(<PlaybackLine>[
        _line('late-old', serverVerified: true),
      ]);
      final old = await oldLookup;
      final cached = await controller.linesForEpisodeMode(_subject, _episode);

      expect(oldOperationToken!.isCancelled, isTrue);
      expect(old, isEmpty);
      expect(fresh.single.id, 'forced-fresh');
      expect(cached.single.id, 'forced-fresh');
      expect(backendCalls, 2);
    },
  );

  test(
    'ordinary backend lookup joins an in-flight force refresh instead of stale cache',
    () async {
      final forcedResult = Completer<List<PlaybackLine>>();
      var backendCalls = 0;
      final backend = _FakePlaybackRepository(
        load: (_, episode, {required expandAll, cancellationToken}) {
          backendCalls++;
          if (backendCalls == 1) {
            return Future<List<PlaybackLine>>.value(<PlaybackLine>[
              _line('cached-old', episodeId: episode.id, serverVerified: true),
            ]);
          }
          return forcedResult.future;
        },
      );
      final controller = _controller(backend: backend, activeVersion: () => 1);
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      final initial = await controller.linesForEpisodeMode(_subject, _episode);
      expect(initial.single.id, 'cached-old');
      expect(controller.cachedBackendEntries, 1);

      final forced = controller.linesForEpisodeMode(
        _subject,
        _episode,
        forceRefresh: true,
      );
      await _waitUntil(() => backendCalls == 2);
      expect(controller.cachedBackendEntries, 0);

      var ordinaryCompleted = false;
      final ordinary = controller
          .linesForEpisodeMode(_subject, _episode)
          .whenComplete(() => ordinaryCompleted = true);
      await Future<void>.delayed(Duration.zero);

      expect(ordinaryCompleted, isFalse);
      expect(backendCalls, 2);

      forcedResult.complete(<PlaybackLine>[
        _line('forced-fresh', serverVerified: true),
      ]);

      expect((await forced).single.id, 'forced-fresh');
      expect((await ordinary).single.id, 'forced-fresh');
      expect(
        (await controller.linesForEpisodeMode(_subject, _episode)).single.id,
        'forced-fresh',
      );
      expect(backendCalls, 2);
    },
  );

  test(
    'live action starts fast preferred work before slow backend hedge',
    () async {
      final backendResult = Completer<List<PlaybackLine>>();
      var backendStarted = false;
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              return <PlaybackLine>[
                _line(
                  'preferred-fast',
                  provider: preferredProviderId,
                  serverVerified: true,
                ),
              ];
            },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) {
            backendStarted = true;
            return backendResult.future;
          },
        ),
        rule: rule,
        activeVersion: () => 1,
        interactivePreferredHeadStart: const Duration(milliseconds: 80),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );

      final lines = await controller.linesForEpisodeMode(
        _subject.copyWith(source: 'tmdb:tv:7'),
        _episode,
        preferredProviderId: 'rule:preferred',
      );
      backendResult.complete(const <PlaybackLine>[]);

      expect(lines.single.providerId, 'rule:preferred');
      expect(backendStarted, isFalse);
    },
  );

  test(
    'interactive lookup returns verified fallback after preferred head start',
    () async {
      final preferredStarted = Completer<void>();
      final preferredCancelled = Completer<void>();
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) {
              if (!preferredStarted.isCompleted) preferredStarted.complete();
              final pending = Completer<List<PlaybackLine>>();
              cancellationToken?.register(() {
                if (!preferredCancelled.isCompleted) {
                  preferredCancelled.complete();
                }
                if (!pending.isCompleted) pending.complete(const []);
              });
              return pending.future;
            },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(
              'verified-fallback',
              provider: 'zeluna:fallback',
              serverVerified: true,
            ),
          ],
        ),
        rule: rule,
        activeVersion: () => 1,
        interactivePreferredHeadStart: const Duration(milliseconds: 60),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final stopwatch = Stopwatch()..start();

      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        preferredProviderId: 'rule:preferred',
      );
      stopwatch.stop();
      await preferredStarted.future;
      await preferredCancelled.future;

      expect(lines.single.id, 'verified-fallback');
      expect(
        stopwatch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 40)),
      );
    },
  );

  test(
    'missing preferred provider does not restart an empty backend lookup',
    () async {
      var backendCalls = 0;
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async {
            backendCalls++;
            return const <PlaybackLine>[];
          },
        ),
        activeVersion: () => 1,
        interactivePreferredHeadStart: const Duration(milliseconds: 20),
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        preferredProviderId: 'missing:provider',
      );

      expect(lines, isEmpty);
      expect(backendCalls, 1);
    },
  );

  test(
    'invalid or stale fallback cannot end the preferred head start',
    () async {
      final preferredResult = Completer<List<PlaybackLine>>();
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) => preferredResult.future,
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line('unverified-fallback', provider: 'zeluna:unverified'),
            _line(
              'malformed-fallback',
              provider: 'zeluna:malformed',
              serverVerified: true,
              url: 'file:///private/video.m3u8',
            ),
            _line(
              'expired-fallback',
              provider: 'zeluna:expired',
              serverVerified: true,
              expiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
            ),
          ],
        ),
        rule: rule,
        activeVersion: () => 1,
        interactivePreferredHeadStart: const Duration(milliseconds: 30),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      var completed = false;

      final lookup = controller
          .linesForEpisodeMode(
            _subject,
            _episode,
            preferredProviderId: 'rule:preferred',
          )
          .whenComplete(() => completed = true);
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(completed, isFalse);
      preferredResult.complete(<PlaybackLine>[
        _line(
          'verified-preferred',
          provider: 'rule:preferred',
          serverVerified: true,
        ),
      ]);

      expect((await lookup).first.id, 'verified-preferred');
    },
  );

  test(
    'warmup without provider memory returns at most two verified fresh HTTP lines',
    () async {
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(
              'server-primary',
              provider: 'zeluna:server',
              serverVerified: true,
            ),
            _line(
              'client-primary',
              provider: 'zeluna:client',
              clientVerified: true,
            ),
            _line(
              'third-valid',
              provider: 'zeluna:third',
              serverVerified: true,
            ),
            _line('unverified', provider: 'zeluna:unverified'),
            _line(
              'non-http',
              provider: 'zeluna:local',
              serverVerified: true,
              url: 'file:///private/video.m3u8',
            ),
            _line(
              'expired',
              provider: 'zeluna:expired',
              serverVerified: true,
              expiresAt: DateTime.now().subtract(const Duration(seconds: 1)),
            ),
          ],
        ),
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);

      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        lookupIntent: PlaybackLookupIntent.warmup,
      );

      expect(lines, hasLength(2));
      expect(lines.first.id, 'client-primary');
      expect(lines.map((line) => line.id), contains('server-primary'));
      expect(
        lines,
        everyElement(
          isA<PlaybackLine>()
              .having((line) => line.available, 'available', isTrue)
              .having(
                (line) => line.serverVerified || line.clientVerified,
                'verified',
                isTrue,
              )
              .having(
                (line) => Uri.parse(line.url!).scheme,
                'HTTP scheme',
                anyOf('http', 'https'),
              ),
        ),
      );
    },
  );

  test(
    'warmup waits for preferred and returns one available fallback',
    () async {
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async {
              await Future<void>.delayed(const Duration(milliseconds: 80));
              return <PlaybackLine>[
                _line(
                  'preferred-warmup',
                  provider: preferredProviderId,
                  serverVerified: true,
                ),
              ];
            },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository(
          load: (_, _, {required expandAll, cancellationToken}) async => [
            _line(
              'fallback-warmup',
              provider: 'zeluna:fallback',
              serverVerified: true,
            ),
          ],
        ),
        rule: rule,
        activeVersion: () => 1,
        interactivePreferredHeadStart: const Duration(milliseconds: 20),
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      final stopwatch = Stopwatch()..start();

      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        forceRefresh: true,
        preferredProviderId: 'rule:preferred',
        lookupIntent: PlaybackLookupIntent.warmup,
      );
      stopwatch.stop();

      expect(lines.map((line) => line.providerId), [
        'rule:preferred',
        'zeluna:fallback',
      ]);
      expect(
        stopwatch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 60)),
      );
      expect(rule.preferredForceRefreshCalls, <bool>[true]);
      expect(rule.fallbackForceRefreshCalls, <bool>[true]);
    },
  );

  test('caller cancellation reaches the backend repository lookup', () async {
    RulePlaybackCancellationToken? receivedToken;
    final backendStarted = Completer<void>();
    final backendCancelled = Completer<void>();
    final backend = _FakePlaybackRepository(
      load: (_, _, {required expandAll, cancellationToken}) {
        receivedToken = cancellationToken;
        if (!backendStarted.isCompleted) backendStarted.complete();
        final pending = Completer<List<PlaybackLine>>();
        cancellationToken?.register(() {
          if (!backendCancelled.isCompleted) backendCancelled.complete();
        });
        return pending.future;
      },
    );
    final controller = _controller(backend: backend, activeVersion: () => 1);
    addTearDown(controller.dispose);
    _load(controller, accountId: 'account-a', contextVersion: 1);
    final token = RulePlaybackCancellationToken();

    final lookup = controller.linesForEpisodeMode(
      _subject,
      _episode,
      cancellationToken: token,
    );
    await backendStarted.future;
    expect(identical(receivedToken, token), isFalse);
    token.cancel();

    expect(await lookup, isEmpty);
    await backendCancelled.future;
  });

  test(
    'one caller cancellation does not abort a shared backend lookup',
    () async {
      var backendCalls = 0;
      RulePlaybackCancellationToken? operationToken;
      final backendResult = Completer<List<PlaybackLine>>();
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) {
          backendCalls++;
          operationToken = cancellationToken;
          return backendResult.future;
        },
      );
      final controller = _controller(backend: backend, activeVersion: () => 1);
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final tokenA = RulePlaybackCancellationToken();
      final tokenB = RulePlaybackCancellationToken();

      final lookupA = controller.linesForEpisodeMode(
        _subject,
        _episode,
        cancellationToken: tokenA,
      );
      final lookupB = controller.linesForEpisodeMode(
        _subject,
        _episode,
        cancellationToken: tokenB,
      );
      await _waitUntil(() => backendCalls == 1 && operationToken != null);
      tokenA.cancel();

      expect(await lookupA, isEmpty);
      expect(operationToken!.isCancelled, isFalse);
      backendResult.complete(<PlaybackLine>[
        _line('shared-result', serverVerified: true),
      ]);

      expect((await lookupB).single.id, 'shared-result');
      expect(backendCalls, 1);
    },
  );

  test(
    'the last shared backend subscriber cancels the owned operation',
    () async {
      var backendCalls = 0;
      RulePlaybackCancellationToken? operationToken;
      final backendResult = Completer<List<PlaybackLine>>();
      final backend = _FakePlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) {
          backendCalls++;
          operationToken = cancellationToken;
          return backendResult.future;
        },
      );
      final controller = _controller(backend: backend, activeVersion: () => 1);
      addTearDown(controller.dispose);
      _load(controller, accountId: 'account-a', contextVersion: 1);
      final tokenA = RulePlaybackCancellationToken();
      final tokenB = RulePlaybackCancellationToken();

      final lookupA = controller.linesForEpisodeMode(
        _subject,
        _episode,
        cancellationToken: tokenA,
      );
      final lookupB = controller.linesForEpisodeMode(
        _subject,
        _episode,
        cancellationToken: tokenB,
      );
      await _waitUntil(() => backendCalls == 1 && operationToken != null);
      tokenA.cancel();
      expect(await lookupA, isEmpty);
      expect(operationToken!.isCancelled, isFalse);

      tokenB.cancel();
      expect(await lookupB, isEmpty);
      await _waitUntil(() => operationToken!.isCancelled);
      expect(operationToken!.isCancelled, isTrue);
      expect(backendCalls, 1);
      backendResult.complete(const <PlaybackLine>[]);
    },
  );

  test(
    'rules-only warmup keeps verified preferred and fallback independent',
    () async {
      final preferredResult = Completer<List<PlaybackLine>>();
      final fallbackStarted = Completer<void>();
      final rule = _FakePreferredPlaybackRepository(
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) => preferredResult.future,
        loadFallback:
            (_, _, {required excludedProviderId, cancellationToken}) async {
              if (!fallbackStarted.isCompleted) fallbackStarted.complete();
              return <PlaybackLine>[
                _line(
                  'rules-fallback',
                  provider: 'rule:fallback',
                  serverVerified: true,
                ),
              ];
            },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        rule: rule,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: _ruleState,
      );
      var completed = false;

      final lookup = controller
          .linesForEpisodeMode(
            _subject,
            _episode,
            preferredProviderId: 'rule:preferred',
            lookupIntent: PlaybackLookupIntent.warmup,
          )
          .whenComplete(() => completed = true);
      await fallbackStarted.future;
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      preferredResult.complete(<PlaybackLine>[
        _line(
          'rules-preferred',
          provider: 'rule:preferred',
          serverVerified: true,
        ),
      ]);

      expect((await lookup).map((line) => line.providerId), [
        'rule:preferred',
        'rule:fallback',
      ]);
    },
  );

  test(
    'registered provider memory is preserved across episode lookups',
    () async {
      const preferredProviderId = 'fixture:provider:preferred';
      const fallbackProviderId = 'fixture:provider:fallback';
      const state = RulePluginState(
        installedIds: {preferredProviderId, fallbackProviderId},
        enabledIds: {preferredProviderId, fallbackProviderId},
      );
      final nextEpisode = _episodeFor(2);
      var preferredCalls = 0;
      var fallbackCalls = 0;
      final rule = _FakePreferredPlaybackRepository(
        supportedProviderIds: <String>{preferredProviderId},
        load: (_, _, {required expandAll, cancellationToken}) async => const [],
        loadPreferred:
            (
              _,
              _, {
              required preferredProviderId,
              required expandAll,
              cancellationToken,
            }) async {
              preferredCalls++;
              return <PlaybackLine>[
                _line(
                  'built-in-preferred',
                  provider: preferredProviderId,
                  serverVerified: true,
                ),
              ];
            },
        loadFallback:
            (_, _, {required excludedProviderId, cancellationToken}) async {
              fallbackCalls++;
              return <PlaybackLine>[
                _line(
                  'built-in-fallback',
                  provider: fallbackProviderId,
                  clientVerified: true,
                  episodeId: nextEpisode.id,
                ),
              ];
            },
      );
      final controller = _controller(
        backend: _FakePlaybackRepository.empty(),
        rule: rule,
        activeVersion: () => 1,
      );
      addTearDown(controller.dispose);
      _load(
        controller,
        accountId: 'account-a',
        contextVersion: 1,
        ruleState: state,
      );

      expect(state.customRules, isEmpty);
      final lines = await controller.linesForEpisodeMode(
        _subject,
        _episode,
        preferredProviderId: preferredProviderId,
      );

      expect(preferredCalls, 1);
      expect(lines.single.providerId, preferredProviderId);

      final noMemoryWarmup = await controller.linesForEpisodeMode(
        _subject,
        nextEpisode,
        lookupIntent: PlaybackLookupIntent.warmup,
      );
      expect(fallbackCalls, 1);
      expect(noMemoryWarmup.single.providerId, fallbackProviderId);
    },
  );
}

PlaybackDiscoveryController _controller({
  DateTime Function()? now,
  AnimeRouteOrder? Function(AnimeSubject, AnimeEpisode)? animeOrder,
  MediaLibraryAdapter? mediaLibrary,
  required PlaybackSourceRepository backend,
  required int Function() activeVersion,
  PlaybackSourceRepository? rule,
  PlaybackLineVerifier? verify,
  void Function()? clearRuleRuntimeCaches,
  http.Client Function()? createStartupProbeClient,
  Duration interactivePreferredHeadStart = const Duration(milliseconds: 750),
  Duration backendFullRefreshDelay = Duration.zero,
  int backendFullRefreshAttempts = 8,
  Duration interactiveProbeBudget = const Duration(seconds: 12),
  Duration backgroundProbeTimeout = const Duration(seconds: 12),
}) => PlaybackDiscoveryController(
  backendRepository: (_) => backend,
  animeOrder: animeOrder,
  mediaLibrary: mediaLibrary,
  now: now,
  ruleRepository: (_) => rule ?? _FakePlaybackRepository.empty(),
  verifyLine:
      verify ??
      (
        line, {
        enrichMetadata = true,
        forceRefresh = false,
        cancellationToken,
      }) async => line,
  isContextCurrent: (version) => version == activeVersion(),
  clearRuleRuntimeCaches: clearRuleRuntimeCaches ?? () {},
  createStartupProbeClient: createStartupProbeClient,
  interactivePreferredHeadStart: interactivePreferredHeadStart,
  backendFullRefreshDelay: backendFullRefreshDelay,
  backendFullRefreshAttempts: backendFullRefreshAttempts,
  interactiveProbeBudget: interactiveProbeBudget,
  backgroundProbeTimeout: backgroundProbeTimeout,
);

void _load(
  PlaybackDiscoveryController controller, {
  required String accountId,
  required int contextVersion,
  RulePluginState ruleState = const RulePluginState(),
}) => controller.loadForAccount(
  accountId: accountId,
  contextVersion: contextVersion,
  services: _services,
  ruleState: ruleState,
  history: const <LibraryEntry>[],
);

class _FakePlaybackRepository implements PlaybackSourceRepository {
  _FakePlaybackRepository({required this.load, this.updates});

  factory _FakePlaybackRepository.empty() => _FakePlaybackRepository(
    load: (_, _, {required expandAll, cancellationToken}) async => const [],
  );

  final Future<List<PlaybackLine>> Function(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool expandAll,
    RulePlaybackCancellationToken? cancellationToken,
  })
  load;
  final Stream<PlaybackLineLookupUpdate> Function(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  })?
  updates;
  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) => load(
    subject,
    episode,
    expandAll: false,
    cancellationToken: cancellationToken,
  );

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => load(
    subject,
    episode,
    expandAll: expandAll,
    cancellationToken: cancellationToken,
  );

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) =>
      updates?.call(subject, episode, cancellationToken: cancellationToken) ??
      const Stream<PlaybackLineLookupUpdate>.empty();
}

final class _FakePreferredPlaybackRepository extends _FakePlaybackRepository
    implements
        PreferredPlaybackSourceRepository,
        ProviderAwarePlaybackSourceRepository {
  _FakePreferredPlaybackRepository({
    required super.load,
    required this.loadPreferred,
    this.loadFallback,
    this.supportedProviderIds,
  });

  final Future<List<PlaybackLine>> Function(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String preferredProviderId,
    required bool expandAll,
    RulePlaybackCancellationToken? cancellationToken,
  })
  loadPreferred;
  final Future<List<PlaybackLine>> Function(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String excludedProviderId,
    RulePlaybackCancellationToken? cancellationToken,
  })?
  loadFallback;
  final Set<String>? supportedProviderIds;
  final List<bool> preferredForceRefreshCalls = <bool>[];
  final List<bool> fallbackForceRefreshCalls = <bool>[];

  @override
  bool canResolveProvider(AnimeSubject subject, {required String providerId}) =>
      supportedProviderIds?.contains(providerId) ??
      providerId.trim().isNotEmpty;

  @override
  Future<List<PlaybackLine>> linesForEpisodeWithPreferredProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String preferredProviderId,
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => loadPreferred(
    subject,
    episode,
    preferredProviderId: preferredProviderId,
    expandAll: expandAll,
    cancellationToken: cancellationToken,
  );

  @override
  Future<List<PlaybackLine>> verifiedLinesForProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String providerId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    preferredForceRefreshCalls.add(forceRefresh);
    return loadPreferred(
      subject,
      episode,
      preferredProviderId: providerId,
      expandAll: false,
      cancellationToken: cancellationToken,
    );
  }

  @override
  Future<List<PlaybackLine>> verifiedFallbackLinesExcludingProvider(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required String excludedProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    fallbackForceRefreshCalls.add(forceRefresh);
    final fallback = loadFallback;
    if (fallback != null) {
      return fallback(
        subject,
        episode,
        excludedProviderId: excludedProviderId,
        cancellationToken: cancellationToken,
      );
    }
    return load(
      subject,
      episode,
      expandAll: false,
      cancellationToken: cancellationToken,
    );
  }
}

PlaybackLine _line(
  String id, {
  String provider = 'zeluna:test',
  bool animeMirror = false,
  String format = 'hls',
  bool available = true,
  bool serverVerified = false,
  bool clientVerified = false,
  bool publicHttpOnly = false,
  bool requiresClientProbe = false,
  Map<String, String> headers = const {},
  int? episodeId,
  String? url,
  DateTime? expiresAt,
  Duration? latency,
  String cacheState = '',
}) => PlaybackLine(
  id: id,
  episodeId: episodeId ?? _episode.id,
  providerId: provider,
  providerName: provider,
  title: id,
  quality: '1080P',
  format: format,
  animeMirror: animeMirror,
  url: url ?? 'https://$id.example/video.m3u8',
  headers: headers,
  publicHttpOnly: publicHttpOnly,
  requiresClientProbe: requiresClientProbe,
  serverVerified: serverVerified,
  clientVerified: clientVerified,
  expiresAt: expiresAt,
  latency: latency,
  cacheState: cacheState,
  available: available,
);

AnimeEpisode _episodeFor(int number) => AnimeEpisode(
  id: 400602000 + number,
  subjectId: _subject.id,
  number: number,
  title: 'Episode $number',
  airdate: '2026-08-02',
  duration: '24:00',
  description: '',
);

PlaybackLine _verified(PlaybackLine line) => PlaybackLine(
  id: line.id,
  episodeId: line.episodeId,
  providerId: line.providerId,
  providerName: line.providerName,
  title: line.title,
  quality: line.quality,
  format: line.format,
  animeMirror: line.animeMirror,
  url: line.url,
  headers: line.headers,
  publicHttpOnly: line.publicHttpOnly,
  serverVerified: line.serverVerified,
  cacheState: line.cacheState,
  clientVerified: true,
  latency: const Duration(milliseconds: 5),
  available: true,
);

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for state.');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final _ruleState = RulePluginState(customRules: [_rule]);
final _rule = RulePlugin(
  id: 'rule:preferred',
  name: 'Test rule',
  version: '1.0.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'test',
  updatedAt: DateTime.utc(2026, 8, 2),
  qualityScore: 100,
  tags: const <String>[],
  baseUrl: 'https://rule.example',
  searchUrl: 'https://rule.example/search?q={keyword}',
  searchable: true,
  quickSearch: true,
  filterable: false,
);

const _services = ExternalServiceSettings(
  playbackBackendEnabled: true,
  playbackBackendEndpoint: 'https://backend.example',
);

const _subject = AnimeSubject(
  id: 400602,
  title: 'Test subject',
  originalTitle: 'Test subject',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-08-02',
  platform: 'TV',
  language: 'ja',
  region: 'JP',
  status: 'airing',
  categories: [],
  tags: [],
  totalEpisodes: 1,
  source: 'bangumi',
);

const _episode = AnimeEpisode(
  id: 400602001,
  subjectId: 400602,
  number: 1,
  title: 'Episode 1',
  airdate: '2026-08-02',
  duration: '24:00',
  description: '',
);

class _ScopeCacheResolver extends RulePlaybackResolver {
  var calls = 0;

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async => [
    _line('resolve-${++calls}', provider: rule.id, clientVerified: true),
  ];
}

RulePluginState _enabledReviewRules(List<RulePlugin> rules) => RulePluginState(
  installedIds: {for (final rule in rules) rule.id},
  enabledIds: {for (final rule in rules) rule.id},
  customRules: rules,
  approvedPermissionDigests: {
    for (final rule in rules) rule.id: rule.effectiveManifest.permissionDigest,
  },
);

class _ReviewRuleResolver extends RulePlaybackResolver {
  _ReviewRuleResolver(this.load);
  final Future<List<PlaybackLine>> Function(RulePlugin, AnimeEpisode) load;
  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) => load(rule, episode);
}

class _ObservedHeaders extends MapView<String, String> {
  _ObservedHeaders() : super(const {'X-Test': 'untouched'});
  int scans = 0;

  @override
  Iterable<MapEntry<String, String>> get entries {
    scans++;
    return super.entries;
  }
}
