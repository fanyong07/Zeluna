import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/reviewed_hls.dart';
import 'package:anime/src/playback/anime_playback_history.dart';
import 'package:anime/src/playback/anime_route_order.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/lines/playback_line_repository.dart';
import 'package:anime/src/player/lines/playback_route_selector.dart';
import 'package:anime/src/rules/media_probe_budget.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';

const _subject = AnimeSubject(
  id: 100,
  stableKey: 'bangumi:100',
  title: '测试番剧',
  originalTitle: '',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);
const _episode = AnimeEpisode(
  id: 42,
  subjectId: 100,
  number: 2,
  title: '',
  airdate: null,
  duration: '',
  description: '',
);

PlaybackLine _line(
  String name, {
  String group = '源A',
  int height = 1080,
  int ms = 20,
  int episode = 42,
  bool checked = true,
  bool feature = false,
  bool available = true,
  bool rejected = false,
  bool reported = false,
  bool expired = false,
  double seconds = 1430,
  String subtitle = '简中',
  String host = 'media.xhscdn.com',
  String? address,
}) => PlaybackLine(
  id: name,
  providerId: 'crawler.anich',
  providerName: group,
  sourceName: group,
  sourceInventoryId: 'crawler.anich',
  episodeId: episode,
  url: address ?? 'https://$host/$name.mp4',
  available: available,
  clientVerified: checked,
  serverVerified: checked,
  requiresClientProbe: !checked,
  episodeFound: !rejected,
  captionEvidence: reported ? RouteAdRisk.burnedIn : RouteAdRisk.unknown,
  expiresAt: expired ? DateTime.utc(2000) : null,
  title: '第1集 · $subtitle',
  quality: height == 2160 ? '4K' : '1080P',
  videoHeight: height,
  format: 'MP4',
  vodSeconds: seconds,
  animeMirror: true,
  animeEpisodeMirror: !feature,
  animeFeatureMirror: feature,
  latency: Duration(milliseconds: ms),
);

const _preferB = AnimeRouteDefaults(sourceOrder: ['源B', '源A']);
const _fourK = AnimeRouteDefaults(
  quality: AnimeRouteQuality.p2160,
  subtitle: AnimeRouteSubtitle.simplified,
);

AnimeRouteOrder _order({
  AnimeRouteDefaults global = const AnimeRouteDefaults(),
  PlaybackLine? pinned,
  PlaybackLine? remembered,
  AnimePlaybackHistory? history,
}) => AnimeRouteOrder(
  episodeId: 42,
  catalogKey: 'bangumi:100',
  choice: AnimeRouteChoice(
    global: global,
    pinned: pinned,
    remembered: remembered,
  ),
  history: history,
);

PlaybackLineController _controller(AnimeRouteOrder? Function() read) {
  final c = PlaybackLineController(catalogKey: 'bangumi:100', animeOrder: read);
  addTearDown(c.dispose);
  return c;
}

