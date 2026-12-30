import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_probe_session.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';

PlaybackLine _row(
  int id, {
  String? url,
  Map<String, String> headers = const {},
  bool public = true,
  bool requiresCheck = false,
  bool mirror = false,
  String status = '',
  DateTime? expires,
  bool live = false,
  int episode = 42,
  String provider = 'crawler.anich',
}) => PlaybackLine(
  id: 'route-$id',
  episodeId: episode,
  providerId: provider,
  providerName: '源A-$id',
  title: '第1集',
  quality: '1080P',
  url: url ?? 'https://cdn${id % 17}.example/$id.mp4',
  headers: headers,
  publicHttpOnly: public,
  format: 'mp4',
  available: !requiresCheck,
  serverVerified: !requiresCheck,
  requiresClientProbe: requiresCheck,
  animeMirror: mirror,
  animeEpisodeMirror: mirror,
  diagnosticStatus: status,
  isLive: live,
  expiresAt: expires,
  latency: const Duration(milliseconds: 20),
);

PlaybackLine _measured(PlaybackLine row, [int ms = 110]) => row.withEvidence(
  outcome: ClientProbeOutcome.passed,
  latency: Duration(milliseconds: ms),
  sizeBytes: 65000000,
);

final class _Flight {
  _Flight(this.row, this.token);
  final PlaybackLine row;
  final RulePlaybackCancellationToken token;
  final result = Completer<PlaybackLine>();

