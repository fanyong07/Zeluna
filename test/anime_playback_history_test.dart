import 'dart:convert';
import 'dart:typed_data';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_playback_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

class _Box extends Fake implements Box<dynamic> {
  final data = <dynamic, dynamic>{};
  int writes = 0;
  bool fail = false;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => data[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    writes++;
    if (fail) throw StateError('disk full');
    data[key] = value;
  }
}

PlaybackLine route(
  String tag, {
  int episode = 45,
  int latency = 20,
  String provider = 'crawler.anich',
  String quality = '1080P',
  int? height,
  String? source,
  String? url,
  DateTime? expiresAt,
  bool live = false,
  bool film = false,
  bool feature = false,
}) => PlaybackLine(
  id: 'do-not-save-line-id',
  episodeId: episode,
  providerId: provider,
  providerName: tag,
  sourceName: source ?? tag,
  videoHeight: height,
  title: 'do-not-save-chapter',
  url: url ?? 'https://cdn.example/episode45.mp4?signature=do-not-save-token',
  headers: const {'Referer': 'do-not-save-header'},
  latency: Duration(milliseconds: latency),
  quality: quality,
  format: 'MP4',
  isLive: live,
  expiresAt: expiresAt,
  available: true,
  serverVerified: true,
  animeMirror: true,
  animeEpisodeMirror: !film && !feature,
  animeFeatureMirror: feature,
);