void main() {
  setUp(LocalRouteRanker.instance.resetForTesting);
  tearDown(LocalRouteRanker.instance.resetForTesting);

  test(
    'quick, expanded and reserve checks inherit one budget but separate cancellation',
    () async {
      final budget = MediaProbeBudget();
      addTearDown(budget.dispose);
      final tokens = <RulePlaybackCancellationToken>[];
      final observed = <RulePlaybackCancellationToken>[];
      final a = _line('a');
      final b = _line('b', group: '源B');
      final repository = PlaybackLineRepository(
        initialEpisodeId: 42,
        tokenFactory: () {
          final owner = RulePlaybackCancellationToken(probeBudget: budget);
          tokens.add(owner);
          return owner;
        },
        animeOrder: () => _order(global: _preferB),
        loadQuickLines: (_, _, token) async {
          observed.add(token);
          return [a, b];
        },
        verifyLine: (_, _) => throw StateError('already verified'),
        loadExpandedLines: (_, _, token) {
          observed.add(token);
          return const Stream.empty();
        },
        loadSingleBackup: (_, _, _, token) async {
          observed.add(token);
          return [a];
        },
      );
      addTearDown(repository.dispose);
      final quick = await repository.lookupQuick(
        subject: _subject,
        episode: _episode,
        progressive: true,
      );
      expect(quick?.playableLines, [b, a]);
      await repository.cancelLookup();
      expect(tokens.single.isCancelled, isTrue);
      final done = Completer<void>();
      expect(
        repository.startExpandedLookup(
          subject: _subject,
          episode: _episode,
          hasActivePlayableLine: true,
          preserveLoadedLine: (rows) => rows,
          onUpdate: (_) {},
          onError: done.completeError,
          onDone: done.complete,
        ),
        isTrue,
      );
      await done.future;
      await repository.prepareSingleBackup(
        subject: _subject,
        episode: _episode,
        currentLine: b,
        preserveLoadedLine: (rows) => rows,
      );
      expect(tokens, hasLength(3));
      expect(observed, tokens);
      expect(tokens[1].isCancelled, isFalse);
      expect(tokens[2].isCancelled, isFalse);
    },
  );

  test(
    'preferred pending probes run first, retaining the parent budget only',
    () async {
      final budget = MediaProbeBudget();
      addTearDown(budget.dispose);
      final owner = RulePlaybackCancellationToken(probeBudget: budget);
      final tried = <String>[];
      late RulePlaybackCancellationToken child;
      final result = await selectFirstReadyPlaybackRoute(
        [
          _line('a', checked: false),
          _line('b', group: '源B', checked: false),
          _line('c', group: '源C', checked: false),
        ],
        parent: owner,
        animeOrder: _order(global: _preferB),
        concurrency: 1,
        verify: (line, token) async {
          tried.add(line.id);
          child = token;
          if (line.id == 'b') throw TimeoutException('unavailable');
          return line.withEvidence(outcome: ClientProbeOutcome.passed);
        },
      );
      expect(tried, ['b', 'a']);
      expect(result.single.id, 'a');
      expect(child.probeBudget, same(budget));
      expect(child.isCancelled, isTrue);
      expect(owner.isCancelled, isFalse);
    },
  );

  test(
    'preference does not hold a ready hit for a silent pending probe',
    () async {
      final owner = RulePlaybackCancellationToken();
      final silent = Completer<PlaybackLine>();
      final ordinary = _line('a', checked: false);
      final preferred = _line('b', group: '源B', checked: false);
      final tried = <String>[];
      final result = await selectFirstReadyPlaybackRoute(
        [ordinary, preferred],
        parent: owner,
        animeOrder: _order(global: _preferB),
        verify: (line, token) {
          tried.add(line.id);
          return line == preferred
              ? silent.future
              : Future.value(
                  line.withEvidence(outcome: ClientProbeOutcome.passed),
                );
        },
      ).timeout(const Duration(seconds: 1));
      expect(tried, ['b', 'a']);
      expect(result.single.id, 'a');
      silent.complete(_line('b', group: '源B'));
    },
  );

  test(
    'cooldown permits a verified retry and learning off restores the old order',
    () async {
      var now = DateTime.utc(2026);
      final history = AnimePlaybackHistory.inMemory(now: () => now)
        ..loadForAccount(accountId: null, contextVersion: 1)
        ..setNetwork('wifi');
      addTearDown(history.dispose);
      final a = _line('a');
      final b = _line('b', group: '源B', ms: 250);
      final lines = [a, b];
      var order = _order(history: history);
      final c = _controller(() => order);
      for (var i = 0; i < 2; i++) {
        history
            .begin(a, expectedContextVersion: 1)!
            .finish(failure: AnimePlaybackFailure.transport);
      }
      expect(c.preferredPlayableLine(lines), same(b));
      expect(c.preferredPlayableLine([a]), same(a));
      expect(c.preferredPlayableLine([b]), same(b));
      await history.setEnabled(false, expectedContextVersion: 1);
      expect(c.preferredPlayableLine(lines), same(a));
      expect(order.prioritizeForProbe(lines), same(lines));
      await history.setEnabled(true, expectedContextVersion: 1);
      expect(c.preferredPlayableLine(lines), same(b));
      now = now.add(const Duration(minutes: 5));
      expect(c.preferredPlayableLine(lines), same(a));
      order = _order(history: history, pinned: b);
      expect(c.preferredPlayableLine(lines), same(b));
      history.loadForAccount(accountId: 'other', contextVersion: 2);
      // A late callback from the old account cannot launch any of its rows.
      expect(c.preferredPlayableLine(lines), isNull);
      order = _order(history: history);
      expect(c.preferredPlayableLine(lines), same(a));
    },
  );

  test('with no signals all legacy choices and probe order remain intact', () {
    final order = _order();
    final primary = _line('primary', ms: 120);
    final quicker = _line('quick', group: '源B');
    final lines = [primary, quicker];
    final c = _controller(() => order);
    expect(order.preferReady(lines), isNull);
    expect(order.prioritizeForProbe(lines), same(lines));
    expect(c.preferredPlayableLine(lines), same(quicker));
    c.rememberDecodedLine(primary);
    expect(c.preferredPlayableLine(lines), same(primary));
    expect(c.preparedRoutes(lines, 42).first, same(primary));
    expect(c.nextPlayableLine(currentLine: null, lines: lines), same(primary));
  });

  test(
    'the series choice, global order and automatic memory remain separate',
    () {
      final fast = _line('a');
      final chosen = _line('b', group: '源B', ms: 800);
      final pinned = _line('c', group: '源C', ms: 900);
      final prior = _line('old_c', episode: 41, group: '源C');
      final rows = [fast, chosen, pinned];
      AnimeRouteOrder? order = _order(
        global: _preferB,
        pinned: prior,
        remembered: fast,
      );
      expect(order.preferReady(rows), same(pinned));
      final c = _controller(() => order)..rememberDecodedLine(fast);
      expect(c.preferredPlayableLine(rows), same(pinned));
      expect(c.expandedStartup(rows, episodeId: 42).line, same(pinned));
      expect(c.preparedRoutes(rows, 42).first, same(pinned));
      expect(c.nextPlayableLine(currentLine: fast, lines: rows), same(pinned));
      expect(c.preferredPlayableLine([fast, chosen]), same(chosen));
      expect(c.preferredPlayableLine(rows), same(pinned));
      order = _order(global: _preferB, remembered: pinned);
      expect(c.preferredPlayableLine(rows), same(chosen));
      order = _order(remembered: pinned);
      expect(c.preferredPlayableLine(rows), same(pinned));
      order = null;
      expect(c.preferredPlayableLine(rows), same(fast));
    },
  );

  test('4K simplified returns after a temporary 1080p fallback', () {
    final hd = _line('hd');
    final other = _line('traditional', subtitle: '繁中', height: 2160);
    final wanted = _line('uhd', height: 2160, ms: 900);
    final order = _order(global: _fourK, remembered: hd);
    final c = _controller(() => order);
    expect(c.preferredPlayableLine([other, hd, wanted]), same(wanted));
    expect(c.preferredPlayableLine([hd]), same(hd));
    c.rememberDecodedLine(hd);
    expect(c.preferredPlayableLine([hd, wanted]), same(wanted));
    expect(
      c.preparedRoutes([hd, wanted], 42, recentlyDecoded: hd).first,
      same(wanted),
    );
  });

  test('a preference can move a pending probe but never grant playback', () {
    final ready = _line('a', ms: 800);
    final pending = _line('b', group: '源B', checked: false, available: false);
    final order = _order(global: _preferB);
    final c = _controller(() => order);
    final lines = [ready, pending];
    expect(order.prioritizeForProbe(lines), [pending, ready]);
    expect(pending.clientVerified, isFalse);
    expect(order.preferReady([pending]), isNull);
    expect(c.preferredPlayableLine(lines), same(ready));
    expect(c.preferredPlayableLine([pending]), isNull);
    expect(lines, [ready, pending]);
  });

  test(
    'only an explicit choice may elevate a recovery source over domestic anime',
    () {
      final domestic = _line('domestic', ms: 550);
      final remote = _line('remote', group: '源B', host: 'media.example');
      final rows = [remote, domestic];
      var order = _order(remembered: remote);
      final c = _controller(() => order);
      expect(c.preferredPlayableLine(rows), same(domestic));
      expect(c.preparedRoutes(rows, 42), [domestic, remote]);
      expect(
        c.nextPlayableLine(currentLine: null, lines: rows),
        same(domestic),
      );
      order = _order(pinned: remote);
      expect(c.preferredPlayableLine(rows), same(remote));
      expect(c.preparedRoutes(rows, 42), [remote, domestic]);
    },
  );

  test(
    'a disabled source cannot run a probe through a stale preference',
    () async {
      final blocked = _line(
        'blocked',
        group: '源B',
        checked: false,
      ).withEvidence(diagnosticStatus: PlaybackDiscoveryStatus.sourceDisabled);
      final fresh = _line('next', checked: false);
      final tried = <String>[];
      final checked = await selectFirstReadyPlaybackRoute(
        [blocked, fresh],
        parent: RulePlaybackCancellationToken(),
        animeOrder: _order(pinned: blocked),
        concurrency: 1,
        verify: (line, _) async {
          tried.add(line.id);
          return line.withEvidence(outcome: ClientProbeOutcome.passed);
        },
      );
      expect(tried, ['next']);
      expect(checked.single.id, 'next');
    },
  );

  test(
    'a verified flag cannot republish a blocked quick hit, even alone',
    () async {
      final disabled = _line(
        'disabled',
        group: '源B',
      ).withEvidence(diagnosticStatus: PlaybackDiscoveryStatus.sourceDisabled);
      final safe = _line('safe');
      for (final order in [_order(), _order(pinned: disabled)]) {
        for (final bad in [
          disabled,
          _line('wrong', episode: 41),
          _line('absent', rejected: true),
          _line('foreign').withEvidence(matched: false),
          _line('clip', address: 'https://media.example/video/6s/ad.mp4'),
        ]) {
          expect(order.isSelectable(bad), isFalse, reason: bad.id);
          for (final keep in [false, true]) {
            final rows = await selectFirstReadyPlaybackRoute(
              [bad, if (keep) safe],
              parent: RulePlaybackCancellationToken(),
              animeOrder: order,
              verify: (_, _) => throw StateError('already checked'),
            );
            expect(rows, [if (keep) safe], reason: bad.id);
          }
        }
      }
    },
  );

  test('a probe result cannot lend its success to a disabled row', () async {
    final blocked = _line('blocked', group: '源B', checked: false);
    final tried = <String>[];
    final result = await selectFirstReadyPlaybackRoute(
      [blocked, _line('other', checked: false)],
      parent: RulePlaybackCancellationToken(),
      animeOrder: _order(pinned: blocked),
      concurrency: 1,
      verify: (line, _) async {
        tried.add(line.id);
        return line.withEvidence(
          outcome: ClientProbeOutcome.passed,
          diagnosticStatus: line == blocked
              ? PlaybackDiscoveryStatus.quarantined
              : PlaybackDiscoveryStatus.serverVerified,
        );
      },
    );
    expect(tried, ['blocked', 'other']);
    expect(result.single.id, 'other');
  });

  test('manual-only rows stay visible but never stop a clean probe', () async {
    final flagged = _line('flagged', group: '源B', reported: true);
    final order = _order(pinned: flagged);
    expect(order.isSelectable(flagged), isTrue);
    expect(order.isReady(flagged), isFalse);
    expect(order.isSelectable(_line('pending', checked: false)), isFalse);
    expect(order.isSelectable(flagged.withEvidence(matched: false)), isFalse);
    final rows = await selectFirstReadyPlaybackRoute(
      [flagged, _line('next', checked: false)],
      parent: RulePlaybackCancellationToken(),
      animeOrder: order,
      verify: (line, _) async =>
          line.withEvidence(outcome: ClientProbeOutcome.passed),
    );
    expect(rows.map((line) => line.id), ['next', 'flagged']);
  });

  test('account changes retire an in-flight quick selection', () async {
    final history = AnimePlaybackHistory.inMemory()
      ..loadForAccount(accountId: 'one', contextVersion: 1);
    addTearDown(history.dispose);
    final order = _order(history: history, global: _preferB);
    final tried = <String>[];
    final rows = await selectFirstReadyPlaybackRoute(
      [_line('a', checked: false), _line('b', group: '源B', checked: false)],
      parent: RulePlaybackCancellationToken(),
      animeOrder: order,
      concurrency: 1,
      verify: (line, _) async {
        tried.add(line.id);
        history.loadForAccount(accountId: 'two', contextVersion: 2);
        return line.withEvidence(outcome: ClientProbeOutcome.passed);
      },
    );
    expect(tried, ['b']);
    expect(rows, isEmpty);
    expect(order.isSelectable(_line('later')), isFalse);
    expect(order.canProbe(_line('later', checked: false)), isFalse);
  });

  test(
    'a preferred alias cannot mask a reviewed conflict at startup',
    () async {
      final alias = _line('alias', group: '源B').withEvidence(format: 'HLS');
      final owner = _line('owner', address: alias.url).withEvidence(
        format: 'HLS',
        reviewedHls: ReviewedHls.byContent(
          'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199',
        ),
      );
      final order = AnimeRouteOrder(
        episodeId: alias.episodeId,
        catalogKey: 'bangumi:231261',
        choice: AnimeRouteChoice(pinned: alias),
      );
      final rows = await selectFirstReadyPlaybackRoute(
        [alias, owner, _line('other', checked: false)],
        parent: RulePlaybackCancellationToken(),
        animeOrder: order,
        verify: (line, _) async =>
            line.withEvidence(outcome: ClientProbeOutcome.passed),
      );
      expect(rows.first.id, 'other');
      expect(rows.where(order.isReady).map((line) => line.id), ['other']);
      expect(rows.every(order.isSelectable), isTrue);
      expect(alias.reviewedHls, isNull);
    },
  );

  test(
    'preference retry reviews the full current episode before filtering',
    () {
      final alias = _line('alias', group: '源B').withEvidence(format: 'HLS');
      final owner = _line('owner', address: alias.url).withEvidence(
        format: 'HLS',
        reviewedHls: ReviewedHls.byContent(
          'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199',
        ),
      );
      final order = AnimeRouteOrder(
        episodeId: alias.episodeId,
        catalogKey: 'bangumi:231261',
        choice: AnimeRouteChoice(pinned: alias),
      );
      expect(order.retryCandidates([alias]), [alias]);
      expect(order.retryCandidates([alias], evidence: [owner]), isEmpty);
      expect(order.retryCandidates([alias, owner]), isEmpty);
      expect(alias.reviewedHls, isNull);
      final pending = _line(
        'pending',
        group: '源B',
        checked: false,
      ).withEvidence(format: 'HLS');
      expect(order.retryCandidates([pending], evidence: [owner]), [pending]);
      expect(order.preferReady([pending]), isNull);
    },
  );

  test('no preference can override verification, scope, risk or failure', () {
    final good = _line('good', ms: 170);
    final order = _order(global: _preferB);
    final c = _controller(() => order);
    for (final bad in [
      _line('wrong', group: '源B', episode: 41),
      _line('expired', group: '源B', expired: true),
      _line('pending', group: '源B', checked: false),
      _line('ads', group: '源B', reported: true),
      _line('absent', group: '源B', rejected: true),
      _line('missing', group: '源B', available: false),
      _line('foreign', group: '源B').withEvidence(matched: false),
      _line(
        'user',
        group: '源B',
        address: 'https://name@media.example/file.mp4',
      ),
      for (final state in const [
        PlaybackDiscoveryStatus.sourceDisabled,
        PlaybackDiscoveryStatus.retired,
        PlaybackDiscoveryStatus.circuitSuppressed,
        PlaybackDiscoveryStatus.quarantined,
        PlaybackDiscoveryStatus.candidateUnadmitted,
        PlaybackDiscoveryStatus.unsupportedContentType,
        PlaybackDiscoveryStatus.compatibilityInactive,
        PlaybackDiscoveryStatus.routeUnavailable,
        PlaybackDiscoveryStatus.matchedNoEpisode,
      ])
        _line(state, group: '源B').withEvidence(diagnosticStatus: state),
      _line(
        'clip',
        group: '源B',
        address: 'https://media.example/video/6s/ad.mp4',
      ),
    ]) {
      expect(order.preferReady([bad]), isNull, reason: bad.id);
      expect(
        c.nextPlayableLine(currentLine: null, lines: [bad, good]),
        same(good),
        reason: bad.id,
      );
      expect(c.preferredPlayableLine([bad, good]), same(good), reason: bad.id);
      expect(
        c.preparedRoutes([bad, good], 42).first,
        same(good),
        reason: bad.id,
      );
    }
    final failed = _line('failure', group: '源B');
    c.markFailure(failed, definitive: true);
    expect(c.preferredPlayableLine([failed, good]), same(good));
    c.reportAd(_line('reported', group: '源B'));
    expect(
      c.preferredPlayableLine([_line('reported', group: '源B'), good]),
      same(good),
    );
  });

  test(
    'resuming keeps the correct edit, excludes aliases and stays explicit',
    () {
      final current = _line('now');
      final alias = _line('alias', group: '源B', address: current.url);
      final wrong = _line('long', group: '源B', seconds: 1500);
      final match = _line('match', group: '源C', ms: 700);
      final c = _controller(() => _order(global: _preferB));
      expect(
        c.nextPlayableLine(
          currentLine: current,
          lines: [wrong, alias, match],
          currentDuration: const Duration(seconds: 1430),
        ),
        same(match),
      );
      final rows = [current, wrong, match];
      expect(
        c.preserveLoadedLineIfProbeDisagrees(
          lines: rows,
          currentLine: current,
          loadedUrl: current.url,
          playbackFailed: false,
        ),
        same(rows),
      );
    },
  );

  test(
    'animated movie order honors the exact feature, its runtime and preferences',
    () {
      final fast = _line('a', feature: true, seconds: 7200);
      final target = _line(
        'b',
        feature: true,
        group: '源B',
        ms: 250,
        seconds: 7200,
      );
      final tv = _line('tv', group: '源B');
      final conflicting = _line(
        'other',
        feature: true,
        group: '源B',
        seconds: 5800,
      ).withEvidence(catalogRuntime: '02:00:00');
      final order = AnimeRouteOrder(
        episodeId: 42,
        catalogKey: 'bangumi:100',
        catalogMovie: true,
        choice: AnimeRouteChoice(global: _preferB),
      );
      expect(order.admits(tv), isFalse);
      expect(_order(global: _preferB).admits(target), isFalse);
      expect(order.isReady(conflicting), isFalse);
      expect(order.retryCandidates([tv, conflicting, fast, target]), [target]);
      final c = PlaybackLineController(
        catalogKey: 'bangumi:100',
        catalogMovie: true,
        animeOrder: () => order,
      );
      addTearDown(c.dispose);
      expect(
        c.preferredPlayableLine([tv, conflicting, fast, target]),
        same(target),
      );
      expect(c.preferredPlayableLine([tv, conflicting, fast]), same(fast));
    },
  );

  test('no policy injection into movie, live-action or offline players', () {
    final fast = _line('a');
    final slow = _line('b', group: '源B', ms: 250);
    AnimeRouteOrder? read() => _order(global: _preferB);
    for (final c in [
      PlaybackLineController(animeOrder: read, catalogMovie: true),
      PlaybackLineController(animeOrder: read, onlineCatalog: false),
      PlaybackLineController(animeOrder: read, allowBurnedInFallback: true),
    ]) {
      expect(c.preferredPlayableLine([fast, slow]), same(fast));
      c.dispose();
    }
  });

  test(
    'undoing one in-memory report cannot undo another or lift a hard block',
    () {
      final first = _line('one');
      final second = _line('two', group: '源B');
      final blocked = _line('blocked', group: '源C', reported: true);
      final c = _controller(() => _order(global: _preferB));
      c.reportAd(first);
      c.reportAd(second);
      LocalRouteRanker.instance.clearAdReports();
      expect(c.preferredPlayableLine([first, second]), isNull);
      c.undoAdReport(first);
      c.undoAdReport(blocked);
      expect(c.preferredPlayableLine([first, second]), same(first));
      expect(c.preferredPlayableLine([blocked]), isNull);
    },
  );

  test('stable playback wins against fast probes, without overriding pins', () {
    var now = DateTime.utc(2026);
    final history = AnimePlaybackHistory.inMemory(now: () => now)
      ..loadForAccount(accountId: null, contextVersion: 1)
      ..setNetwork('wifi');
    addTearDown(history.dispose);
    final rapid = _line('rapid');
    final stable = _line('stable', group: '源B', ms: 390);
    void watch(PlaybackLine line, {bool stall = false}) {
      final sample = history.begin(line, expectedContextVersion: 1)!
        ..firstFrame(elapsed: const Duration(milliseconds: 440));
      for (var i = 0; i <= 15; i++) {
        sample.progress(Duration(seconds: i));
        now = now.add(const Duration(seconds: 1));
      }
      if (stall) {
        sample.buffering(true);
        now = now.add(const Duration(seconds: 6));
        sample.buffering(false);
      }
      sample.finish();
    }

    var order = _order(history: history);
    final c = _controller(() => order);
    final lines = [rapid, stable];
    for (var i = 0; i < 3; i++) {
      expect(c.preferredPlayableLine(lines), same(rapid));
      watch(rapid, stall: true);
      watch(stable);
    }
    expect(c.preferredPlayableLine(lines), same(stable));
    expect(order.prioritizeForProbe(lines), [stable, rapid]);
    expect(c.preparedRoutes(lines, 42).first, same(stable));
    expect(c.nextPlayableLine(currentLine: null, lines: lines), same(stable));
    order = _order(history: history, pinned: rapid);
    expect(c.preferredPlayableLine(lines), same(rapid));
    order = _order(history: history);
    history.setNetwork('cellular');
    expect(c.preferredPlayableLine(lines), same(rapid));
    history.setNetwork('wifi');
    expect(c.preferredPlayableLine(lines), same(stable));
    history.loadForAccount(accountId: 'other', contextVersion: 2);
    expect(c.preferredPlayableLine(lines), isNull);
    order = _order(history: history);
    expect(c.preferredPlayableLine(lines), same(rapid));
  });
}
