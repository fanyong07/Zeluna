import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
    expect(controller.failedLineIds, isEmpty);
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
    controller.onFirstFrame(ad.id, Duration.zero);
    expect(
      controller.nextPlayableLine(currentLine: next, lines: [ad, mirror]),
      isNull,
    );
    expect(
      controller.nextPlayableLine(currentLine: next, lines: [ad, mirror, last]),
      same(last),
    );
    expect(controller.failedLineIds, isEmpty);
    expect(controller.failureCounts, isEmpty);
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
      controller.onFirstFrame(line.id, Duration.zero);
      controller.onProgress(line.id, const Duration(seconds: 90));
      expect(controller.failureCounts[line.id], 1);
      for (var second = 91; second <= 100; second++) {
        controller.onProgress(line.id, Duration(seconds: second));
      }
      expect(controller.markFailure(line), isFalse);
    },
  );

  test('one runtime failure retries before the line is quarantined', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final line = _line('line-a', 'provider-a');

    expect(controller.markFailure(line), isFalse);
    expect(controller.failedLineIds, isEmpty);
    expect(controller.markFailure(line), isTrue);
    expect(controller.failedLineIds, contains(line.id));

    controller.clearFailure(line.id);
    expect(controller.failureCounts, isEmpty);
    expect(controller.failedLineIds, isEmpty);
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
      controller.failedLineIds.add(preferred.id);
      expect(
        controller.nextPlayableLine(
          currentLine: first,
          lines: [first, preferred, third],
        ),
        same(third),
      );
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
