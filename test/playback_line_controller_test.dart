import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a late reserve check cannot displace newer evidence', () {
    final c = PlaybackLineController(catalogMovie: true);
    addTearDown(c.dispose);
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    PlaybackLine row({String? url, double seconds = 5185}) => _line(
      'spare',
      'test',
      url: url,
      vodSeconds: seconds,
    ).withEvidence(catalogRuntime: '01:26:00');
    final original = row();
    bool accepts(PlaybackLine current) => c.acceptsReserveCheck(
      original,
      current,
      duration: const Duration(seconds: 5185),
    );
    expect(accepts(row()), isTrue);
    expect(accepts(row(seconds: 5186)), isTrue);
    expect(accepts(row(seconds: 3850)), isFalse);
    expect(accepts(row(seconds: 4900)), isFalse);
    expect(accepts(row(url: 'https://example.invalid/other.m3u8')), isFalse);
    expect(
      accepts(row().withEvidence(outcome: ClientProbeOutcome.passed)),
      isFalse,
    );
    expect(
      accepts(
        row().withEvidence(captionEvidence: RouteAdRisk.recurringOverlay),
      ),
      isFalse,
    );
    expect(accepts(row().withEvidence(expiresAt: DateTime.utc(2000))), isFalse);
    expect(accepts(row().withEvidence(isLive: true)), isFalse);
    final checked = row().withEvidence(outcome: ClientProbeOutcome.passed);
    bool acceptsCopy(PlaybackLine changed) => c.acceptsReserveCheck(
      checked,
      changed,
      duration: const Duration(seconds: 5185),
    );
    expect(acceptsCopy(checked), isTrue);
    expect(acceptsCopy(checked.withEvidence(videoWidth: 1280)), isTrue);
    expect(
      acceptsCopy(row().withEvidence(outcome: ClientProbeOutcome.passed)),
      isFalse,
    );
    c.reportAd(original);
    expect(accepts(row()), isFalse);
  });

  test('a feature-length mirror cannot replace a measured episode', () {
    final wrong = _line(
      'feature',
      '源A-3',
      vodSeconds: 6739,
    ).withEvidence(catalogRuntime: '00:20:26');
    final good = _line(
      'series',
      '源A',
      vodSeconds: 1227,
    ).withEvidence(catalogRuntime: '00:20:26');
    final checked = wrong.withEvidence(outcome: ClientProbeOutcome.passed);
    for (final series in [false, true]) {
      final c = PlaybackLineController(allowBurnedInFallback: series)
        ..preferredProviderId = wrong.providerId;
      addTearDown(c.dispose);
      final start = c.expandedStartup([wrong, good], episodeId: 1);
      expect(start.line, same(good));
      expect(start.hold, isFalse);
      expect(c.preferredPlayableLine([wrong]), isNull);
      expect(c.nextPlayableLine(currentLine: good, lines: [checked]), isNull);
      expect(c.canInterruptFor(checked), isFalse);
      expect(c.preparedRoutes([checked, good], 1, recentlyDecoded: checked), [
        good,
      ]);
      expect(c.canRememberDecoded(checked), isFalse);
      expect(c.manualOnly(checked), isTrue);
      expect(checked.available, isTrue);
      expect(c.hasFailed(checked), isFalse);
      expect(LocalRouteRanker.instance.hasAdRisk(checked), isFalse);
      final pending = _line(
        'pending',
        '源A-5',
        serverVerified: false,
      ).withEvidence(catalogRuntime: '00:20:26');
      expect(playbackLineCanStartImmediately(pending), isFalse);
      expect(c.manualOnly(pending), isFalse);
      expect(
        c.rememberDecodedConflict(pending, const Duration(seconds: 6739)),
        isTrue,
      );
      expect(c.manualOnly(pending), isTrue);
      expect(c.canRememberDecoded(pending), isFalse);
    }
  });

  test(
    'episode guard leaves alternate edits, placeholders and private media alone',
    () {
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      final long = _line(
        'long',
        'test',
        vodSeconds: 6739,
      ).withEvidence(catalogRuntime: '00:20:26');
      for (final line in [
        long.withEvidence(vodSeconds: 1605),
        long.withEvidence(vodSeconds: 3025),
        long.withEvidence(catalogRuntime: '00:45:00', vodSeconds: 5400),
        long.withEvidence(catalogRuntime: '24:00'),
        long.withEvidence(catalogRuntime: '00:09:59'),
        long.withEvidence(vodSeconds: double.infinity),
        long.withEvidence(isLive: true),
        _line(
          'local',
          'local',
          url: 'file:///sample.mp4',
          vodSeconds: 6739,
        ).withEvidence(catalogRuntime: '00:20:26'),
      ]) {
        expect(c.manualOnly(line), isFalse);
      }
      final offline = PlaybackLineController(onlineCatalog: false);
      addTearDown(offline.dispose);
      expect(offline.manualOnly(long), isFalse);
      expect(c.manualOnly(long.withEvidence(vodSeconds: 3026)), isTrue);
      expect(
        c.manualOnly(long.withEvidence(catalogRuntime: '00:45:00')),
        isTrue,
      );
    },
  );

  group('feature film editions', () {
    final short = _line(
      'wrong',
      'remembered',
      clientVerified: true,
      latencyMs: 1,
      vodSeconds: 6698.162,
    ).withEvidence(catalogRuntime: '02:12:00');
    final full = _line(
      'feature',
      'next',
      clientVerified: true,
      latencyMs: 800,
      vodSeconds: 7921.709,
    ).withEvidence(catalogRuntime: '02:12:00');

    test(
      'a remembered provider cannot autoplay a 111 min film in a 132 min slot',
      () {
        final control = PlaybackLineController(catalogMovie: true)
          ..preferredProviderId = short.providerId;
        addTearDown(control.dispose);
        expect(control.preferredPlayableLine([short, full]), same(full));
        expect(control.preferredPlayableLine([short]), isNull);
        expect(
          control.nextPlayableLine(currentLine: full, lines: [short]),
          isNull,
        );
        expect(control.canInterruptFor(short), isFalse);
        expect(short.available, isTrue);
        expect(control.hasFailed(short), isFalse);
        expect(LocalRouteRanker.instance.hasAdRisk(short), isFalse);
      },
    );

    test(
      'large differences in either direction stay available by hand only',
      () {
        final control = PlaybackLineController(catalogMovie: true);
        addTearDown(control.dispose);
        expect(
          control.preferredPlayableLine([
            short.withEvidence(vodSeconds: 9510),
            short.withEvidence(vodSeconds: 5800),
          ]),
          isNull,
        );
        final long = full.withEvidence(catalogRuntime: '03:31:00');
        expect(control.preferredPlayableLine([long]), isNull);
      },
    );

    test(
      'leave valid alternate cuts, TV and inconclusive measurements alone',
      () {
        final tv = PlaybackLineController(allowBurnedInFallback: true);
        final control = PlaybackLineController(catalogMovie: true);
        addTearDown(tv.dispose);
        addTearDown(control.dispose);
        expect(tv.preferredPlayableLine([short]), same(short));
        for (final line in [
          short.withEvidence(catalogRuntime: '01:50:00', vodSeconds: 6423.921),
          short.withEvidence(catalogRuntime: '00:50:00'),
          short.withEvidence(catalogRuntime: '132'),
          short.withEvidence(catalogRuntime: '24:00'),
          short.withEvidence(catalogRuntime: '12:00:00'),
          short.withEvidence(isLive: true),
          short.withEvidence(vodSeconds: double.nan),
          short.withEvidence(vodSeconds: 0),
          short.withEvidence(vodSeconds: double.infinity),
          short.withEvidence(vodSeconds: 7080),
          _line('unprobed', 'a').withEvidence(catalogRuntime: '02:12:00'),
          _line(
            'local',
            'a',
            url: 'file:///film.mp4',
            vodSeconds: 6650,
          ).withEvidence(catalogRuntime: '02:12:00'),
        ]) {
          expect(control.preferredPlayableLine([line]), same(line));
        }
      },
    );
  });

  test(
    'a server refresh cannot turn a fast device spare into a slow device',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      PlaybackLine route(int ms, {bool checked = false}) => PlaybackLine(
        id: 'same',
        episodeId: 24,
        providerId: '源D-2',
        providerName: '源D-2',
        animeMirror: true,
        title: '第24集',
        quality: '1080p',
        format: 'mp4',
        url: 'https://a.byteimg.com/24.mp4',
        sizeBytes: 384 * 1024 * 1024,
        available: true,
        latency: Duration(milliseconds: ms),
        serverVerified: true,
        clientVerified: checked,
      );
      var spare = route(113, checked: true);
      for (final ms in [3450, 4234, 4347]) {
        spare = mergePlaybackLineSnapshot(
          currentLines: [spare],
          snapshotLines: [route(ms)],
          authoritative: ms == 4347,
        ).single;
        expect(spare.latency, const Duration(milliseconds: 113));
        expect(controller.canInterruptFor(spare), isTrue);
      }
      final measured = mergePlaybackLineSnapshot(
        currentLines: [spare],
        snapshotLines: [route(2700, checked: true)],
      ).single;
      expect(measured.latency, const Duration(milliseconds: 2700));
      expect(controller.canInterruptFor(measured), isFalse);
    },
  );

  test(
    'a silent startup keeps a usable device spare as new server rows arrive',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line(
        'silent',
        'crawler.anich',
        sourceName: '源A-4',
        url: 'https://a.byteimg.com/silent.mp4',
        vodSeconds: 1120,
      );
      final spare = _line(
        'spare',
        'crawler.anich',
        sourceName: '源D-2',
        url: 'https://b.byteimg.com/ready.mp4',
        clientVerified: true,
      );
      final newer = _line(
        'listed',
        'crawler.anich',
        sourceName: '源A-2',
        url: 'https://a.byteimg.com/play.m3u8',
        vodSeconds: 1120,
      );
      PlaybackLine? next(Duration d) => controller.nextPlayableLine(
        currentLine: current,
        currentDuration: d,
        starting: d == Duration.zero,
        lines: [current, newer, spare],
      );
      expect(next(Duration.zero), same(spare));
      expect(next(const Duration(seconds: 1120)), same(newer));
      controller.markFailure(spare, definitive: true);
      expect(next(Duration.zero), same(newer));
    },
  );

  test('recovery prefers a matching edit without losing the last backup', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final current = _line('playing', 'a', vodSeconds: 3634);
    final alternate = _line('shorter', 'b', vodSeconds: 3352);
    final similar = _line('similar', 'c', vodSeconds: 3627);
    final unknown = _line('unknown', 'd');
    PlaybackLine? next(List<PlaybackLine> lines) =>
        controller.nextPlayableLine(currentLine: current, lines: lines);
    expect(next([alternate, unknown, similar]), same(similar));
    expect(next([alternate, unknown]), same(unknown));
    expect(next([alternate]), same(alternate));
    expect(next([similar, alternate]), same(similar));
  });

  test(
    'a recent fallback cannot hide a verified warmup for the same episode',
    () {
      final controller = PlaybackLineController(catalogMovie: true);
      addTearDown(controller.dispose);
      final recent = _line('ordinary', 'saved', clientVerified: true);
      PlaybackLine mirror({
        int episode = 1,
        double duration = 6600,
        String provider = '源C-1',
        String? address,
      }) => PlaybackLine(
        id: 'ready-$episode-$duration',
        episodeId: episode,
        providerId: provider,
        providerName: provider,
        animeMirror: true,
        title: '正片',
        quality: '1080p',
        format: 'mp4',
        url: address ?? 'https://a.byteimg.com/$episode-$duration.mp4',
        available: true,
        catalogRuntime: '01:50:00',
        vodSeconds: duration,
        clientVerified: true,
      );
      final primary = mirror();
      final rows = [
        recent,
        mirror(episode: 2),
        mirror(duration: 1200),
        primary,
        primary,
      ];
      expect(controller.preparedRoutes(rows, 1), [primary, recent]);
      final ranker = LocalRouteRanker.instance;
      addTearDown(ranker.resetForTesting);
      List<PlaybackLine> returning(PlaybackLine decoded) =>
          controller.preparedRoutes(rows, 1, recentlyDecoded: decoded);
      ranker.recordInterruption(mirror(episode: 2));
      expect(controller.preparedRoutes(rows, 1), [recent]);
      expect(returning(primary), [primary, recent]);
      expect(returning(mirror()), [recent]);
      expect(
        ranker.canReplayDecodedMirror(mirror(address: 'https:relative.mp4')),
        isFalse,
      );

      ranker.recordInterruption(mirror(provider: '源B-1'));
      expect(returning(primary), [recent]);
      ranker.resetForTesting();
      ranker.recordInterruption(primary);
      ranker.recordInterruption(mirror(episode: 2));
      expect(returning(primary), [recent]);
    },
  );

  for (final kind in ['clip', 'large', 'slow']) {
    test(
      'preparing a reserve keeps a usable animation source first ($kind)',
      () {
        final controller = PlaybackLineController(catalogMovie: true);
        addTearDown(controller.dispose);
        final other = _line('ordinary', 'saved', clientVerified: true);
        final primary = PlaybackLine(
          id: 'warm',
          episodeId: 1,
          providerId: '源B-3',
          providerName: '源B-3',
          animeMirror: true,
          title: '正片',
          quality: '1080p',
          format: kind == 'large' ? 'hls' : 'mp4',
          startupProfile: kind == 'large'
              ? PlaybackStartupProfile.hlsLargeOpening
              : PlaybackStartupProfile.mp4TailMoov,
          url: 'https://a.byteimg.com/24.${kind == 'large' ? 'm3u8' : 'mp4'}',
          available: true,
          sizeBytes: 512 * 1024 * 1024,
          latency: const Duration(milliseconds: 1900),
          catalogRuntime: '01:50:00',
          vodSeconds: kind == 'clip' ? 1200 : 6600,
          clientVerified: true,
        );
        final ranker = LocalRouteRanker.instance;
        expect(ranker.needsStartupReserve(primary), isTrue);
        controller.rememberDecodedLine(other);
        final lines = [other, primary];
        if (kind == 'clip') {
          expect(controller.preferredPlayableLine(lines), same(other));
          return;
        }
        expect(controller.preferredPlayableLine(lines), same(primary));
        expect(rankPlaybackLinesForStartup(lines).first, same(primary));
        expect(controller.canInterruptFor(primary), isFalse);
        expect(
          controller.nextPlayableLine(currentLine: null, lines: lines),
          same(primary),
        );
        controller.markFailure(primary, definitive: true);
        expect(controller.preferredPlayableLine(lines), same(other));
      },
    );
  }

  test(
    'a previously decoded fallback cannot displace the next available animation source',
    () {
      final ctrl = PlaybackLineController(catalogMovie: true);
      addTearDown(ctrl.dispose);
      final other = _line('ordinary', 'saved');
      const primary = PlaybackLine(
        id: 'verified',
        episodeId: 24,
        providerId: '源B-3',
        providerName: '源B-3',
        animeMirror: true,
        title: '正片',
        quality: '1080p',
        format: 'mp4',
        url: 'https://a.byteimg.com/24.mp4',
        available: true,
        clientVerified: true,
      );
      ctrl.rememberDecodedLine(other);
      expect(ctrl.preferredPlayableLine([other, primary]), same(primary));
      ctrl.markFailure(primary, definitive: true);
      expect(ctrl.preferredPlayableLine([other, primary]), same(other));
    },
  );

  test('a new episode keeps the decoded mirror only while it is safe', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    const provider = 'crawler.anich';
    final other = _line('a', provider, sourceName: 'jk-18');
    final sameTag = _line('b', provider, sourceName: 'hb-10');
    controller.rememberDecodedLine(_line('old', provider, sourceName: 'hb-10'));
    controller.clearFailures();
    expect(controller.preferredPlayableLine([other, sameTag]), same(sameTag));
    final risk = _line('c', provider, sourceName: 'hb-10', captionAdRisk: true);
    expect(controller.preferredPlayableLine([other, risk]), same(other));
    controller.preferredProviderId = null;
    controller.preferredProviderId = provider;
    expect(controller.preferredPlayableLine([other, sameTag]), same(other));
  });

  test('a healthy preference cannot be shadowed by dead or URL-less rows', () {
    final controller = PlaybackLineController()..preferredProviderId = 'source';
    addTearDown(controller.dispose);
    final dead = _line('dead', 'source', available: false);
    final pending = _line('pending', 'source', url: ' ');
    final ready = _line('ready', 'source', latencyMs: 900);
    final fast = _line('fast', 'other', latencyMs: 10);
    for (final preferred in [ready, fast]) {
      expect(
        controller.preferredPlayableLine([dead, pending, preferred]),
        same(preferred),
      );
    }
    expect(controller.preferredPlayableLine([dead, pending]), isNull);
    expect(
      controller.preferredPlayableLine([fast, dead, pending, ready]),
      same(ready),
    );
    controller.markFailure(ready, definitive: true);
    expect(controller.preferredPlayableLine([ready, fast]), same(fast));
  });

  test(
    'equal automatic priorities retain source order for startup and failover',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final a = _line('a', 'one');
      final b = _line('b', 'two');
      for (final order in [
        [a, b],
        [b, a],
      ]) {
        expect(controller.preferredPlayableLine(order), same(order.first));
        expect(
          controller.nextPlayableLine(currentLine: null, lines: order),
          same(order.first),
        );
      }
    },
  );

  test(
    'a preferred mirror still compares all its healthy request variants',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      const provider = 'crawler.anich';
      PlaybackLine variant(
        String name, {
        String source = '源A',
        String host = 'media.xhscdn.com',
        int height = 1080,
        int latency = 80,
        bool ad = false,
      }) => _line(
        'same-slot',
        provider,
        url: 'https://$host/video',
        sourceName: source,
        headers: {'Origin': 'https://$name.example'},
        videoHeight: height,
        latencyMs: latency,
        captionAdRisk: ad,
        clientVerified: true,
      );
      final foreign = variant('foreign', host: 'media.vzcdn.net', latency: 8);
      final poor = variant('poor', height: 480);
      final slow = variant('slow', latency: 800);
      final unsafe = variant('ad', height: 2160, latency: 3, ad: true);
      final other = variant('other', source: '源B', latency: 7);
      final healthy = variant('fresh');
      final failed = variant('failed', latency: 1);
      controller.rememberDecodedLine(variant('old'));
      controller.markFailure(failed, definitive: true);
      final pool = [other, unsafe, failed, foreign, slow, poor, healthy];
      for (final rows in [pool, pool.reversed.toList()]) {
        expect(controller.preferredPlayableLine(rows), same(healthy));
      }
      expect(controller.preferredPlayableLine([poor, healthy]), same(healthy));
      expect(controller.preferredPlayableLine([foreign, poor]), same(poor));
      expect(
        controller.preferredPlayableLine([unsafe, failed, other]),
        same(other),
      );
      controller.preferredProviderId = null;
      controller.preferredProviderId = provider;
      expect(
        controller.preferredPlayableLine([poor, healthy, other]),
        same(other),
      );
    },
  );

  test('server-only startup prefers the fastest measured route', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final slow = _line('slow', 'slow-source', latencyMs: 1800);
    final fast = _line('fast', 'fast-source', latencyMs: 120);

    expect(controller.preferredPlayableLine([slow, fast]), same(fast));
  });

  test('tier zero clean providers outrank faster generic collection feeds', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final generic = _line(
      'generic',
      'tvbox',
      url: 'https://collector.example/generic.m3u8',
      latencyMs: 20,
    );
    final clean = _line(
      'clean',
      'zakoway',
      url: 'https://zakoway.example/clean.m3u8',
      latencyMs: 900,
    );
    expect(controller.preferredPlayableLine([generic, clean]), same(clean));
  });

  test('caption mirrors stay manual even after a fresh search', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final prior = _line('old', 'playing');
    final manual = _line(
      'fast',
      'mirror',
      url: 'https://v.bfvvs.example/a.m3u8',
      clientVerified: true,
    );
    final hidden = _line('gateway', 'shared', captionAdRisk: true);
    final ordinary = _line('other', 'alternate', latencyMs: 1900);
    controller.preferredProviderId = manual.providerId;
    final onlyAds = [manual, hidden];
    expect(controller.preferredPlayableLine(onlyAds), isNull);
    expect(
      controller.nextPlayableLine(currentLine: prior, lines: onlyAds),
      isNull,
    );
    expect(
      controller.preferredPlayableLine([...onlyAds, ordinary]),
      same(ordinary),
    );
    expect(controller.failedCount, 0);
    expect(onlyAds.every((line) => line.available), isTrue);
  });

  testWidgets(
    'expanded discovery does not reopen stale URLs before checks finish',
    (tester) async {
      final controller = PlaybackLineController(allowBurnedInFallback: true);
      addTearDown(controller.dispose);
      final stale = _line('old', 'server', cacheState: 'stale');
      final checked = _line('new', 'rule', clientVerified: true);
      var opened = 0;
      expect(controller.deferRiskyStartup(stale, () => opened++), isTrue);
      await tester.pump(const Duration(milliseconds: 1000));
      expect(controller.deferRiskyStartup(checked, () => opened++), isFalse);
      await tester.pump(LocalRouteRanker.alternativeWait);
      expect(opened, 0);
      // An otherwise viable last route remains available when a scan closes.
      expect(controller.deferRiskyStartup(stale, () => opened++), isTrue);
      controller.finishRiskyStartup();
      expect(opened, 1);
    },
  );

  test('expanded episode hints require independent measured versions', () {
    final control = PlaybackLineController();
    addTearDown(control.dispose);
    PlaybackLine item(
      String id,
      double seconds, {
      String? source,
      String? host,
      String? media,
      String inventory = '',
      bool mirror = false,
      int episode = 2,
      bool measured = true,
      bool blocked = false,
      bool expire = false,
    }) => PlaybackLine(
      id: id,
      providerId: source ?? id,
      sourceInventoryId: inventory,
      providerName: id,
      episodeId: episode,
      queryLocation: 'local',
      title: id,
      format: 'HLS',
      quality: 'Original',
      url: media ?? 'https://${host ?? '$id.example.test'}/$id.m3u8',
      animeMirror: mirror,
      clientVerified: measured,
      captionAdRisk: blocked,
      available: true,
      latency: Duration(milliseconds: id == 'long' ? 1 : 50),
      expiresAt: expire ? DateTime.utc(2000) : null,
      vodSeconds: seconds,
    );
    final original = item('long', 6739.983);
    final one = item('one', 1643.750, blocked: true);
    final two = item('two', 1713.133, blocked: true);
    final peer = item('peer', 1715.559);
    final primary = item(
      'primary',
      6739.983,
      mirror: true,
      host: 'a.byteimg.com',
    );
    ({PlaybackLine? line, bool hold}) pick(List<PlaybackLine> lines) =>
        control.expandedStartup(lines, episodeId: 2);
    final now = (line: original, hold: false);
    for (final other in [
      item('alias', 1679, source: 'one', blocked: true),
      item('copy', 1679, host: 'one.example.test', blocked: true),
      item('next', 1679, episode: 3),
      item('stale', 1679, expire: true),
      item('unknown', 1679, measured: false),
      item('blank', double.nan, blocked: true),
      item('other', 2147.283, blocked: true),
      item('different-edit', 1733.750, blocked: true),
    ]) {
      expect(pick([original, one, other]), now, reason: other.id);
    }
    expect(pick([original, one, two]), (line: original, hold: true));
    expect(pick([original, one, two, peer]), (line: peer, hold: false));
    expect(pick([peer, original, two, one]), (line: peer, hold: false));
    expect(pick([original, primary, one, two, peer]).line, same(primary));
    expect(pick([original, one, two, item('alt', 6658)]), now);
    final sameSupplier = [
      item('version1', 1713, inventory: 'one-site', blocked: true),
      item('version2', 1717, inventory: 'one-site', blocked: true),
    ];
    expect(pick([original, ...sameSupplier]), now);
    final known = original.withEvidence(catalogRuntime: '01:52:20');
    expect(pick([known, one, two, peer]), (line: known, hold: false));
    final duplicate = item('alias', 1715, media: original.url);
    expect(pick([original, duplicate, one, two]), (line: original, hold: true));
    final corroborated = item(
      'corroborated',
      6737,
      source: 'one',
      blocked: true,
    );
    expect(pick([original, one, corroborated, two, peer]), now);
    final longer = item('long', 2399);
    expect(pick([longer, one, two, peer]).line, same(longer));
    control.preferredProviderId = original.providerId;
    expect(pick([original, one, two, peer]), now);
    control.preferredProviderId = null;
    control.markFailure(peer, definitive: true);
    expect(pick([original, one, two, peer]).line, same(original));
    expect(control.manualOnly(original), isFalse);
    expect(control.hasFailed(original), isFalse);
  });

  testWidgets('expanded discovery gives safer videos one shared window', (
    tester,
  ) async {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final captions = _line(
      'caption',
      'a',
      url: 'https://v.bfvvs.example/a.m3u8',
    );
    final promotion = _line(
      'promo',
      'b',
      url: 'https://v.dbokutv.example/b.m3u8',
    );
    final ordinary = _line('good', 'c');
    final opened = <String>[];
    bool wait(PlaybackLine line) =>
        controller.deferRiskyStartup(line, () => opened.add(line.id));
    expect(wait(captions), isTrue);
    await tester.pump(const Duration(milliseconds: 1500));
    expect(wait(promotion), isTrue);
    await tester.pump(const Duration(milliseconds: 500));
    expect(opened, ['promo']);
    expect(wait(captions), isTrue);
    expect(wait(ordinary), isFalse);
    await tester.pump(LocalRouteRanker.alternativeWait);
    expect(opened, ['promo']);
  });

  testWidgets(
    'a new lookup holds an interrupted route only until the backup deadline',
    (tester) async {
      final ranker = LocalRouteRanker.instance;
      addTearDown(ranker.resetForTesting);
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final line = _line('interrupted', 'remembered', clientVerified: true);
      ranker.recordInterruption(line);
      var count = 0;
      expect(controller.deferRiskyStartup(line, () => count++), isTrue);
      await tester.pump(LocalRouteRanker.alternativeWait);
      expect(count, 1);
    },
  );

  testWidgets(
    'scan completion, manual changes and disposal own pending opens',
    (tester) async {
      final controller = PlaybackLineController();
      final flagged = _line(
        'caption',
        'a',
        url: 'https://v.bfvvs.example/a.m3u8',
      );
      var opens = 0;
      void hold() => controller.deferRiskyStartup(flagged, () => opens++);
      hold();
      controller.finishRiskyStartup();
      controller.finishRiskyStartup();
      expect(opens, 1);
      hold();
      controller.cancelRiskyStartup();
      hold();
      controller.clearFailures();
      hold();
      controller.dispose();
      await tester.pump(LocalRouteRanker.alternativeWait);
      expect(opens, 1);
    },
  );

  test(
    'a retry blocks the exact request even when one id has multiple URLs',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final old = _line('slot', '源C', url: 'https://cdn.example/m?id=1');
      final alias = _line('alias', '源D', url: old.url);
      final refreshed = _line('slot', '源C', url: 'https://cdn.example/m?id=2');
      final alternate = _line(
        'slot',
        '源C',
        url: old.url,
        headers: const {'Referer': 'https://player.example/'},
      );
      for (final candidate in [refreshed, alternate]) {
        expect(
          controller.nextPlayableLine(
            currentLine: old,
            lines: [alias, candidate],
          ),
          same(candidate),
        );
      }
    },
  );

  test(
    'retry snapshots freeze sent headers and keep duplicate-name order visible',
    () {
      final fields = {
        'Origin': 'https://one.example',
        'origin': 'https://two.example',
      };
      final line = _line('slot', '源A', headers: fields);
      final key = playbackMediaRequestKey(line);
      final reversed = _line(
        'slot',
        '源A',
        headers: {
          'origin': 'https://two.example',
          'Origin': 'https://one.example',
        },
      );
      expect(key, isNot(playbackMediaRequestKey(reversed)));
      fields['Origin'] = 'https://different.example';
      expect(key, isNot(playbackMediaRequestKey(line)));
      expect(key.toString(), isNot(contains('example')));
    },
  );

  test('one failed request does not consume its refreshed sibling retry', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final first = _line('slot', '源C', url: 'https://cdn.example/item?id=1');
    final alias = _line('alias', '源D', url: first.url);
    final fresh = _line(
      'slot',
      '源C',
      url: first.url,
      headers: const {'Origin': 'https://two.example'},
    );
    expect(controller.markFailure(first, definitive: true), isTrue);
    expect(controller.preferredPlayableLine([alias, fresh]), same(fresh));
    expect(controller.markFailure(fresh), isFalse);
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [fresh]),
      same(fresh),
    );
    expect(controller.markFailure(fresh), isTrue);
    expect(
      controller.nextPlayableLine(
        currentLine: null,
        lines: [first, alias, fresh],
      ),
      isNull,
    );
    expect(controller.failedCount, 2);
    controller.clearFailure(fresh);
    expect(controller.hasFailed(first), isTrue);
    expect(controller.hasFailed(alias), isTrue);
    expect(controller.failedRequestKeys, {playbackMediaRequestKey(alias)});
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [fresh]),
      same(fresh),
    );
  });

  test('a report is not a global ban on a reused line id', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final reported = _line('slot', '源A', url: 'https://one.example/v');
    final alias = _line('alias', '源B', url: reported.url);
    final fresh = _line('slot', '源C-3', url: 'https://two.example/v');
    controller.reportAd(reported);
    expect(
      controller.preferredPlayableLine([reported, alias, fresh]),
      same(fresh),
    );
    expect(
      controller.nextPlayableLine(currentLine: reported, lines: [alias, fresh]),
      same(fresh),
    );
  });

  test('a delayed discovery update cannot autoplay a reported alias', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final first = _line('a', 'source-a', clientVerified: true);
    final refreshed = _line(
      'a',
      'different-feed',
      url: 'https://new.example/2.m3u8',
      clientVerified: true,
    );
    final mirror = _line('b', 'source-b', url: first.url, clientVerified: true);
    controller.reportAd(first);
    controller.reportAd(refreshed);
    expect(controller.preferredPlayableLine([mirror, refreshed]), isNull);
    expect(
      controller.nextPlayableLine(currentLine: refreshed, lines: [mirror]),
      isNull,
    );
    controller.clearFailures();
    expect(controller.preferredPlayableLine([mirror]), isNull);
    LocalRouteRanker.instance.clearAdReports();
    expect(controller.preferredPlayableLine([mirror]), same(mirror));
  });

  test('an ad switch that fails cannot bounce back to the rejected video', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final ad = _line('a', 'source-a', clientVerified: true);
    final mirror = _line('b', 'source-b', url: ad.url, clientVerified: true);
    final next = _line('c', 'source-c', url: 'https://other.example/2.m3u8');
    final last = _line('d', 'source-d', url: 'https://last.example/3.m3u8');
    controller.reportAd(ad);
    controller.onFirstFrame(ad, Duration.zero);
    expect(
      controller.nextPlayableLine(currentLine: next, lines: [ad, mirror]),
      isNull,
    );
    expect(
      controller.nextPlayableLine(currentLine: next, lines: [ad, mirror, last]),
      same(last),
    );
    expect(controller.failedCount, 0);
    expect(controller.failureCount(ad), 0);
    controller.clearFailures();
    expect(controller.nextPlayableLine(currentLine: next, lines: [ad]), isNull);
    expect(LocalRouteRanker.instance.isAdDemoted(ad), isTrue);
  });

  test(
    'a risky or recently interrupted backup cannot shorten a stall window',
    () {
      final controller = PlaybackLineController();
      final ranker = LocalRouteRanker.instance;
      addTearDown(controller.dispose);
      addTearDown(ranker.resetForTesting);
      final clean = _line('good', 'fast', clientVerified: true);
      final risky = _line(
        'captions',
        'alt',
        clientVerified: true,
        url: 'https://v.ffzy-plays.example/film.m3u8',
      );
      expect(controller.canInterruptFor(null), isFalse);
      expect(controller.canInterruptFor(_line('stale', 'server')), isFalse);
      expect(controller.canInterruptFor(risky), isFalse);
      expect(controller.canInterruptFor(clean), isTrue);
      ranker.recordInterruption(clean);
      expect(controller.canInterruptFor(clean), isFalse);
      expect(
        controller.nextPlayableLine(currentLine: clean, lines: [risky]),
        isNull,
      );
    },
  );

  test('a timed-out feed loses preference without hiding the last backup', () {
    final controller = PlaybackLineController();
    final ranker = LocalRouteRanker.instance;
    addTearDown(controller.dispose);
    addTearDown(ranker.resetForTesting);
    final bad = _line('old', 'recent', url: 'https://a.example/old.m3u8');
    final mirror = _line(
      'mirror',
      'recent',
      url: 'https://a.example/new.m3u8',
      clientVerified: true,
    );
    final other = _line('other', 'better', url: 'https://b.example/next.m3u8');
    final ad = _line('ad', 'last', url: 'https://v.ukubf3.example/next.m3u8');
    controller.preferredProviderId = bad.providerId;
    ranker.recordInterruption(bad);
    expect(ranker.preferredProvider(bad.providerId), isNull);
    final sameHost = _line(
      'sibling',
      'another',
      url: 'https://a.example/next.m3u8',
      clientVerified: true,
    );
    expect(
      controller.preferredPlayableLine([mirror, sameHost]),
      same(sameHost),
    );
    expect(controller.canInterruptFor(sameHost), isTrue);
    expect(controller.canInterruptFor(mirror), isFalse);
    expect(controller.preferredPlayableLine([mirror, other]), same(other));
    expect(
      controller.nextPlayableLine(currentLine: bad, lines: [ad, mirror, other]),
      same(other),
    );
    expect(
      controller.nextPlayableLine(
        currentLine: bad,
        lines: [ad, mirror],
        excludeAds: true,
      ),
      same(mirror),
    );
    expect(
      controller.nextPlayableLine(
        currentLine: bad,
        lines: [ad],
        excludeAds: true,
      ),
      isNull,
    );
  });

  test('ad feedback outranks memory and a faster client-verified backup', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final ad = _line(
      'ad',
      'remembered',
      clientVerified: true,
      url: 'https://reported.example/1.m3u8',
    );
    final other = _line('other', 'available', cacheState: 'fresh');
    final playing = _line('playing', 'current');
    controller.preferredProviderId = ad.providerId;
    LocalRouteRanker.instance.markLineAsAd(ad);
    expect(controller.preferredPlayableLine([ad, other]), same(other));
    expect(
      controller.nextPlayableLine(currentLine: playing, lines: [ad, other]),
      same(other),
    );
    expect(
      controller.nextPlayableLine(currentLine: playing, lines: [ad]),
      isNull,
    );
  });

  test(
    'recovery does not retry a failed request under another source label',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final primary = _line('primary', 'source-a');
      final alias = _line(
        'alias',
        'source-b',
        url: primary.url,
        clientVerified: true,
      );
      final backup = _line('backup', 'source-c');
      final inventory = [primary, alias, backup];
      expect(
        controller.nextPlayableLine(currentLine: primary, lines: inventory),
        same(backup),
      );
      controller.markFailure(primary, definitive: true);
      expect(
        controller.nextPlayableLine(currentLine: backup, lines: inventory),
        isNull,
      );
      expect(inventory, [primary, alias, backup]);
    },
  );

  test(
    'different request headers and signed URLs remain valid alternatives',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final primary = _line('primary', 'source-a');
      final referer = _line(
        'ref',
        'source-b',
        url: primary.url,
        headers: const {'Referer': 'https://example.invalid/alternate'},
      );
      final signed = _line('signed', 'source-c', url: '${primary.url}?v=2');
      for (final alternative in [referer, signed]) {
        expect(
          controller.nextPlayableLine(
            currentLine: primary,
            lines: [primary, alternative],
          ),
          same(alternative),
        );
      }
    },
  );

  test(
    'recovery prefers on-device verified backup before stale server order',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line('current', 'source-a');
      final stale = _line('stale', 'source-b', cacheState: 'stale');
      final checked = _line('checked', 'source-c', clientVerified: true);
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, checked],
        ),
        same(checked),
      );
    },
  );

  test(
    'recovery skips a stale route when a fresh backup can open immediately',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line('playing', 'source-a');
      final stale = _line('stale', 'source-b', cacheState: 'stale');
      final fresh = _line('fresh', 'source-c', cacheState: 'fresh');
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, fresh],
        ),
        same(fresh),
      );
      controller.markFailure(fresh, definitive: true);
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, fresh],
        ),
        same(stale),
      );
    },
  );

  test(
    'inventory replacement cannot revive a failed request under a new id',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final failed = _line('failed', 'source-a');
      final current = _line('current', 'source-b');
      final alias = _line('alias', 'source-c', url: failed.url);
      final fresh = _line('fresh', 'source-d');
      controller.markFailure(failed, definitive: true);
      PlaybackLine? next() => controller.nextPlayableLine(
        currentLine: current,
        lines: [current, alias, fresh],
      );
      expect(next(), same(fresh));
      controller.clearFailures();
      expect(next(), same(alias));
    },
  );

  test(
    'a resume seek alone cannot restore the retry budget, steady play can',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final line = _line('line', 'provider');
      expect(controller.markFailure(line), isFalse);
      controller.onFirstFrame(line, Duration.zero);
      controller.onProgress(line, const Duration(seconds: 90));
      expect(controller.failureCount(line), 1);
      for (var second = 91; second <= 100; second++) {
        controller.onProgress(line, Duration(seconds: second));
      }
      expect(controller.markFailure(line), isFalse);
    },
  );

  test('one runtime failure retries before the line is quarantined', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final line = _line('line-a', 'provider-a');

    expect(controller.markFailure(line), isFalse);
    expect(controller.failedCount, 0);
    expect(controller.markFailure(line), isTrue);
    expect(controller.hasFailed(line), isTrue);

    controller.clearFailure(line);
    expect(controller.failureCount(line), 0);
    expect(controller.failedCount, 0);
  });

  test(
    'source priority chooses a healthy preferred provider before latency',
    () {
      final controller = PlaybackLineController()
        ..preferredProviderId = 'provider-b';
      addTearDown(controller.dispose);
      final first = _line('line-a', 'provider-a', latencyMs: 10);
      final preferred = _line('line-b', 'provider-b', latencyMs: 500);
      final third = _line('line-c', 'provider-c', latencyMs: 20);

      expect(
        controller.preferredPlayableLine([first, preferred, third]),
        same(preferred),
      );
      controller.markFailure(preferred, definitive: true);
      expect(
        controller.nextPlayableLine(
          currentLine: first,
          lines: [first, preferred, third],
        ),
        same(third),
      );
    },
  );

  test(
    'a playable signed refresh preserves the actual open and the replacement',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final old = _line('slot', '源C-3', url: 'https://cdn.example/v?id=1');
      final refreshed = _line(
        'slot',
        '源C-3',
        url: 'https://cdn.example/v?id=2',
      );
      final rows = controller.preserveLoadedLineIfProbeDisagrees(
        lines: [refreshed],
        currentLine: old,
        loadedUrl: old.url,
        playbackFailed: false,
      );
      expect(rows, unorderedEquals([same(old), same(refreshed)]));
      expect(
        controller.nextPlayableLine(currentLine: old, lines: rows),
        same(refreshed),
      );
    },
  );

  test(
    'inventory changes preserve the loaded request until it actually fails',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line(
        'slot',
        'provider',
        headers: const {'Origin': 'https://old.example'},
      );
      final other = _line(
        'slot',
        'provider',
        headers: const {'Origin': 'https://new.example'},
      );
      final refreshed = _line(
        'slot',
        'provider',
        headers: const {'origin': 'https://old.example'},
        latencyMs: 51,
      );
      List<PlaybackLine> update(List<PlaybackLine> lines) =>
          controller.preserveLoadedLineIfProbeDisagrees(
            lines: lines,
            currentLine: current,
            loadedUrl: current.url,
            playbackFailed: false,
          );
      expect(update([]), [same(current)]);
      expect(update([other]), unorderedEquals([same(current), same(other)]));
      expect(update([other, refreshed]), [same(other), same(refreshed)]);
      controller.markFailure(current, definitive: true);
      expect(update([other]), [same(other)]);
    },
  );

  test('a failed background probe cannot replace loaded healthy media', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final current = _line('line-a', 'provider-a');
    final rejected = _line(
      'line-a',
      'provider-a',
      available: false,
      serverVerified: false,
    );

    final preserved = controller.preserveLoadedLineIfProbeDisagrees(
      lines: [rejected],
      currentLine: current,
      loadedUrl: current.url,
      playbackFailed: false,
    );

    expect(preserved.single, same(current));
  });

  test('exhausted lines stay quarantined until an explicit refresh', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final first = _line('line-a', 'provider-a');
    final second = _line('line-b', 'provider-b');

    expect(controller.markFailure(first, definitive: true), isTrue);
    expect(controller.markFailure(second, definitive: true), isTrue);
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [first, second]),
      isNull,
    );

    controller.clearFailures();
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [first, second]),
      same(second),
    );
  });

  test(
    'preferredPlayableLine prioritizes high-speed object-store CDNs over slower dedicated sites and MacCMS',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final maccms = _line(
        'maccms',
        'aggregate.maccms',
        sourceName: '豪华资源',
        url: 'https://media.example/maccms.m3u8',
        latencyMs: 120,
        clientVerified: true,
      );
      final dedicated = _line(
        'girigiri',
        'girigiri',
        sourceName: 'giriGiriLove',
        url: 'https://ani.girigirilove.com/ep1.m3u8',
        latencyMs: 250,
        clientVerified: true,
      );
      final objectStore = _line(
        'xhs',
        'cyx-8',
        sourceName: 'cyx-8',
        url: 'https://picasso-static.xiaohongshu.com/file/abc/index.m3u8',
        latencyMs: 600,
        clientVerified: true,
      );
      expect(
        controller.preferredPlayableLine([maccms, dedicated, objectStore]),
        same(objectStore),
      );
    },
  );

  test(
    'preferredPlayableLine prioritizes domestic China-direct CDNs over overseas object stores even with higher server-side latency',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final overseas = _line(
        'vzcdn',
        'crawler:xgcartoon',
        sourceName: 'xgcartoon',
        url: 'https://xgct-video.vzcdn.net/ep1/playlist.m3u8',
        latencyMs: 538,
        serverVerified: true,
        clientVerified: false,
      );
      final domestic = _line(
        'xhs-domestic',
        '源A-9',
        sourceName: '源A-9',
        url: 'https://hey-video-qn.xhscdn.com/video/ep1',
        latencyMs: 3288,
        serverVerified: true,
        clientVerified: false,
      );
      expect(LocalRouteRanker.isDomesticDirectCdnLine(domestic), isTrue);
      expect(LocalRouteRanker.isDomesticDirectCdnLine(overseas), isFalse);
      expect(
        controller.preferredPlayableLine([overseas, domestic]),
        same(domestic),
      );
      expect(
        controller.nextPlayableLine(
          currentLine: _line(
            'other',
            'other',
            url: 'https://other.example/ep1.mp4',
          ),
          lines: [overseas, domestic],
        ),
        same(domestic),
      );
    },
  );

  test(
    'startup, display, preferred, and failover rankings consistently put clean domestic CDNs ahead of overseas clean routes while keeping unavailable and ad-risk routes behind',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final overseasClean = _line(
        'overseas-clean',
        'girigiri',
        sourceName: 'giriGiriLove',
        url: 'https://overseas.example/ep1.m3u8',
        latencyMs: 120,
        serverVerified: true,
        clientVerified: false,
      );
      final domesticDirect = _line(
        'domestic-direct',
        '源B-1',
        sourceName: '源B-1',
        url: 'https://v3.aliyuncs.com/ep1.mp4',
        latencyMs: 2800,
        serverVerified: true,
        clientVerified: false,
      );
      final domesticProbeOnly = _line(
        'domestic-probe',
        '源B-2',
        sourceName: '源B-2',
        url: 'https://hey-video-qn.xhscdn.com/ep1.mp4',
        available: false,
        serverVerified: false,
        clientVerified: false,
      );
      final overseasProbeOnly = _line(
        'overseas-probe',
        'girigiri',
        sourceName: 'giriGiriLove',
        url: 'https://overseas-2.example/ep1.m3u8',
        available: false,
        serverVerified: false,
        clientVerified: false,
      );
      final domesticAd = PlaybackLine(
        id: 'domestic-ad',
        episodeId: 1,
        providerId: '源B-3',
        providerName: '源B-3',
        title: '第1集',
        quality: '1080P',
        format: 'MP4',
        url: 'https://v4.aliyuncs.com/ad-ep1.mp4',
        available: true,
        serverVerified: true,
        captionAdRisk: true,
      );

      final rankedStartup = rankPlaybackLinesForStartup([
        overseasProbeOnly,
        domesticProbeOnly,
        domesticAd,
        overseasClean,
        domesticDirect,
      ]);
      expect(rankedStartup.map((l) => l.id).toList(), [
        'domestic-direct',
        'overseas-clean',
        'domestic-ad',
        'domestic-probe',
        'overseas-probe',
      ]);

      final rankedDisplay = sortPlaybackLinesForDisplay([
        domesticAd,
        overseasClean,
        domesticDirect,
      ]);
      expect(rankedDisplay.map((l) => l.id).toList(), [
        'domestic-direct',
        'overseas-clean',
        'domestic-ad',
      ]);

      expect(
        controller.preferredPlayableLine([
          domesticAd,
          overseasClean,
          domesticDirect,
        ]),
        same(domesticDirect),
      );
    },
  );

  test(
    'preferredPlayableLine never overflows immediate priority and honors on-device EMA latency',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);

      // Even an unverified high-latency immediate line (immediate=0) must
      // outrank a stale line that requires a blocking probe (immediate=1).
      final immediateUnverified = _line(
        'immediate-unverified',
        'source-a',
        url: 'https://v1.xhscdn.com/ep1.m3u8',
        latencyMs: 29000,
        serverVerified: true,
        clientVerified: false,
        cacheState: 'fresh',
      );
      final staleClientLine = _line(
        'stale-line',
        'source-b',
        url: 'https://v2.xhscdn.com/ep1.m3u8',
        latencyMs: 50,
        serverVerified: true,
        clientVerified: false,
        cacheState: 'stale',
      );
      expect(
        controller.preferredPlayableLine([
          staleClientLine,
          immediateUnverified,
        ]),
        same(immediateUnverified),
      );

      // When both lines share tier and verification, on-device EMA latency
      // overrides stale server-side probe latency in both selection and display.
      final slowLocal = _line(
        'slow-local',
        'source-c',
        url: 'https://slow.xhscdn.com/ep1.m3u8',
        latencyMs: 80,
        clientVerified: true,
      );
      final fastLocal = _line(
        'fast-local',
        'source-d',
        url: 'https://fast.aliyuncs.com/ep1.m3u8',
        latencyMs: 3200,
        clientVerified: true,
      );
      LocalRouteRanker.instance.recordHostLatency(
        slowLocal.url,
        const Duration(milliseconds: 2400),
      );
      LocalRouteRanker.instance.recordHostLatency(
        fastLocal.url,
        const Duration(milliseconds: 90),
      );
      expect(
        controller.preferredPlayableLine([slowLocal, fastLocal]),
        same(fastLocal),
      );
      expect(
        sortPlaybackLinesForDisplay([slowLocal, fastLocal]).first,
        same(fastLocal),
      );
    },
  );

  test('a proven video fallback wins a latency tie-break only in its tier', () {
    final good = _line(
      'e5-a',
      'route-a',
      url: 'https://play.modujx16.com/a/index.m3u8',
      latencyMs: 620,
      clientVerified: true,
    );
    final fast = _line(
      'e5-b',
      'route-b',
      url: 'https://bfikuncdn.com/a/index.m3u8',
      latencyMs: 180,
      clientVerified: true,
    );
    final clean = _line(
      'normal',
      'route-c',
      url: 'https://www.ppnix.com/b/index.m3u8',
      latencyMs: 1500,
      clientVerified: true,
    );
    final c = PlaybackLineController(allowBurnedInFallback: true);
    expect(c.preferredPlayableLine([fast, good]), same(fast));
    c.rememberDecodedLine(good);
    c.onFirstFrame(good, Duration.zero);
    c.onProgress(good, const Duration(milliseconds: 350));
    expect(c.preferredPlayableLine([fast, good]), same(fast));
    c.onProgress(good, const Duration(milliseconds: 2600));
    expect(c.preferredProviderId, isNull);
    expect(c.preferredPlayableLine([fast, good]), same(good));
    expect(c.preferredPlayableLine([fast, good, clean]), same(clean));
    c.markFailure(good, definitive: true);
    expect(c.preferredPlayableLine([fast, good]), same(fast));
    c.clearFailures();
    expect(c.preferredPlayableLine([fast, good]), same(fast));
    c.rememberDecodedLine(good);
    c.onFirstFrame(good, Duration.zero);
    c.onProgress(good, const Duration(milliseconds: 2300));
    c.preferredProviderId = null;
    expect(c.preferredPlayableLine([fast, good]), same(fast));
  });

  test(
    'video fallback allows burned-in mirrors only when enabled, keeping clean routes first and anime strictly clean',
    () {
      final burnedSlow = _line(
        'modu-slow',
        '魔都',
        url: 'https://play.modujx16.com/ep1/index.m3u8',
        latencyMs: 450,
      );
      final burnedFast = _line(
        'ikun-fast',
        'iKun',
        url: 'https://bfikuncdn.com/ep1/index.m3u8',
        latencyMs: 120,
      );
      final clean = _line(
        'clean-video',
        'ppnix',
        url: 'https://www.ppnix.com/ep1/1080p.m3u8',
        latencyMs: 900,
      );

      // Default (anime): burned-in mirrors are never auto-selected or failed over to.
      final animeController = PlaybackLineController();
      expect(
        animeController.preferredPlayableLine([burnedFast, burnedSlow]),
        isNull,
      );
      expect(
        animeController.nextPlayableLine(
          currentLine: clean,
          lines: [clean, burnedFast, burnedSlow],
        ),
        isNull,
      );

      // TV/movie fallback enabled: clean route still wins when available.
      final videoController = PlaybackLineController(
        allowBurnedInFallback: true,
      );
      expect(
        videoController.preferredPlayableLine([burnedFast, clean, burnedSlow]),
        same(clean),
      );
      // When only burned-in mirrors exist, fastest mirror auto-starts.
      expect(
        videoController.preferredPlayableLine([burnedSlow, burnedFast]),
        same(burnedFast),
      );
      // When clean route fails, failover reaches burned-in backups (still
      // preferring client-verified backups over unverified peers).
      expect(
        videoController.nextPlayableLine(
          currentLine: clean,
          lines: [clean, burnedSlow, burnedFast],
        ),
        same(burnedSlow),
      );
      final burnedVerified = _line(
        'ikun-verified',
        'iKun',
        url: 'https://bfikuncdn.com/ep1/verified.m3u8',
        latencyMs: 120,
        clientVerified: true,
      );
      expect(
        videoController.nextPlayableLine(
          currentLine: clean,
          lines: [clean, burnedSlow, burnedVerified],
        ),
        same(burnedVerified),
      );
      // User-reported lines still stay blocked from autoplay and failover.
      videoController.reportAd(burnedFast);
      expect(
        videoController.preferredPlayableLine([burnedFast, burnedSlow]),
        same(burnedSlow),
      );
      expect(
        videoController.nextPlayableLine(
          currentLine: burnedFast,
          lines: [burnedFast, burnedSlow],
        ),
        same(burnedSlow),
      );
    },
  );
}

PlaybackLine _line(
  String id,
  String providerId, {
  String sourceName = '',
  double? vodSeconds,
  int? videoHeight,
  String? url,
  Map<String, String> headers = const {},
  int latencyMs = 30,
  bool available = true,
  bool serverVerified = true,
  bool clientVerified = false,
  bool captionAdRisk = false,
  String cacheState = 'unknown',
}) {
  return PlaybackLine(
    id: id,
    episodeId: 1,
    providerId: providerId,
    providerName: providerId,
    sourceName: sourceName,
    vodSeconds: vodSeconds,
    videoHeight: videoHeight,
    title: id,
    quality: '1080p',
    url: url ?? 'https://example.invalid/$id.m3u8',
    headers: headers,
    format: 'HLS',
    available: available,
    serverVerified: serverVerified,
    clientVerified: clientVerified,
    captionAdRisk: captionAdRisk,
    cacheState: cacheState,
    latency: Duration(milliseconds: latencyMs),
  );
}