void main() {
  late DateTime now;
  late _Box store;
  late AnimePlaybackHistory history;
  final fast = route('源A');
  final steady = route('源C-2', latency: 880);
  setUp(() {
    now = DateTime.utc(2026, 3, 15);
    store = _Box();
    history = AnimePlaybackHistory(store, now: () => now)
      ..loadForAccount(accountId: 'one', contextVersion: 1)
      ..setNetwork('wifi');
  });
  tearDown(() async {
    store.fail = false;
    await history.settleWrites();
    history.dispose();
  });

  AnimePlaybackSample begin(
    PlaybackLine line, {
    bool recovery = false,
    int version = 1,
  }) =>
      history.begin(line, expectedContextVersion: version, recovery: recovery)!;
  void watch(AnimePlaybackSample sample, {int start = 0, int seconds = 12}) {
    sample.progress(Duration(seconds: start));
    for (var i = 1; i <= seconds; i++) {
      now = now.add(const Duration(seconds: 1));
      sample.progress(Duration(seconds: start + i));
    }
  }

  void play(
    PlaybackLine line, {
    int firstMs = 500,
    int stallSeconds = 0,
    int version = 1,
  }) {
    final sample = begin(line, version: version)
      ..firstFrame(elapsed: Duration(milliseconds: firstMs));
    watch(sample);
    if (stallSeconds > 0) {
      sample.buffering(true);
      now = now.add(Duration(seconds: stallSeconds));
      sample.buffering(false);
    }
    sample.finish();
  }

  void fail(PlaybackLine line) =>
      begin(line).finish(failure: AnimePlaybackFailure.transport);

  test('native starvation fills only a missing buffering interval', () {
    for (var i = 0; i < 3; i++) {
      final missing = begin(fast, recovery: true)
        ..firstFrame(elapsed: const Duration(milliseconds: 500));
      now = now.add(const Duration(seconds: 11));
      missing.finish(
        stalled: true,
        confirmedStall: const Duration(seconds: 10),
      );
      final marked = begin(steady)
        ..firstFrame(elapsed: const Duration(milliseconds: 500))
        ..buffering(true);
      now = now.add(const Duration(seconds: 12));
      marked.finish(stalled: true, confirmedStall: const Duration(seconds: 10));
    }
    expect(history.rankFor(fast)!.stalls, 3);
    expect(history.rankFor(fast)!.failures, 0);
    expect(history.rankFor(fast)!.buffered, const Duration(seconds: 30));
    expect(history.rankFor(fast)!.recoverySuccessRate, 0);
    expect(history.rankFor(steady)!.stalls, 3);
    expect(history.rankFor(steady)!.buffered, const Duration(seconds: 36));
  });
  test(
    'cancelled, unconfirmed and expired slow samples do not affect order',
    () {
      for (final mode in ['expired', 'missing', 'paused', 'seek', 'unframed']) {
        final line = route(
          '源A',
          expiresAt: now.add(Duration(seconds: mode == 'expired' ? 3 : 60)),
        );
        final sample = begin(line);
        if (mode != 'unframed') sample.firstFrame();
        if (mode == 'paused') sample.pause(true);
        if (mode == 'seek') sample.seek(const Duration(seconds: 30));
        now = now.add(const Duration(seconds: 11));
        sample.finish(
          stalled: true,
          confirmedStall: mode == 'missing'
              ? Duration.zero
              : const Duration(seconds: 10),
        );
      }
      expect(history.entryCount, 0);
    },
  );

  test(
    'waits for enough starts, then stability wins over a fast probe and first frame',
    () {
      for (var i = 0; i < 3; i++) {
        expect(history.compare(fast, steady), 0);
        play(fast, firstMs: 20, stallSeconds: 4);
        play(steady, firstMs: 900);
      }
      expect(history.compare(steady, fast), isNegative);
      expect(history.reasonFor(fast), contains('缓冲'));
      expect(history.reasonFor(steady), contains('稳定'));
      expect(history.rankFor(fast)!.samples, 3);
      expect(history.rankFor(fast)!.stalls, 3);
      expect(history.rankFor(fast)!.played, const Duration(seconds: 36));
      expect(history.rankFor(fast)!.buffered, const Duration(seconds: 12));
    },
  );
  test(
    'compares decoded first frame, not HTTP response, within a stability tier',
    () {
      for (var i = 0; i < 3; i++) {
        play(fast, firstMs: 2500);
        play(steady, firstMs: 450);
      }
      expect(history.compare(steady, fast), isNegative);
      expect(
        history.rankFor(steady)!.firstFrame,
        const Duration(milliseconds: 450),
      );
      expect(history.compare(fast, fast), 0);
    },
  );
  test(
    'real consecutive faults cool down for five minutes; a good run releases it',
    () {
      fail(fast);
      expect(history.rankFor(fast), isNull);
      play(fast);
      fail(fast);
      expect(history.rankFor(fast)!.coolingDown, isFalse);
      fail(fast);
      expect(history.rankFor(fast)!.coolingDown, isTrue);
      expect(history.compare(steady, fast), isNegative);
      now = now.add(const Duration(minutes: 5));
      expect(history.rankFor(fast)!.coolingDown, isFalse);
      fail(steady);
      fail(steady);
      expect(history.rankFor(steady)!.coolingDown, isTrue);
      play(steady);
      expect(history.rankFor(steady)!.coolingDown, isFalse);
    },
  );
  test(
    'skips explicit cancellation, pauses, seeks, expired URLs and non-anime playback',
    () {
      begin(fast).cancel();
      begin(fast).finish();
      final paused = begin(fast)
        ..firstFrame()
        ..pause(true)
        ..buffering(true);
      now = now.add(const Duration(seconds: 25));
      paused.finish(failure: AnimePlaybackFailure.timeout);
      final seek = begin(fast)
        ..firstFrame()
        ..progress(Duration.zero)
        ..seek(const Duration(minutes: 18))
        ..buffering(true);
      now = now.add(const Duration(seconds: 10));
      seek
        ..buffering(false)
        ..progress(const Duration(minutes: 18))
        ..finish();
      final expiring = begin(
        route('源A', expiresAt: now.add(const Duration(seconds: 1))),
      );
      now = now.add(const Duration(seconds: 2));
      expiring.finish(failure: AnimePlaybackFailure.transport);
      for (final value in [
        route('源A', provider: 'local'),
        route('源A', provider: 'direct'),
        route('源A', provider: 'network'),
        route('源A', film: true),
        route('源A', live: true),
        route('源A', url: 'file:///demo.mp4'),
        route('源A', expiresAt: now),
      ]) {
        expect(history.begin(value, expectedContextVersion: 1), isNull);
      }
      expect(history.entryCount, 0);
    },
  );
  test(
    'confirmed animation features learn without inheriting an episode cooldown',
    () async {
      final feature = route('源A', feature: true);
      fail(fast);
      fail(fast);
      expect(history.rankFor(fast)?.coolingDown, isTrue);
      expect(history.rankFor(feature), isNull);
      for (var i = 0; i < 3; i++) {
        play(feature);
      }
      await history.settleWrites();
      history.loadForAccount(accountId: 'one', contextVersion: 2);
      history.setNetwork('wifi');
      expect(history.rankFor(feature)?.samples, 3);
      expect(history.rankFor(fast)?.coolingDown, isTrue);
      expect(history.rankFor(route('源A', film: true)), isNull);
    },
  );

  test('requires ten uninterrupted seconds to call a start smooth', () {
    for (var i = 0; i < 3; i++) {
      final sample = begin(fast)..firstFrame();
      watch(sample, seconds: 6);
      watch(sample, start: 110, seconds: 5);
      sample.finish();
    }
    expect(history.entryCount, 0);
    final sample = begin(fast)..firstFrame();
    watch(sample, seconds: 6);
    watch(sample, start: 110, seconds: 10);
    sample.finish();
    expect(history.entryCount, 1);
  });
  test(
    'a measured height overrides a label, and generic inventory labels cannot merge public mirrors',
    () {
      for (var i = 0; i < 3; i++) {
        play(route('源A', source: '聚合线路', height: 720));
      }
      expect(history.rankFor(route('源B', source: '聚合线路', height: 720)), isNull);
      expect(history.rankFor(route('源A', height: 720))?.samples, 3);
      expect(history.rankFor(route('源A', quality: '720P'))?.samples, 3);
      expect(history.rankFor(fast), isNull);
    },
  );
  test(
    'decoded size stays attached to the advertised version after a restart',
    () async {
      final wrongLabel = route('源A', quality: '4K');
      for (var i = 0; i < 3; i++) {
        final sample = begin(wrongLabel)
          ..decodedVideo(width: 3840, height: 2160)
          ..firstFrame()
          ..decodedVideo(width: null, height: 720)
          ..decodedVideo(width: 0, height: -1)
          ..decodedVideo(width: 1280, height: 720)
          ..decodedVideo(width: 1280, height: 720);
        watch(sample);
        sample.finish();
      }
      await history.settleWrites();
      history.loadForAccount(accountId: 'one', contextVersion: 2);
      final rank = history.rankFor(wrongLabel)!;
      expect(rank.decodedSamples, 3);
      expect(rank.decodedWidth, 1280);
      expect(rank.decodedHeight, 720);
      expect(rank.variableDimensions, isFalse);
      expect(history.rankFor(route('源A', quality: '720P')), isNull);
    },
  );
  test(
    'changing adaptive dimensions never produce a made-up average size',
    () async {
      for (var i = 0; i < 3; i++) {
        final sample = begin(steady)
          ..firstFrame()
          ..decodedVideo(width: 1280, height: 720);
        watch(sample);
        if (i == 2) sample.decodedVideo(width: 1920, height: 1080);
        sample.finish();
      }
      await history.settleWrites();
      history.loadForAccount(accountId: 'one', contextVersion: 2);
      final rank = history.rankFor(steady)!;
      expect(rank.decodedSamples, 3);
      expect(rank.variableDimensions, isTrue);
      expect(rank.decodedWidth, isNull);
      expect(rank.decodedHeight, isNull);
    },
  );
  test(
    'missing frame timing cannot masquerade as a faster decoded first frame',
    () {
      for (var i = 0; i < 3; i++) {
        play(fast, firstMs: 0);
        play(steady, firstMs: 300);
      }
      expect(history.rankFor(fast)!.firstFrame, isNull);
      expect(history.compare(steady, fast), lessThanOrEqualTo(0));
    },
  );
  test(
    'ignores ticks across seeks and pauses and never inflates elapsed observations',
    () {
      for (var i = 0; i < 3; i++) {
        final sample = begin(fast)..firstFrame();
        watch(sample);
        sample
          ..pause(true)
          ..buffering(true);
        now = now.add(const Duration(seconds: 6));
        sample
          ..buffering(false)
          ..pause(false)
          ..seek(const Duration(seconds: 800))
          ..buffering(true);
        now = now.add(const Duration(seconds: 1));
        sample
          ..buffering(false)
          ..progress(const Duration(seconds: 802));
        watch(sample, start: 802, seconds: 4);
        sample
          ..finish()
          ..finish(failure: AnimePlaybackFailure.transport);
      }
      final stats = history.rankFor(fast)!;
      expect(stats.played, const Duration(seconds: 48));
      expect(stats.stalls, 0);
      expect(stats.samples, 3);
      expect(stats.seeks, 3);
      expect(stats.seekError, const Duration(seconds: 2));
    },
  );
  test(
    'a seek echo must advance before its buffering becomes a normal stall',
    () {
      for (var i = 0; i < 3; i++) {
        final sample = begin(fast)..firstFrame();
        watch(sample);
        sample
          ..seek(const Duration(seconds: 60))
          ..progress(const Duration(seconds: 60))
          ..buffering(true);
        now = now.add(const Duration(seconds: 3));
        sample
          ..buffering(false)
          ..progress(const Duration(milliseconds: 60100))
          ..progress(const Duration(milliseconds: 60300))
          ..finish();
      }
      final rank = history.rankFor(fast)!;
      expect(rank.stalls, 0);
      expect(rank.seeks, 3);
      expect(rank.seekTime, const Duration(seconds: 3));
      expect(rank.seekError, Duration.zero);
    },
  );
  test('native seek guard beats a moving but stale pre-seek clock', () {
    for (var i = 0; i < 3; i++) {
      final sample = begin(steady)..firstFrame();
      watch(sample);
      sample
        ..seek(const Duration(seconds: 10))
        ..progress(const Duration(seconds: 12), seekInProgress: true)
        ..progress(const Duration(seconds: 13), seekInProgress: true)
        ..buffering(true);
      now = now.add(const Duration(seconds: 2));
      sample
        ..buffering(false)
        ..progress(const Duration(seconds: 10), seekInProgress: true)
        ..progress(const Duration(milliseconds: 10250))
        ..finish();
    }
    final rank = history.rankFor(steady)!;
    expect(rank.stalls, 0);
    expect(rank.seeks, 3);
    expect(rank.seekTime, const Duration(seconds: 2));
    expect(rank.seekError, Duration.zero);
  });
  test(
    'dragging before a frame, a paused drag and a stale tick cannot punish a route',
    () {
      for (var i = 0; i < 3; i++) {
        final sample = begin(fast)
          ..seek(const Duration(seconds: 40))
          ..firstFrame(elapsed: const Duration(seconds: 4))
          ..buffering(true);
        now = now.add(const Duration(seconds: 3));
        sample.buffering(false);
        watch(sample, start: 40);
        sample
          ..pause(true)
          ..seek(const Duration(seconds: 55))
          ..pause(false)
          ..progress(const Duration(seconds: 55))
          ..buffering(true);
        now = now.add(const Duration(seconds: 4));
        sample.buffering(false);
        watch(sample, start: 55);
        sample
          ..seek(const Duration(seconds: 70))
          ..progress(const Duration(seconds: 67))
          ..progress(const Duration(seconds: 68))
          ..finish();
      }
      final rank = history.rankFor(fast)!;
      expect(rank.stalls, 0);
      expect(rank.seeks, 0);
      expect(rank.firstFrame, isNull);
      expect(rank.failures, 0);
    },
  );
  test(
    'a stalled echo kept by the native guard cannot age into a route failure',
    () {
      for (var i = 0; i < 3; i++) {
        final sample = begin(fast)..firstFrame();
        watch(sample);
        sample
          ..seek(const Duration(seconds: 75))
          ..progress(const Duration(seconds: 75), seekInProgress: true);
        now = now.add(const Duration(seconds: 16));
        sample
          ..progress(const Duration(seconds: 75), seekInProgress: true)
          ..buffering(true);
        now = now.add(const Duration(seconds: 5));
        sample.finish(failure: AnimePlaybackFailure.transport);
      }
      expect(history.entryCount, 0);
    },
  );
  test(
    'an unconfirmed seek stops suppressing valid later playback after fifteen seconds',
    () {
      for (var i = 0; i < 3; i++) {
        final sample = begin(fast)
          ..firstFrame()
          ..seek(const Duration(seconds: 400));
        now = now.add(const Duration(seconds: 15));
        watch(sample, start: 50);
        sample.finish();
      }
      final rank = history.rankFor(fast);
      expect(rank?.played, const Duration(seconds: 36));
      expect(rank?.seeks, 0);
      expect(rank?.failures, 0);
    },
  );
  test(
    'network changes and retired scopes reject late callbacks, even after switching back',
    () {
      for (var i = 0; i < 3; i++) {
        play(fast);
      }
      final old = begin(fast);
      history.setNetwork('cellular');
      expect(old.isActive, isFalse);
      expect(history.rankFor(fast), isNull);
      history.setNetwork('wifi');
      old.finish(failure: AnimePlaybackFailure.decoder);
      expect(history.rankFor(fast)!.samples, 3);
      final next = begin(fast);
      history.setNetwork('wifi', changed: true);
      expect(next.isActive, isFalse);
      history.setNetwork('my-private-network');
      expect(history.begin(fast, expectedContextVersion: 1), isNull);
      history.setNetwork('offline');
      expect(history.rankFor(fast), isNull);
    },
  );
  test(
    'groups re-signed episodes by rendition, never serializes media or viewing records',
    () async {
      play(fast);
      play(
        route(
          '源A',
          episode: 78,
          url: 'https://another.example/later.ts?access=hidden',
        ),
      );
      play(fast);
      expect(history.rankFor(fast)!.samples, 3);
      expect(history.rankFor(route('源A-2')), isNull);
      expect(history.rankFor(route('源A', quality: '4K')), isNull);
      expect(store.writes, 0);
      await history.settleWrites();
      expect(store.writes, 1);
      final body = jsonEncode(store.data.values.single);
      for (final key in [
        'do-not-save',
        'http',
        'hidden',
        'another',
        'cdn.example',
        'episode',
        '源A',
        'crawler.anich',
        'Referer',
      ]) {
        expect(body, isNot(contains(key)), reason: key);
      }
      history.loadForAccount(accountId: 'two', contextVersion: 2);
      expect(history.rankFor(fast), isNull);
      expect(history.begin(fast, expectedContextVersion: 1), isNull);
      history.loadForAccount(accountId: 'one', contextVersion: 3);
      expect(history.rankFor(fast)!.samples, 3);
    },
  );
  test(
    'disable and reset stay local to the active account, including failures',
    () async {
      store.data['account.one.my-preferences'] = 'untouched';
      for (var i = 0; i < 3; i++) {
        play(fast);
      }
      final old = begin(fast);
      await history.setEnabled(false, expectedContextVersion: 1);
      expect(history.begin(fast, expectedContextVersion: 1), isNull);
      expect(history.rankFor(fast), isNull);
      expect(history.entryCount, 1);
      await history.setEnabled(true, expectedContextVersion: 1);
      old.finish(failure: AnimePlaybackFailure.timeout);
      expect(history.rankFor(fast)!.samples, 3);
      store.fail = true;
      await expectLater(
        history.reset(expectedContextVersion: 1),
        throwsStateError,
      );
      await expectLater(
        history.setEnabled(false, expectedContextVersion: 1),
        throwsStateError,
      );
      expect(history.enabled, isTrue);
      expect(history.rankFor(fast)!.samples, 3);
      store.fail = false;
      final current = begin(fast);
      await history.reset(expectedContextVersion: 1);
      current.finish(failure: AnimePlaybackFailure.decoder);
      expect(history.entryCount, 0);
      expect(store.data['account.one.my-preferences'], 'untouched');
    },
  );
  test(
    'repeated stalls break a tie on elapsed buffering; failures outrank timing',
    () {
      for (var i = 0; i < 3; i++) {
        final frequent = begin(fast)
          ..firstFrame(elapsed: const Duration(milliseconds: 20));
        watch(frequent);
        for (var s = 0; s < 2; s++) {
          frequent.buffering(true);
          now = now.add(const Duration(seconds: 2));
          frequent.buffering(false);
        }
        frequent.finish();
        play(steady, firstMs: 2000, stallSeconds: 4);
      }
      expect(history.compare(steady, fast), isNegative);
      fail(steady);
      expect(history.compare(steady, fast), isPositive);
    },
  );
  test(
    'fast reselection of the same scope cannot finish an obsolete reset or turn learning off',
    () async {
      for (var i = 0; i < 3; i++) {
        play(steady);
      }
      await history.settleWrites();
      final old = begin(steady);
      final reset = history.reset(expectedContextVersion: 1);
      history.loadForAccount(accountId: 'one', contextVersion: 1);
      await reset;
      expect(old.isActive, isFalse);
      expect(history.rankFor(steady)?.samples, 3);
      expect(begin(steady).isActive, isTrue);
    },
  );
  test(
    'recovery telemetry and seeking do not alter the decoded startup comparison',
    () {
      for (var i = 0; i < 3; i++) {
        final recovered = begin(steady, recovery: true);
        now = now.add(const Duration(milliseconds: 750));
        recovered.firstFrame();
        watch(recovered);
        recovered.seek(const Duration(minutes: 2));
        now = now.add(const Duration(milliseconds: 300));
        recovered.progress(const Duration(seconds: 15));
        now = now.add(const Duration(milliseconds: 250));
        recovered.progress(const Duration(seconds: 121));
        now = now.add(const Duration(milliseconds: 250));
        recovered.progress(const Duration(milliseconds: 121250));
        recovered.finish();
      }
      expect(
        history.rankFor(steady)?.recovery,
        const Duration(milliseconds: 750),
      );
      expect(
        history.rankFor(steady)?.seekTime,
        const Duration(milliseconds: 800),
      );
      expect(history.rankFor(steady)?.seekError, const Duration(seconds: 1));
      expect(
        history.rankFor(steady)?.firstFrame,
        const Duration(milliseconds: 750),
      );
    },
  );
  test('each recovery has a single outcome even after a late read error', () {
    final ok = begin(steady, recovery: true)
      ..firstFrame(elapsed: const Duration(milliseconds: 800));
    watch(ok);
    ok.buffering(true);
    now = now.add(const Duration(seconds: 3));
    ok
      ..buffering(false)
      ..finish();
    begin(steady, recovery: true)
      ..firstFrame(elapsed: const Duration(milliseconds: 300))
      ..finish(failure: AnimePlaybackFailure.transport);
    begin(steady, recovery: true).finish(failure: AnimePlaybackFailure.timeout);
    begin(steady, recovery: true).cancel();
    final rank = history.rankFor(steady)!;
    expect(rank.samples, 3);
    expect(rank.failures, 2);
    expect(rank.recoverySuccessRate, closeTo(1 / 3, .001));
    expect(rank.recovery, const Duration(milliseconds: 800));
    expect(rank.bufferFraction, closeTo(.2, .001));
    expect(rank.interruptionsPerHour, 300);
  });
  test(
    'stale saves and late settings from a previous account cannot mutate a new one',
    () async {
      final old = begin(fast);
      fail(fast);
      history.loadForAccount(accountId: 'two', contextVersion: 2);
      old.finish(failure: AnimePlaybackFailure.transport);
      await history.setEnabled(false, expectedContextVersion: 1);
      await history.reset(expectedContextVersion: 1);
      await history.settleWrites();
      expect(store.writes, 0);
      expect(history.enabled, isTrue);
      expect(history.entryCount, 0);
      play(steady, version: 2);
      await history.settleWrites();
      expect(
        store.data.keys.single,
        'account.two.$animePlaybackHistorySettingsKey',
      );
    },
  );
  test(
    'malformed and future dated data does not quarantine future opens',
    () async {
      fail(fast);
      fail(fast);
      await history.settleWrites();
      final data = store.data.values.single as Map;
      final row = (data['routes'] as Map).values.single as Map;
      final day = (row['days'] as Map).values.single as Map;
      row['until'] = now.add(const Duration(days: 800)).millisecondsSinceEpoch;
      history.loadForAccount(accountId: 'one', contextVersion: 2);
      expect(history.rankFor(fast), isNull);
      day['attempts'] = -4;
      history.loadForAccount(accountId: 'one', contextVersion: 3);
      expect(history.entryCount, 0);
      play(steady, version: 3);
      await history.settleWrites();
      expect(history.entryCount, 1);
    },
  );
  test(
    'real Hive memory box retains account settings, cooldown and aggregates across owners',
    () async {
      final box = await Hive.openBox<dynamic>(
        'history_anime_metrics',
        bytes: Uint8List(0),
      );
      addTearDown(box.close);
      AnimePlaybackHistory create() {
        final service = AnimePlaybackHistory(box, now: () => now)
          ..loadForAccount(accountId: null, contextVersion: 9)
          ..setNetwork('wifi');
        addTearDown(service.dispose);
        return service;
      }

      final h1 = create();
      for (var i = 0; i < 2; i++) {
        h1
            .begin(fast, expectedContextVersion: 9)!
            .finish(failure: AnimePlaybackFailure.decoder);
      }
      await h1.setEnabled(false, expectedContextVersion: 9);
      final h2 = create();
      expect(h2.enabled, isFalse);
      expect(h2.rankFor(fast), isNull);
      await h2.setEnabled(true, expectedContextVersion: 9);
      expect(h2.rankFor(fast)?.coolingDown, isTrue);
      now = now.add(const Duration(minutes: 5));
      expect(h2.rankFor(fast), isNull);
      await h2.reset(expectedContextVersion: 9);
      final h3 = create();
      expect(h3.entryCount, 0);
      expect(h3.enabled, isTrue);
    },
  );
  test(
    'restoring an account purges expired days on disk even without new playbacks',
    () async {
      play(fast);
      now = now.add(const Duration(days: 18));
      play(fast);
      await history.settleWrites();
      Map routes() => (store.data.values.single as Map)['routes'] as Map;
      Map days() => (routes().values.single as Map)['days'] as Map;
      expect(days(), hasLength(2));
      now = now.add(const Duration(days: 12));
      history.loadForAccount(accountId: 'one', contextVersion: 2);
      await history.settleWrites();
      expect(days(), hasLength(1));
      now = now.add(const Duration(days: 30));
      history.loadForAccount(accountId: 'one', contextVersion: 3);
      await history.settleWrites();
      expect(routes(), isEmpty);
    },
  );
  test(
    'expires individual daily buckets and bounds retained route cardinality',
    () async {
      play(fast);
      now = now.add(const Duration(days: 28));
      play(fast);
      play(fast);
      expect(history.rankFor(fast)!.samples, 3);
      now = now.add(const Duration(days: 2));
      expect(history.rankFor(fast), isNull);
      expect(history.entryCount, 1);
      now = now.add(const Duration(days: 30));
      expect(history.entryCount, 0);
      for (var i = 0; i < AnimePlaybackHistory.maxEntries + 3; i++) {
        fail(route('源B', provider: 'test-source-$i'));
      }
      expect(history.entryCount, AnimePlaybackHistory.maxEntries);
    },
  );
}
