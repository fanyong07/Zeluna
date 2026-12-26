import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

PlaybackLine _line({
  required String id,
  required String url,
  String providerId = 'maccms:test',
  String providerName = '测试源',
  String sourceName = '',
  bool available = true,
  bool clientVerified = true,
  bool serverVerified = false,
  String startupProfile = PlaybackStartupProfile.unknown,
  String format = 'HLS',
  int? sizeBytes,
  bool sizeEstimated = false,
  bool isLive = false,
  Duration? latency,
  Map<String, String> headers = const {},
}) {
  return PlaybackLine(
    id: id,
    episodeId: 1,
    providerId: providerId,
    providerName: providerName,
    sourceName: sourceName,
    title: id,
    quality: '1080P',
    url: url,
    available: available,
    clientVerified: available && clientVerified,
    serverVerified: serverVerified,
    startupProfile: startupProfile,
    latency: latency,
    headers: headers,
    format: format,
    sizeBytes: sizeBytes,
    sizeEstimated: sizeEstimated,
    isLive: isLive,
  );
}

void main() {
  tearDown(() => LocalRouteRanker.instance.resetForTesting());

  test('a fresh gateway probe covers stale aliases of that video only', () {
    var now = DateTime(2026, 12, 16);
    final ranker = LocalRouteRanker(now: () => now);
    final alias = _line(
      id: 'old',
      url: 'https://gateway.test/api/v3/playlist/one',
    );
    final other = _line(
      id: 'other',
      url: 'https://gateway.test/api/v3/playlist/two',
    );
    expect(ranker.manualOnly(alias), isFalse);
    final uri = Uri.parse(alias.url!);
    ranker.recordCaptionProbe(uri, captioned: true);
    expect(ranker.manualOnly(alias), isTrue);
    expect(ranker.isAdDemoted(alias), isFalse);
    expect(ranker.hasAdRisk(other), isFalse);
    ranker.recordCaptionProbe(uri, captioned: false);
    expect(ranker.manualOnly(alias), isFalse);
    ranker.recordCaptionProbe(uri, captioned: true);
    now = now.add(const Duration(minutes: 3));
    expect(ranker.manualOnly(alias), isFalse);
    ranker.markLineAsAd(alias);
    ranker.recordCaptionProbe(uri, captioned: false);
    expect(ranker.adRisk(alias), RouteAdRisk.reported);
  });

  test('slow large MP4s yield to regular starts but still beat captions', () {
    final ranker = LocalRouteRanker.instance;
    PlaybackLine movie({
      int ms = 1943,
      int mib = 365,
      bool live = false,
      bool verified = true,
      bool estimated = false,
    }) => _line(
      id: 'hd',
      url: 'https://media.test/show.mp4',
      providerName: 'giriGiriLove',
      format: 'MP4',
      startupProfile: PlaybackStartupProfile.mp4FastStart,
      sizeBytes: mib * 1024 * 1024,
      sizeEstimated: estimated,
      latency: Duration(milliseconds: ms),
      isLive: live,
      clientVerified: verified,
      serverVerified: !verified,
    );
    final delayed = movie();
    expect(ranker.needsStartupReserve(movie(ms: 2222, mib: 221)), isTrue);
    final hls = _line(id: 'hls', url: 'https://two.test/vod.m3u8');
    final ad = _line(id: 'ad', url: 'https://test.bfvvs.example/vod.m3u8');
    expect(rankPlaybackLinesForStartup([ad, delayed, hls]), [hls, delayed, ad]);
    expect(ranker.hasAdRisk(delayed), isFalse);
    expect(ranker.recentlyInterrupted(delayed), isFalse);
    for (final line in [
      movie(ms: 460),
      movie(mib: 72),
      movie(estimated: true),
      movie(live: true),
      movie(verified: false),
    ]) {
      expect(ranker.needsStartupReserve(line), isFalse);
    }
  });

  test('a large VOD start stays ahead of ads and retains manual access', () {
    final ranker = LocalRouteRanker.instance;
    final expensive = _line(
      id: 'high',
      url: 'https://one.test/large.m3u8',
      startupProfile: PlaybackStartupProfile.hlsLargeOpening,
    );
    final normal = _line(id: 'regular', url: 'https://two.test/vod.m3u8');
    final ad = _line(id: 'ad', url: 'https://test.xluuss.example/vod.m3u8');
    expect(ranker.avoidForAutoplay(expensive), isTrue);
    expect(ranker.hasAdRisk(expensive), isFalse);
    expect(ranker.recentlyInterrupted(expensive), isFalse);
    expect(ranker.fallbacksLast([ad, expensive, normal]), [
      normal,
      expensive,
      ad,
    ]);
    expect(rankPlaybackLinesForStartup([ad, expensive, normal]), [
      normal,
      expensive,
      ad,
    ]);
  });

  test('playback interruptions expire and cannot become ad reports', () {
    var now = DateTime.utc(2026, 12, 15);
    final ranker = LocalRouteRanker(now: () => now);
    PlaybackLine route(String name) => _line(
      id: name,
      providerId: 'crawler.kazumi',
      providerName: name,
      url: 'https://gateway.example/api/v3/playlist/$name',
    );
    final stopped = route('A');
    final healthy = route('B');
    final ad = route('C');
    ranker.markLineAsAd(ad);
    ranker.recordInterruption(stopped);
    expect(ranker.hasAdRisk(stopped), isFalse);
    expect(ranker.avoidForAutoplay(stopped), isTrue);
    expect(ranker.fallbacksLast([ad, stopped, healthy]), [
      healthy,
      stopped,
      ad,
    ]);
    now = now.add(const Duration(minutes: 5));
    expect(ranker.avoidForAutoplay(stopped), isFalse);
    expect(ranker.avoidForAutoplay(ad), isTrue);
    expect(ranker.fallbacksLast([stopped, healthy]), [stopped, healthy]);
  });

  test(
    'ad feedback distinguishes mirrors behind one server and aggregator',
    () {
      final ranker = LocalRouteRanker.instance;
      PlaybackLine route(String id, String site) => _line(
        id: id,
        providerId: 'crawler.animeko',
        providerName: site,
        url: 'https://shared.example/api/v3/playlist/$id',
      );
      final reported = route('old', 'site A');
      ranker.markLineAsAd(reported);
      expect(ranker.isAdDemoted(route('new', 'site A')), isTrue);
      expect(ranker.isAdDemoted(route('other', 'site B')), isFalse);
      expect(
        ranker.isAdDemoted(
          _line(
            id: 'distinct',
            url: 'https://shared.example/api/v3/playlist/distinct',
          ),
        ),
        isFalse,
      );
    },
  );

  test('AniCh labels isolate reports and interruptions on shared delivery', () {
    final ranker = LocalRouteRanker();
    PlaybackLine mirror(String tag, int episode) => _line(
      id: '$tag-$episode',
      providerId: 'crawler.anich',
      providerName: 'AniCh',
      sourceName: tag,
      url: 'https://shared.example/$tag/$episode.m3u8',
    );
    final first = mirror('hb-10', 1);
    final other = mirror('jk-18', 1);
    ranker.recordInterruption(first);
    expect(ranker.recentlyInterrupted(other), isFalse);
    ranker.markLineAsAd(first);
    expect(ranker.manualOnly(mirror('hb-10', 2)), isTrue);
    expect(ranker.manualOnly(other), isFalse);
    expect(ranker.preferredProvider('crawler.anich'), 'crawler.anich');
    expect(ranker.cleanlinessTierOf(other), RouteCleanlinessTier.cleanable);
  });

  test('a sampled ad CDN does not become clean under an anime label', () {
    final ranker = LocalRouteRanker.instance;
    final ad = _line(
      id: 'ad',
      providerId: 'crawler.animeko',
      providerName: '动漫',
      url: 'https://vod.bfvvs.example/video.m3u8',
    );
    final other = _line(
      id: 'other',
      clientVerified: false,
      serverVerified: true,
      url: 'https://another.example/video.m3u8',
    );
    final unavailable = _line(
      id: 'unavailable',
      available: false,
      url: 'https://slow.example/video.m3u8',
    );
    expect(ranker.cleanlinessTierOf(ad), RouteCleanlinessTier.adHeavy);
    expect(rankPlaybackLinesForStartup([ad, unavailable, other]), [
      other,
      ad,
      unavailable,
    ]);
    expect(
      ranker.isAdDemoted(ad),
      isFalse,
      reason: 'No manual feedback was made',
    );
  });

  test('burned-in ad feeds are recognized only at their delivery domain', () {
    final ranker = LocalRouteRanker.instance;
    bool avoid(String host) => ranker.avoidForAutoplay(
      _line(id: 'mirror', url: 'https://$host/bfvvs/ad.m3u8'),
    );
    for (final label in [
      'bfvvs',
      'bfikuncdn',
      'ukubf3',
      'gsuus',
      'guoluche',
      'xluuss',
      'modujx11',
      'subokk',
      'hhuus',
      'play-cdn2',
      'play-cdn6',
      'play-cdn8',
      'yzzy5-play',
      'jisuzyv',
      'lz-cdn5',
      'lzcdn2',
      'maoyanplay',
      'dzzybf2',
      'dzzybf4',
      'ffzy-plays',
      'ffzy-play6',
      'ffzy-online5',
      'hdzyk-cdn',
      'kuktxu',
      'ryplay9',
      'dbokutv',
    ]) {
      expect(avoid('v2.${label.toUpperCase()}.example.'), isTrue);
      expect(avoid('$label.example'), isTrue);
      expect(avoid('other-$label.example'), isFalse);
      expect(avoid('$label.different.example'), isFalse);
    }
    expect(avoid('shared.example'), isFalse);
  });

  test(
    'ad host family variants remain blocked without touching shared gateways',
    () {
      final ranker = LocalRouteRanker.instance;
      bool avoidHost(String host) => ranker.avoidForAutoplay(
        _line(id: host, url: 'https://$host/video.m3u8'),
      );
      for (final host in [
        'modujx12.example',
        'modujx14.example',
        'modujx16.example',
        'ukubf5.example',
        'cdnlz18.example',
        'lzcdn26.example',
        'ryplay13.example',
      ]) {
        expect(avoidHost(host), isTrue, reason: host);
      }
      for (final host in [
        'api.zeluna.top',
        'byteimg.com',
        'bytecdn.com',
        'ana.girigirilove.com',
        'xgct-video.vzcdn.net',
        'www.ppnix.com',
      ]) {
        expect(avoidHost(host), isFalse, reason: host);
      }
    },
  );

  test('a faster gambling mirror cannot displace a less intrusive backup', () {
    final ranker = LocalRouteRanker.instance;
    PlaybackLine delivery(String label, int ms) => _line(
      id: label,
      providerId: label,
      url: 'https://v.$label.example/index.m3u8',
      latency: Duration(milliseconds: ms),
    );
    final reported = delivery('reported', 1);
    final captions = delivery('bfvvs', 10);
    final promo = delivery('dbokutv', 20);
    final regular = delivery('ordinary', 200);
    ranker.markLineAsAd(reported);
    final original = [reported, captions, promo, regular];
    final expected = [regular, promo, captions, reported];
    expect(ranker.fallbacksLast(original), expected);
    expect(rankPlaybackLinesForStartup(original), expected);
    expect(ranker.adRisk(delivery('ryplay9', 1)), RouteAdRisk.promotion);
    expect(ranker.adRisk(delivery('ryplay4', 1)), RouteAdRisk.promotion);
    expect(ranker.adRisk(delivery('play-cdn8', 1)), RouteAdRisk.burnedIn);
    expect(ranker.adRisk(delivery('play-cdn80', 1)), RouteAdRisk.burnedIn);
    expect(ranker.adRisk(captions), RouteAdRisk.burnedIn);
    expect(ranker.adRisk(reported), RouteAdRisk.reported);
  });

  test('decorated feed names guide scheduling, not ad badges', () {
    for (final name in ['🎬iKun资源', '🎬360 资源', '速播资源', '🎬光速资源', '优质资源库']) {
      expect(LocalRouteRanker.deprioritizeManagedFeed(name), isTrue);
      final unknown = _line(
        id: 'different',
        providerName: name,
        url: 'https://unrelated.example/video.m3u8',
      );
      expect(LocalRouteRanker.instance.hasAdRisk(unknown), isFalse);
    }
    expect(LocalRouteRanker.deprioritizeManagedFeed('其他360资源'), isFalse);
    expect(
      LocalRouteRanker.managedFeedTieBreak('🎬如意资源'),
      lessThan(LocalRouteRanker.managedFeedTieBreak('暴风资源')),
    );
    expect(LocalRouteRanker.managedFeedTieBreak('未知资源'), 0);
    expect(LocalRouteRanker.deprioritizeManagedFeed('🎬非凡资源'), isTrue);
    expect(LocalRouteRanker.managedFeedTieBreak('其他如意资源'), 0);
  });

  test('a server playlist warning stays with its sampled feed', () {
    final ranker = LocalRouteRanker.instance;
    PlaybackLine server(String provider, String path) => _line(
      id: provider,
      providerId: provider,
      providerName: 'HG资源',
      url: 'https://shared.example/$path',
      serverVerified: true,
      clientVerified: false,
    );
    final risk = server('HG资源', 'api/v3/playlist/one');
    final other = server('other', 'api/v3/playlist/two');
    expect(ranker.hasAdRisk(risk), isTrue);
    expect(ranker.hasAdRisk(server('魔都2', 'api/v3/playlist/three')), isTrue);
    expect(ranker.isAdDemoted(risk), isFalse);
    expect(ranker.hasAdRisk(other), isFalse);
    expect(ranker.hasAdRisk(server('HG资源', 'regular.m3u8')), isFalse);
    expect(ranker.fallbacksLast([risk, other]), [other, risk]);
    expect(ranker.fallbacksLast([risk]), [risk]);
  });

  test(
    'Hive reload retains EMA and ad reports until the original expiry',
    () async {
      final root = await Directory.systemTemp.createTemp('route-ranker-');
      Hive.init(root.path);
      const boxName = 'anime.settings.v2';
      addTearDown(() async {
        await Hive.deleteBoxFromDisk(boxName);
        await root.delete();
      });
      var now = DateTime.utc(2026, 11, 20);
      var box = await Hive.openBox<dynamic>(boxName);
      final reported = _line(
        id: 'ad',
        url: 'https://cdn.example/episode.m3u8?sample=not-stored',
      );
      final nextEpisode = _line(
        id: 'next',
        url: 'https://other.example/episode.m3u8',
      );
      final ranker = LocalRouteRanker(now: () => now)..loadFromSettings(box);
      ranker.recordHostLatency(reported.url, const Duration(milliseconds: 200));
      ranker.recordHostLatency(reported.url, const Duration(milliseconds: 600));
      ranker.markLineAsAd(reported);
      await box.flush();
      expect(box.toMap().toString(), isNot(contains('not-stored')));
      await box.close();

      now = now.add(const Duration(days: 6));
      box = await Hive.openBox<dynamic>(boxName);
      final restored = LocalRouteRanker(now: () => now)..loadFromSettings(box);
      expect(
        restored.predictedLatency(reported.url),
        const Duration(milliseconds: 340),
      );
      expect(restored.isAdDemoted(reported), isTrue);
      expect(restored.isAdDemoted(nextEpisode), isTrue);
      now = now.add(const Duration(days: 1));
      expect(
        (LocalRouteRanker(
          now: () => now,
        )..loadFromSettings(box)).isAdDemoted(reported),
        isFalse,
      );
      restored.markLineAsAd(reported);
      restored.clearAdReports();
      await box.flush();
      expect(
        (LocalRouteRanker(
          now: () => now,
        )..loadFromSettings(box)).isAdDemoted(nextEpisode),
        isFalse,
      );
    },
  );

  test(
    'cleanliness tiers prioritize clean sources and demote ad-reported lines',
    () {
      final ranker = LocalRouteRanker();
      final adLine = _line(
        id: 'ad',
        url: 'https://ad.cdn.test/1.m3u8',
        providerId: 'maccms:bad',
        latency: const Duration(milliseconds: 50),
      );
      final normalLine = _line(
        id: 'normal',
        url: 'https://ok.cdn.test/1.m3u8',
        providerId: 'maccms:ok',
        latency: const Duration(milliseconds: 200),
      );
      final cleanLine = _line(
        id: 'clean',
        url: 'https://direct.cdn.test/1.m3u8',
        providerId: 'kazumi:mxdm',
        latency: const Duration(milliseconds: 250),
      );

      ranker.markLineAsAd(adLine);
      expect(ranker.cleanlinessTierOf(cleanLine), RouteCleanlinessTier.clean);
      expect(
        ranker.cleanlinessTierOf(normalLine),
        RouteCleanlinessTier.cleanable,
      );
      expect(ranker.cleanlinessTierOf(adLine), RouteCleanlinessTier.adHeavy);

      LocalRouteRanker.instance.markLineAsAd(adLine);
      final ranked = rankPlaybackLinesForStartup([
        adLine,
        normalLine,
        cleanLine,
      ]);
      expect(ranked.map((l) => l.id).toList(), ['clean', 'normal', 'ad']);
    },
  );

  test(
    'local host EMA latency breaks ties in favor of faster on-device CDN',
    () {
      final slowLocal = _line(
        id: 'slow',
        url: 'https://slow.cdn.test/ep1.m3u8',
        providerId: 'maccms:a',
        latency: const Duration(milliseconds: 100), // VPS thought it was fast
      );
      final fastLocal = _line(
        id: 'fast',
        url: 'https://fast.cdn.test/ep1.m3u8',
        providerId: 'maccms:b',
        latency: const Duration(milliseconds: 900), // VPS thought it was slow
      );
      LocalRouteRanker.instance.recordHostLatency(
        slowLocal.url,
        const Duration(milliseconds: 1800),
      );
      LocalRouteRanker.instance.recordHostLatency(
        fastLocal.url,
        const Duration(milliseconds: 120),
      );

      final ranked = rankPlaybackLinesForStartup([slowLocal, fastLocal]);
      expect(ranked.first.id, 'fast');
    },
  );

  test(
    'raceFastestPlayable returns the fastest valid non-HTML candidate',
    () async {
      final ranker = LocalRouteRanker();
      final slow = _line(id: 'slow', url: 'https://slow.test/a.m3u8');
      final htmlTrap = _line(id: 'html', url: 'https://trap.test/a.m3u8');
      final fast = _line(id: 'fast', url: 'https://fast.test/a.m3u8');
      final private = _line(
        id: 'private',
        url: 'https://protected.test/a.m3u8',
        headers: {'Cookie': 'fixture'},
      );
      final cancelledBody = Completer<void>();
      final releaseSlow = Completer<void>();

      final client = MockClient.streaming((request, _) async {
        expect(request.url.host, isNot('protected.test'));
        expect(request.headers['Range'], 'bytes=0-4095');
        expect(request.followRedirects, isFalse);
        if (request.url.host == 'trap.test') {
          return http.StreamedResponse(
            Stream.value('<html>blocked</html>'.codeUnits),
            200,
            headers: {'content-type': 'text/html'},
          );
        }
        if (request.url.host == 'slow.test') {
          await releaseSlow.future;
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        final body = StreamController<List<int>>(
          onCancel: () {
            if (request.url.host == 'fast.test') cancelledBody.complete();
          },
        );
        body.add('#EXTM3U'.codeUnits);
        return http.StreamedResponse(
          body.stream,
          206,
          headers: {'content-type': 'application/vnd.apple.mpegurl'},
        );
      });
      addTearDown(() {
        releaseSlow.complete();
        client.close();
      });

      final winner = await ranker.raceFastestPlayable(
        [private, slow, htmlTrap, fast],
        client: client,
        timeout: const Duration(seconds: 2),
      );
      expect(winner, same(fast));
      expect(ranker.predictedLatency(fast.url), isNotNull);
      await cancelledBody.future;
    },
  );

  test(
    'an empty or stalled response cannot beat the first real bytes',
    () async {
      final ranker = LocalRouteRanker();
      final hung = _line(id: 'hung', url: 'https://hung.test/a.m3u8');
      final empty = _line(id: 'empty', url: 'https://empty.test/a.m3u8');
      final fast = _line(id: 'fast', url: 'https://fast.test/a.m3u8');
      final body = StreamController<List<int>>();
      final cancelled = Completer<void>();
      body.onCancel = cancelled.complete;
      final client = MockClient.streaming((request, _) async {
        if (request.url.host == 'hung.test') {
          return http.StreamedResponse(body.stream, 200);
        }
        if (request.url.host == 'empty.test') {
          return http.StreamedResponse(const Stream.empty(), 206);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return http.StreamedResponse(Stream.value('#EXTM3U'.codeUnits), 200);
      });
      addTearDown(client.close);
      final result = await ranker.raceFastestPlayable([
        hung,
        empty,
        fast,
      ], client: client);
      expect(result, same(fast));
      await cancelled.future.timeout(const Duration(seconds: 1));
      await body.close();
    },
  );

  test('timing out a race stops all hanging bodies', () async {
    final responses = <StreamController<List<int>>>[];
    final client = MockClient.streaming((request, _) async {
      final body = StreamController<List<int>>();
      responses.add(body);
      return http.StreamedResponse(body.stream, 200);
    });
    addTearDown(client.close);
    expect(
      await LocalRouteRanker().raceFastestPlayable(
        [
          _line(id: 'a', url: 'https://a.test/a.m3u8'),
          _line(id: 'b', url: 'https://b.test/a.m3u8'),
        ],
        client: client,
        timeout: const Duration(milliseconds: 100),
      ),
      isNull,
    );
    await Future<void>.delayed(Duration.zero);
    expect(responses, hasLength(2));
    expect(responses.every((body) => !body.hasListener), isTrue);
    for (final body in responses) {
      await body.close();
    }
  });

  test(
    'classifies high-speed object-store CDNs and curated anime sites as clean',
    () {
      final ranker = LocalRouteRanker();
      final xhs = _line(
        id: 'cyx-8',
        providerId: 'cyx-8',
        providerName: 'cyx-8',
        url: 'https://picasso-static.xiaohongshu.com/file/abc/index.m3u8',
      );
      final akamai = _line(
        id: 'mh-6',
        providerId: 'mh-6',
        providerName: 'mh-6',
        url: 'https://p16-sg-default.akamaized.net/obj/survey/ep1.txt',
      );
      final byteimg = _line(
        id: 'fi-22',
        providerId: 'fi-22',
        providerName: 'fi-22',
        url: 'https://p6-imcloud.byteimg.com/tos-cn/ep1.image',
      );
      final curated = _line(
        id: 'aniwatch',
        providerId: 'managed:curated:1',
        providerName: 'AniWatch',
        url: 'https://www.aniwatch.top/ep1.m3u8',
      );
      final resource = _line(
        id: 'maccms',
        providerId: 'aggregate.maccms',
        providerName: '豪华资源',
        url: 'https://media.example/ep1.m3u8',
      );

      for (final fast in [xhs, akamai, byteimg]) {
        expect(ranker.cleanlinessTierOf(fast), RouteCleanlinessTier.clean);
        expect(LocalRouteRanker.isHighSpeedObjectStoreLine(fast), isTrue);
      }
      expect(ranker.cleanlinessTierOf(curated), RouteCleanlinessTier.clean);
      expect(LocalRouteRanker.isHighSpeedObjectStoreLine(curated), isFalse);
      expect(
        ranker.cleanlinessTierOf(resource),
        RouteCleanlinessTier.cleanable,
      );
    },
  );

  test(
    'detects burned-in ad and promotion hosts wrapped inside /api/v3/playlist tokens',
    () {
      final ranker = LocalRouteRanker();
      String signedPlaylistUrl(String upstream) {
        final payload = base64Url
            .encode(utf8.encode(jsonEncode({'u': upstream, 'e': 1798080082.8})))
            .replaceAll('=', '');
        return 'https://api.zeluna.top/api/v3/playlist/$payload.taXkeYbihf5VRgWeWj_Sw79t4C7Vz3EIeZg0HdyAMfw';
      }

      final wrappedModu = _line(
        id: 'wrapped-modu',
        providerId: 'yinghua2',
        providerName: 'yinghua2',
        url: signedPlaylistUrl('https://play.modujx10.com/2026/index.m3u8'),
      );
      final wrappedYzzy = _line(
        id: 'wrapped-yzzy',
        providerId: '1080zyk优质资源库',
        providerName: '1080zyk优质资源库',
        url: signedPlaylistUrl(
          'https://svip.yzzy-play22.online/2026/index.m3u8',
        ),
      );
      final wrappedRy = _line(
        id: 'wrapped-ry',
        providerId: 'crawler:ry',
        providerName: '如意',
        url: signedPlaylistUrl('https://cdn4.ryplay4.com/2026/index.m3u8'),
      );
      final wrappedClean = _line(
        id: 'wrapped-clean',
        providerId: 'yinghua2',
        providerName: 'yinghua2',
        url: signedPlaylistUrl('https://p6-imcloud.byteimg.com/ep1/index.m3u8'),
      );

      expect(ranker.adRisk(wrappedModu), RouteAdRisk.burnedIn);
      expect(ranker.manualOnly(wrappedModu), isTrue);
      expect(
        ranker.cleanlinessTierOf(wrappedModu),
        RouteCleanlinessTier.adHeavy,
      );
      expect(ranker.adRisk(wrappedYzzy), RouteAdRisk.burnedIn);
      expect(ranker.manualOnly(wrappedYzzy), isTrue);
      expect(ranker.adRisk(wrappedRy), RouteAdRisk.promotion);
      expect(ranker.adRisk(wrappedClean), RouteAdRisk.unknown);
      expect(ranker.manualOnly(wrappedClean), isFalse);
    },
  );

  test('expanded direct CDN hosts rank ahead of overseas only by domain', () {
    final ranker = LocalRouteRanker();
    PlaybackLine route(String host) =>
        _line(id: host, providerId: 'direct', url: 'https://$host/video.mp4');
    final overseas = ranker.networkPriorityTierOf(route('edge.akamaized.net'));
    for (final host in [
      'toutiao50.com',
      'volccdn.com',
      'volces.com',
      'douyinvod.com',
      'pstatp.com',
      'alicdn.com',
      'telecomjs.com',
      'qcloudcdn.com',
      'myhuaweicloud.com',
      'qiniucdn.com',
      'hdslb.com',
      'bilivideo.com',
      'bilivideo.cn',
    ]) {
      expect(
        ranker.networkPriorityTierOf(route('edge.$host')),
        lessThan(overseas),
        reason: host,
      );
      expect(
        LocalRouteRanker.isDomesticDirectCdnLine(route('not-$host')),
        isFalse,
      );
    }
  });

  test('wrapped playlists retain risk through the server token limit', () {
    final ranker = LocalRouteRanker();
    PlaybackLine wrapped(String host, int bytes) {
      final prefix = 'https://$host/episode.m3u8?q=';
      String encode(String url) => jsonEncode({'u': url, 'e': 2000000000.123});
      final body = encode(prefix + 'a' * (bytes - encode(prefix).length));
      final payload = base64Url.encode(utf8.encode(body)).replaceAll('=', '');
      return _line(
        id: 'wrapped-$bytes',
        url: 'https://gateway.test/api/v3/playlist/$payload.${'z' * 43}',
        serverVerified: true,
      );
    }

    // Unpadded base64url sizes 2047, 2048, 2050 and 4052. The final
    // signature and separator add 44 characters to the server limit.
    for (final bytes in [1535, 1536, 1537, 3039]) {
      final risk = wrapped('play.modujx12.test', bytes);
      expect(ranker.adRisk(risk), RouteAdRisk.burnedIn, reason: '$bytes');
      expect(ranker.manualOnly(risk), isTrue);
      expect(ranker.manualOnly(wrapped('cdn.example.com', bytes)), isFalse);
    }
    expect(ranker.manualOnly(wrapped('cdn.example.com', 3040)), isTrue);
    final malformed = _line(
      id: 'malformed',
      url: 'https://gateway.test/api/v3/playlist/eyJinvalid.${'z' * 43}',
    );
    expect(ranker.manualOnly(malformed), isTrue);
    expect(ranker.isAdDemoted(malformed), isFalse);
  });

  test(
    'allows burned-in fallback only for live-action TV series and movies, never anime',
    () {
      final ranker = LocalRouteRanker();
      AnimeSubject subject({
        required int id,
        required String source,
        String platform = 'TV',
        List<AnimeTag> tags = const [],
      }) => AnimeSubject(
        id: id,
        title: 'Title $id',
        originalTitle: 'Title $id',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2024-01-01',
        platform: platform,
        language: 'zh',
        region: '中国',
        status: '',
        categories: const [],
        tags: tags,
        totalEpisodes: 12,
        ratingScore: 8.0,
        ratingTotal: 100,
        source: source,
      );

      final bangumiAnime = subject(id: 400602, source: 'bangumi');
      final tmdbAnimatedTv = subject(
        id: 241535,
        source: 'tmdb:tv',
        tags: const [AnimeTag(name: '动画', count: 1)],
      );
      final liveActionTv = subject(id: 95842, source: 'tmdb:tv');
      final movie = subject(id: 693134, source: 'tmdb:movie', platform: '电影');

      expect(LocalRouteRanker.allowsBurnedInFallbackFor(bangumiAnime), isFalse);
      expect(
        LocalRouteRanker.allowsBurnedInFallbackFor(tmdbAnimatedTv),
        isFalse,
      );
      expect(LocalRouteRanker.allowsBurnedInFallbackFor(liveActionTv), isTrue);
      expect(LocalRouteRanker.allowsBurnedInFallbackFor(movie), isTrue);

      final burnedIn = _line(
        id: 'modu',
        providerId: '魔都',
        url: 'https://play.modujx16.com/2026/index.m3u8',
      );
      expect(ranker.manualOnly(burnedIn), isTrue);
      expect(ranker.manualOnly(burnedIn, allowBurnedInFallback: false), isTrue);
      expect(ranker.manualOnly(burnedIn, allowBurnedInFallback: true), isFalse);

      // Explicit viewer ad reports always stay manual-only even for TV/movies.
      ranker.markLineAsAd(burnedIn);
      expect(ranker.manualOnly(burnedIn, allowBurnedInFallback: true), isTrue);
    },
  );
}