  void finish([PlaybackLine? value]) {
    if (!result.isCompleted) result.complete(value ?? _measured(row));
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

final class _Harness {
  DateTime now = DateTime.utc(2026, 12, 30);
  final calls = <_Flight>[];
  final results = <PlaybackLine>[];
  final rejected = <PlaybackLine>[];
  final needsThirdSample = <String>{};
  void Function(PlaybackLine)? published;
  final active = <String, int>{};
  int peak = 0;
  int hostPeak = 0;
  late final session = AnimeProbeSession(
    episodeId: 42,
    now: () => now,
    needsPanelSample: (line) => needsThirdSample.contains(line.id),
    verify: (line, token) async {
      final host = Uri.parse(line.url!).host;
      final flight = _Flight(line, token);
      calls.add(flight);
      final running = active[host] = (active[host] ?? 0) + 1;
      if (running > hostPeak) hostPeak = running;
      final count = active.values.fold(0, (a, b) => a + b);
      if (count > peak) peak = count;
      try {
        return await flight.result.future;
      } finally {
        active[host] = active[host]! - 1;
      }
    },
    onResult: (before, checked) {
      expect(before.episodeId, checked.episodeId);
      results.add(checked);
      published?.call(checked);
    },
    onRejection: (previous, rejectedLine) => rejected.add(rejectedLine),
  );

  void sync(
    List<PlaybackLine> rows, {
    bool ready = true,
    bool scanning = false,
    bool buffering = false,
  }) {
    session.sync(rows, scanning: scanning, ready: ready, buffering: buffering);
  }

  Future<void> drain() async {
    for (var wave = 0; wave < 110; wave++) {
      await _settle();
      final pending = calls.where((job) => !job.result.isCompleted).toList();
      if (pending.isEmpty) return;
      for (final job in pending) {
        job.finish();
      }
    }
    fail('Probe queue never became idle');
  }
}

void main() {
  late _Harness h;
  setUp(() => h = _Harness());
  tearDown(() => h.session.dispose());

  test(
    'panel checks only released anime requests before discovery ends',
    () async {
      final rows = List.generate(
        38,
        (id) => _row(id, requiresCheck: true, mirror: true),
      );
      final extra = _row(70, requiresCheck: true);
      final released = rows.skip(12).map(playbackMediaRequestKey).toSet()
        ..add(playbackMediaRequestKey(extra));
      final different = _row(
        80,
        url: rows.last.url,
        requiresCheck: true,
        mirror: true,
        headers: const {'X-Variant': '2'},
      );
      final session = h.session;
      void sync({bool ready = true, bool buffering = false}) => session.sync(
        [...rows, extra, different],
        scanning: true,
        ready: ready,
        buffering: buffering,
        panelChecks: released,
      );
      session.setNetwork(key: 'wifi', unmetered: true, constrained: false);
      sync();
      await _settle();
      expect(h.calls, isEmpty, reason: 'The panel is closed');
      session.setPanelOpen(true);
      sync(ready: false);
      await _settle();
      expect(h.calls, isEmpty, reason: 'Playback still owns startup');
      sync(buffering: true);
      await _settle();
      expect(h.calls, isEmpty);
      session.setNetwork(key: 'metered', unmetered: false, constrained: false);
      sync();
      await _settle();
      expect(h.calls, isEmpty);
      session.setNetwork(key: 'wifi', unmetered: true, constrained: false);
      sync();
      await _settle();
      expect(h.calls, hasLength(12));
      sync();
      await h.drain();
      expect(
        h.calls.map((job) => job.row.id),
        unorderedEquals(rows.skip(12).map((l) => l.id)),
      );
      expect(h.peak, 12);
      expect(h.hostPeak, lessThanOrEqualTo(2));
      sync();
      await _settle();
      expect(
        h.calls,
        hasLength(26),
        reason: 'A later discovery snapshot must not repeat work',
      );
    },
  );

  for (final count in [64, 100]) {
    test(
      '$count routes share budget across startup, panel and background',
      () async {
        final rows = List.generate(count, (n) => _row(n));
        final session = h.session;
        h.sync(rows, ready: false);
        await _settle();
        expect(h.calls, isEmpty);
        // Don't hash and publish the whole inventory before the first frame.
        // A visible row can still describe its status without a probe queue.
        expect(session.total, 0);
        expect(session.statusOf(rows.first), '未测');
        h.sync(rows);
        await _settle();
        expect(h.calls, hasLength(4));
        expect(session.running, 4);
        expect(session.statusOf(rows.first), '测速中');
        expect(session.statusOf(rows.last), '排队中');
        session.setPanelOpen(true);
        await _settle();
        expect(h.calls, hasLength(8));
        session.setNetwork(key: 'first', unmetered: true, constrained: false);
        await _settle();
        expect(session.budget.limit, 12);
        expect(session.running, 12);
        session.setPanelOpen(false);
        expect(session.budget.limit, 4);
        await h.drain();
        expect(h.calls, hasLength(count));
        expect(h.hostPeak, lessThanOrEqualTo(2));
        expect(h.peak, 12);
        expect(session.completed, count);
        expect(session.pending, 0);
        expect(h.results, hasLength(count));
        for (var i = 0; i < 3; i++) {
          h.now = h.now.add(const Duration(minutes: 1));
          session.setPanelOpen(true);
          h.sync(rows);
          session.setPanelOpen(false);
        }
        await _settle();
        expect(h.calls, hasLength(count));
        session.retest(rows[7]);
        await _settle();
        expect(h.calls.last.row.id, 'route-7');
        expect(h.calls.last.token.refreshAnimeMeasurement, isTrue);
        await h.drain();
        expect(h.calls, hasLength(count + 1));
        h.now = h.now.add(const Duration(minutes: 2));
        session.setPanelOpen(true);
        await h.drain();
        expect(h.calls, hasLength(count * 2));
      },
    );
  }

  test('metered, buffering, cancellation and late completions', () async {
    final rows = List.generate(12, (n) => _row(n));
    final s = h.session;
    s.setNetwork(key: 1, unmetered: false, constrained: true);
    s.setPanelOpen(true);
    h.sync(rows);
    await _settle();
    expect(h.calls, hasLength(2));
    h.sync(rows, buffering: true);
    expect(h.calls.every((f) => f.token.isCancelled), isTrue);
    await h.drain();
    expect(h.calls, hasLength(2));
    expect(h.results, isEmpty);
    h.sync(rows);
    await _settle();
    h.calls.last.finish();
    await _settle();
    expect(h.results, hasLength(1));
    s.stop();
    expect(s.stopped, isTrue);
    expect(s.statusOf(h.results.single), isNull);
    expect(s.statusOf(rows.last), '未测');
    await h.drain();
    expect(h.results, hasLength(1));
    s.resume();
    await h.drain();
    expect(h.results, hasLength(rows.length));
    expect(h.peak, 2);
  });

  test('same-host fanout, URL aliases and request policy', () async {
    const url = 'https://shared.example/first.mp4?v=one';
    final rows = [
      _row(1, url: url),
      _row(2, url: url),
      _row(3, url: url, public: false),
      _row(4, url: url, headers: const {'Accept': 'a'}),
      _row(5, url: url, headers: const {'accept': 'a'}),
      _row(6, url: url, headers: const {'accept': 'b'}),
      _row(7, url: '${url}2'),
      _row(8),
    ];
    h.sync(rows);
    await _settle();
    expect(h.calls, hasLength(3));
    expect(h.calls.map((f) => f.row.id), contains('route-8'));
    await h.drain();
    expect(h.calls, hasLength(6));
    expect(h.hostPeak, 2);
    expect(h.session.measurementOf(rows[1])?.latency?.inMilliseconds, 110);
    expect(h.session.total, 6);
  });

  test(
    'network and expiry invalidate results, including old client timings',
    () async {
      final rows = [
        _row(1, expires: h.now.add(const Duration(seconds: 30))),
        _row(2),
        _measured(_row(3)),
      ];
      final s = h.session;
      s.setNetwork(key: 1, unmetered: true, constrained: false);
      h.sync(rows);
      await _settle();
      expect(h.calls, hasLength(2));
      h.calls.first.finish();
      await _settle();
      h.now = h.now.add(const Duration(seconds: 31));
      s.setPanelOpen(true);
      expect(s.canRetest(rows.first), isFalse);
      expect(s.measurementOf(rows.first), isNull);
      s.setNetwork(key: 2, unmetered: false, constrained: true);
      expect(h.calls[1].token.isCancelled, isTrue);
      h.sync(rows);
      await h.drain();
      expect(
        h.results.map((e) => e.id),
        unorderedEquals(['route-1', 'route-2', 'route-3']),
      );
      expect(h.calls, hasLength(4));
      expect(s.completed, 2);
    },
  );

  test(
    'pending verification belongs to discovery while inventory is open',
    () async {
      final first = _row(1, requiresCheck: true);
      final second = _row(2, requiresCheck: true);
      h.sync([first, second], scanning: true);
      await _settle();
      expect(h.calls, isEmpty);
      h.sync([_measured(first), second]);
      await h.drain();
      expect(h.calls.map((f) => f.row.id), ['route-2']);
      expect(h.session.completed, 2);
    },
  );

  test('never probe inactive/private/external/live or failed routes', () async {
    final invalid = [
      _row(1, episode: 43),
      _row(2, live: true),
      _row(3, provider: 'offline'),
      _row(4, url: 'file:///local.mp4'),
      _row(5, status: PlaybackDiscoveryStatus.retired),
      _row(6, status: PlaybackDiscoveryStatus.sourceDisabled),
      _row(7, status: PlaybackDiscoveryStatus.routeUnavailable),
      _row(8, status: PlaybackDiscoveryStatus.clientResolverRequired),
      _row(
        9,
        requiresCheck: true,
      ).withEvidence(sourceErrorCategory: 'probe_timeout'),
      _row(10, provider: 'network'),
      _row(11).withEvidence(outcome: ClientProbeOutcome.rejected),
    ];
    h.sync(invalid);
    await _settle();
    expect(h.session.total, 0);
    expect(h.calls, isEmpty);
    expect(invalid.any(h.session.canRetest), isFalse);
    expect(invalid.map(h.session.statusOf), everyElement(isNull));
    expect(
      h.session.statusOf(
        _row(
          20,
          expires: h.now,
          status: PlaybackDiscoveryStatus.sourceDisabled,
        ),
      ),
      isNull,
    );
  });

  test(
    'idle expiration hides old timings and reports an expired request once',
    () async {
      final until = h.now.add(const Duration(seconds: 20));
      final first = _measured(_row(1, expires: until));
      final second = _row(2, expires: until);
      h.sync([first]);
      await h.drain();
      h.now = until;
      h.session.setPanelOpen(true);
      h.sync([first]);
      await _settle();
      expect(h.session.measurementOf(first), isNull);
      expect(h.session.statusOf(first), '已过期');
      expect(h.session.canRetest(first), isFalse);
      expect(h.rejected.single.id, first.id);
      expect(h.rejected.single.sourceErrorCategory, 'expired');
      final renewed = second.withEvidence(
        expiresAt: until.add(const Duration(seconds: 30)),
      );
      h.sync([renewed]);
      await h.drain();
      h.now = renewed.expiresAt!;
      h.sync([renewed]);
      h.sync([renewed]);
      await _settle();
      expect(h.rejected, hasLength(2));
      expect(h.rejected.last.id, renewed.id);
      expect(h.session.statusOf(renewed), '已过期');
    },
  );

  test('reject wrong episode and drop failures without a retry loop', () async {
    final rows = [_row(1), _row(2), _row(3)];
    h.sync(rows);
    await _settle();
    h.calls[0].finish(_measured(_row(1, episode: 99)));
    h.calls[1].result.completeError(TimeoutException('probe'));
    h.calls[2].finish(_measured(_row(9)));
    await _settle();
    h.sync(rows);
    expect(h.results, isEmpty);
    expect(h.session.statusOf(rows[1]), '检测失败');
    expect(h.session.measurementOf(rows[1]), isNull);
    expect(h.calls, hasLength(3));
    h.session.retest(rows[1]);
    await h.drain();
    expect(h.results.single.id, 'route-2');
    expect(h.session.completed, 3);
  });

  test('stopping a sweep still allows a single explicit check', () async {
    final rows = List.generate(6, (i) => _row(i));
    h.session.stop();
    h.sync(rows);
    h.session.retest(rows[3]);
    await h.drain();
    expect(h.session.stopped, isTrue);
    expect(h.calls.map((f) => f.row.id), ['route-3']);
    expect(h.session.pending, 5);
    h.session.resume();
    await h.drain();
    expect(h.calls, hasLength(6));
    h.session.retestAll();
    h.session.retestAll();
    await h.drain();
    expect(h.calls, hasLength(12));
    expect(
      h.calls.skip(6).every((f) => f.token.refreshAnimeMeasurement),
      isTrue,
    );
  });

  test(
    'constrained background is bounded even with a large inventory',
    () async {
      final rows = List.generate(100, (i) => _row(i));
      final s = h.session;
      s.setNetwork(key: 1, unmetered: false, constrained: true);
      h.sync(rows);
      await h.drain();
      h.sync(rows);
      await h.drain();
      expect(h.calls, hasLength(2));
      expect(s.pending, 98);
      s.setPanelOpen(true);
      await _settle();
      expect(h.calls, hasLength(4));
      s.setPanelOpen(false);
      await h.drain();
      expect(h.calls, hasLength(4));
      expect(h.peak, 2);
      expect(s.pending, 96);
      s.setPanelOpen(true);
      await h.drain();
      expect(s.pending, 0);
    },
  );

  test(
    'one master URL isolates rendition and bitrate, even on new snapshots',
    () async {
      final first = _row(1).withEvidence(
        format: 'HLS',
        adaptive: true,
        bitrate: 2000000,
        videoHeight: 1080,
      );
      final high = first.withEvidence(
        quality: '4K',
        videoHeight: 2160,
        bitrate: 7000000,
      );
      final other = first.withEvidence(bitrate: 3000000);
      h.sync([first, high]);
      await _settle();
      expect(h.calls, hasLength(2));
      h.calls.first.finish(_measured(first, 40));
      h.calls.last.finish(_measured(high, 200));
      await _settle();
      expect(h.session.measurementOf(first)?.latency?.inMilliseconds, 40);
      expect(h.session.measurementOf(high)?.latency?.inMilliseconds, 200);
      expect(h.session.measurementOf(other), isNull);
      h.sync([other]);
      await h.drain();
      expect(h.calls, hasLength(3));
    },
  );

  test(
    'a completed track selection can be published and synced inline',
    () async {
      final row = _row(1).withEvidence(format: 'HLS');
      h.published = (checked) => h.sync([checked]);
      h.sync([row]);
      await _settle();
      h.calls.single.finish(
        _measured(row).withEvidence(
          replaceRendition: true,
          sizeBytes: 83000000,
          bitrate: 2000000,
          videoHeight: 1080,
          adaptive: true,
        ),
      );
      await _settle();
      expect(h.calls, hasLength(1));
      expect(h.session.completed, 1);
      expect(h.session.measurementOf(h.results.single)?.sizeBytes, 83000000);
      h.now = h.now.add(const Duration(minutes: 5));
      h.sync(h.results);
      await h.drain();
      expect(h.calls, hasLength(2));
    },
  );

  test(
    'a terminal rejection is reported once without retiring an alias on timeout',
    () async {
      final rows = [_row(1), _row(2), _row(3)];
      h.sync(rows);
      await _settle();
      h.calls[0].finish(
        rows[0].withEvidence(
          outcome: ClientProbeOutcome.rejected,
          sourceErrorCategory: 'invalid_media',
        ),
      );
      h.calls[1].finish(
        rows[1].withEvidence(
          outcome: ClientProbeOutcome.retryable,
          sourceErrorCategory: 'probe_timeout',
        ),
      );
      h.calls[2].finish(
        _row(9).withEvidence(outcome: ClientProbeOutcome.rejected),
      );
      await _settle();
      expect(h.rejected.single.id, 'route-1');
      expect(h.session.canRetest(rows.first), isFalse);
      expect(h.session.canRetest(rows[1]), isTrue);
      h.sync(rows);
      h.session.retestAll();
      await h.drain();
      expect(h.calls.where((f) => f.row.id == 'route-1'), hasLength(1));
      expect(h.rejected, hasLength(1));
    },
  );

  test('withdrawn or changed request cannot publish late data', () async {
    final first = _row(1);
    final second = _row(2);
    h.sync([first, second]);
    await _settle();
    final updated = _row(1, url: 'https://changed.example/one.mp4');
    h.sync([updated]);
    expect(h.calls.take(2).every((f) => f.token.isCancelled), isTrue);
    await h.drain();
    expect(h.results.single.url, updated.url);
    expect(h.session.measurementOf(first), isNull);
  });

  test('same network can change its budget without rechecking', () async {
    final ready = _measured(_row(3));
    final rows = [_row(1), _row(2), ready];
    final s = h.session;
    s.setNetwork(key: 1, unmetered: true, constrained: false);
    s.setPanelOpen(true);
    h.sync(rows);
    await h.drain();
    s.setNetwork(key: 1, unmetered: false, constrained: true);
    expect(s.budget.limit, 2);
    h.sync(rows);
    await h.drain();
    expect(h.calls, hasLength(2));
    expect(s.completed, 3);
    h.sync([]);
    h.sync([ready]);
    await h.drain();
    expect(h.calls.last.row.id, ready.id);
    expect(h.calls.last.token.refreshAnimeMeasurement, isTrue);
  });

  test(
    'first real network identity can replace the unknown placeholder',
    () async {
      final s = h.session;
      s.setNetwork(key: 'unknown', unmetered: false, constrained: true);
      final epoch = s.budget.generation;
      final rows = [_row(1), _row(2)];
      h.sync(rows);
      await _settle();
      h.calls.first.finish();
      await _settle();
      s.setNetwork(key: 1, unmetered: true, constrained: false, initial: true);
      expect(s.budget.generation, epoch);
      expect(h.calls.last.token.isCancelled, isFalse);
      await h.drain();
      expect(h.calls, hasLength(2));
      s.setNetwork(key: 2, unmetered: true, constrained: false);
      await h.drain();
      expect(h.calls, hasLength(4));
      expect(s.budget.generation, isNot(epoch));
    },
  );

  test(
    'only one extra panel check for a variable HLS track that needs a third sample',
    () async {
      final rows = List.generate(8, (i) => _row(i).withEvidence(format: 'HLS'));
      h.needsThirdSample.add(rows.first.id);
      PlaybackLine noEstimate(PlaybackLine line) => line.withEvidence(
        outcome: ClientProbeOutcome.passed,
        latency: const Duration(milliseconds: 20),
      );
      h.sync(rows);
      await _settle();
      for (final call in h.calls) {
        call.finish(noEstimate(call.row));
      }
      await h.drain();
      final s = h.session;
      expect(s.completed, 8);
      s.setNetwork(key: 1, unmetered: false, constrained: true);
      s.setPanelOpen(true);
      await _settle();
      expect(h.calls, hasLength(8));
      s.setNetwork(key: 1, unmetered: true, constrained: false);
      await _settle();
      expect(h.calls, hasLength(9));
      expect(s.pending, 1);
      expect(h.calls.last.row.id, rows.first.id);
      expect(h.calls.last.token.refreshAnimeMeasurement, isTrue);
      expect(h.calls.last.token.allowExtraAnimeSample, isTrue);
      h.calls.last.finish(noEstimate(h.calls.last.row));
      await _settle();
      for (var i = 0; i < 3; i++) {
        s.setPanelOpen(false);
        s.setPanelOpen(true);
        h.sync(rows);
      }
      await h.drain();
      expect(h.calls, hasLength(9));
      expect(s.completed, 8);
    },
  );

  test(
    'opening the panel during background estimation cannot miss the extra sample',
    () async {
      final row = _row(1).withEvidence(format: 'HLS');
      h.needsThirdSample.add(row.id);
      h.sync([row]);
      await _settle();
      h.session.setPanelOpen(true);
      h.calls.single.finish(
        row.withEvidence(outcome: ClientProbeOutcome.passed),
      );
      await h.drain();
      expect(h.calls, hasLength(2));
      expect(h.session.measurementOf(row)?.sizeBytes, 65000000);
    },
  );

  test('same bitrate and height do not merge different frame widths', () async {
    final first = _row(1).withEvidence(
      format: 'HLS',
      adaptive: true,
      bitrate: 1000000,
      videoWidth: 1440,
      videoHeight: 1080,
    );
    final wide = first.withEvidence(videoWidth: 1920);
    h.sync([first]);
    await h.drain();
    expect(h.session.measurementOf(wide), isNull);
    h.sync([first, wide]);
    await h.drain();
    expect(h.calls, hasLength(2));
    expect(h.session.measurementOf(wide)?.videoWidth, 1920);
  });

  test(
    'in-flight and queued expirations retire once without probing stale URLs',
    () async {
      final until = h.now.add(const Duration(seconds: 15));
      final rows = List.generate(6, (i) => _row(i, expires: until));
      h.sync(rows);
      await _settle();
      expect(h.calls, hasLength(4));
      h.now = until;
      await h.drain();
      expect(h.calls, hasLength(4));
      expect(h.results, isEmpty);
      expect(h.rejected, hasLength(6));
      expect(
        h.rejected.every(
          (r) => r.url == null && r.sourceErrorCategory == 'expired',
        ),
        isTrue,
      );
      h.sync(rows);
      expect(h.session.total, 0);
      expect(h.rejected, hasLength(6));
    },
  );

  test(
    'leaving the player cancels queued and active checks and ignores late results',
    () async {
      final old = _Harness();
      old.sync(List.generate(20, (i) => _row(i)));
      await _settle();
      expect(old.calls, hasLength(4));
      old.session.dispose();
      expect(old.calls.every((f) => f.token.isCancelled), isTrue);
      await old.drain();
      expect(old.calls, hasLength(4));
      expect(old.results, isEmpty);
      expect(old.rejected, isEmpty);
    },
  );

  test('changed mutable headers cannot receive an old response', () async {
    final headers = {'Accept': 'first'};
    final row = _row(1, headers: headers);
    h.sync([row]);
    await _settle();
    headers['Accept'] = 'second';
    expect(h.calls.single.row.headers['Accept'], 'first');
    h.calls.single.finish();
    await _settle();
    expect(h.results, isEmpty);
    h.sync([row]);
    await h.drain();
    expect(h.results.single.headers['Accept'], 'second');
  });

  test(
    'publishing measured dimensions cannot split a duplicate alias into a new job',
    () async {
      final first = _row(1).withEvidence(format: 'HLS');
      final alias = _row(2, url: first.url).withEvidence(format: 'HLS');
      h.sync([first, alias]);
      await _settle();
      final measured = _measured(first).withEvidence(
        videoHeight: 1080,
        videoWidth: 1920,
        bitrate: 2100000,
        adaptive: true,
      );
      h.calls.single.finish(measured);
      await _settle();
      h.sync([measured, alias]);
      h.sync([measured, alias]);
      await h.drain();
      expect(h.calls, hasLength(1));
      expect(h.session.completed, 1);
      expect(h.session.measurementOf(alias)?.videoWidth, 1920);
      expect(h.session.measurementOf(measured)?.videoWidth, 1920);
      h.session.retest(alias);
      await h.drain();
      expect(h.calls, hasLength(2));
      expect(h.session.statusOf(alias), isNull);
      expect(h.session.statusOf(measured), isNull);
      final changed = measured.withEvidence(bitrate: 2400000);
      h.sync([measured, alias, changed]);
      await h.drain();
      expect(h.calls, hasLength(3));
      expect(h.session.measurementOf(changed)?.bitrate, 2400000);
    },
  );
}
