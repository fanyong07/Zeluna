import 'dart:convert';

import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_route_order.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _subject = AnimeSubject(
  id: 400602,
  title: '葬送的芙莉莲',
  originalTitle: '',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2023',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 28,
);

Map<String, Object> _row(
  String tag, {
  int size = 98290498,
  double duration = 1560.055,
  int latency = 4,
  bool extra = true,
  bool estimated = false,
}) => {
  'source': tag,
  'tag': tag,
  'catalog_source': '聚合线路',
  'provider_id': tag,
  'provider_name': tag,
  'line_id': 'route:$tag',
  if (extra) 'origin_kind': 'anime_mirror',
  'url': 'https://static.yximgs.com/m/$tag.mp4',
  'format': 'mp4',
  'available': true,
  'status': 'server_verified',
  'size_bytes': size,
  'duration_seconds': duration,
  'size_estimated': estimated,
  'startup_latency_ms': latency,
};

Future<List<PlaybackLine>> _read(
  List<Map<String, Object>> rows, {
  int episode = 1,
  AnimeSubject subject = _subject,
}) async {
  final repo = ZelunaBackendPlaybackRepository(
    baseUrl: 'https://backend.example.com',
    client: MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(jsonEncode(rows)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    ),
  );
  addTearDown(repo.dispose);
  return repo.linesForEpisodeMode(
    subject,
    AnimeEpisode(
      id: 7000 + episode,
      subjectId: subject.id,
      number: episode,
      title: '第$episode集',
      airdate: null,
      duration: '',
      description: '',
    ),
    expandAll: true,
  );
}

PlaybackLine _copy(
  String name,
  String host, {
  int episode = 1,
  int ms = 60,
  double seconds = 1560,
  bool checked = true,
  bool hls = false,
  bool feature = false,
  String tag = '源A',
}) => PlaybackLine(
  id: name,
  episodeId: episode,
  providerId: 'crawler.anich',
  providerName: tag,
  sourceName: tag,
  title: '正片',
  quality: '1080P',
  format: hls ? 'hls' : 'mp4',
  url: 'https://$host.byteimg.com/$name.${hls ? 'm3u8' : 'mp4'}',
  available: true,
  serverVerified: true,
  clientVerified: checked,
  animeMirror: true,
  animeEpisodeMirror: !feature,
  animeFeatureMirror: feature,
  vodSeconds: seconds,
  sizeBytes: 340000000,
  latency: Duration(milliseconds: ms),
  startupProfile: hls
      ? PlaybackStartupProfile.hls
      : PlaybackStartupProfile.mp4FastStart,
);

void main() {
  final ranker = LocalRouteRanker.instance;
  tearDown(ranker.resetForTesting);

  test(
    'a fresh startup mirror must still pass every admission check',
    () async {
      Map<String, Object> hd(int id) => _row('mi-$id', latency: 60)
        ..['quality'] = '1080P'
        ..['startup_profile'] = 'mp4_faststart';
      final rows = await _read([
        hd(1),
        hd(2)..['video_height'] = 480,
        hd(3)..['cache_state'] = 'stale',
        hd(4)..['size_estimated'] = true,
        hd(5)..['startup_latency_ms'] = 1500,
        hd(6)..['is_live'] = true,
        hd(7)..['startup_profile'] = 'mp4_tail_moov',
        hd(8)..['headers'] = {'Referer': 'https://example.org/'},
      ]);
      expect(rows, hasLength(8));
      expect(rows.where(ranker.canJoinAnimeStartup).map((l) => l.providerId), [
        'mi-1',
      ]);
      final fresh = rows.firstWhere((l) => l.providerId == 'mi-1');
      expect(
        ranker.canJoinAnimeStartup(
          fresh.withEvidence(captionEvidence: RouteAdRisk.burnedIn),
        ),
        isFalse,
      );
      ranker.recordInterruption(fresh);
      expect(ranker.canJoinAnimeStartup(fresh), isFalse);
    },
  );

  test(
    'in a stable tier choose known HD over an unlabelled or measured SD anime copy',
    () async {
      final lines = await _read([
        _row('ek-20', size: 68000000, latency: 1),
        _row('mk-25-2', size: 99000000, latency: 2)
          ..['quality'] = '1080P'
          ..['video_height'] = 480,
        _row('mi-2', size: 380000000, latency: 40)..['quality'] = '1080P',
        _row('jk-11', size: 550000000, latency: 65)..['quality'] = '4K',
      ]);
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      final hd = lines.singleWhere((l) => l.providerId == 'mi-2');
      expect(rankPlaybackLinesForStartup(lines).first, same(hd));
      expect(c.preferredPlayableLine(lines), same(hd));
      expect(
        c.nextPlayableLine(currentLine: lines.first, lines: lines),
        same(hd),
      );
      expect(ranker.firstReady(lines), same(hd));
      expect(c.preferredPlayableLine([lines[1]]), same(lines[1]));
      c.onAnimeStall(hd);
      expect(c.preferredPlayableLine([hd, lines[1]]), same(lines[1]));
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'platform': '剧场版',
      });
      final film = await _read([
        _row('ek-20', size: 68000000, latency: 1),
        _row('mi-2', size: 380000000, latency: 40)..['quality'] = '1080P',
      ], subject: movie);
      expect(rankPlaybackLinesForStartup(film).first, same(film.last));
    },
  );

  test(
    'quick and expanded copies use one route even with generic catalogue metadata',
    () async {
      for (final tag in ['源C-4', 'mk-24-2']) {
        final row = _row(tag, extra: tag.startsWith('mk'));
        final quick = (await _read([row])).single;
        final full = (await _read([
          {...row, 'source_name': '聚合线路'},
        ])).single;
        expect(mergePlaybackLines([quick, full]), hasLength(1));
        final verified = quick.withEvidence(outcome: ClientProbeOutcome.passed);
        final merged = mergePlaybackLineSnapshot(
          currentLines: [verified],
          snapshotLines: [full],
        );
        expect(merged, hasLength(1));
        expect(merged.single.clientVerified, isTrue);
        expect(
          playbackLineProviderLabel(merged.single),
          playbackLineProviderLabel(full),
        );
        final peers = await _read([
          {
            ...row,
            'source_name': '聚合线路',
            'url': 'https://static.yximgs.com/m/other.mp4',
            'quality': '2160P',
          },
          {
            ...row,
            'source_name': '聚合线路',
            'headers': {'Referer': 'https://other.example.org/'},
          },
        ]);
        expect(mergePlaybackLines([quick, ...peers]), hasLength(3));
      }
    },
  );

  test(
    'an interrupted request cools down across aliases, never the whole CDN',
    () async {
      var now = DateTime.utc(2026);
      final local = LocalRouteRanker(now: () => now);
      final media = _row('mk-24-2', size: 440000000);
      final lines = await _read([
        media,
        _row('mk-24-3', size: 440000000)..['url'] = media['url']!,
        _row('wk-20', size: 440000000)
          ..['url'] = media['url']!
          ..['headers'] = {'Referer': 'https://other.example.org/'},
        _row('mi-5-2', size: 440000000),
      ]);
      final original = lines.first;
      local.recordAnimeRun(original, stalled: true);
      expect(lines.map(local.avoidForAutoplay), [true, true, false, false]);
      local.recordAnimeRun(original, stalled: false);
      expect(local.avoidForAutoplay(original), isTrue);
      now = now.add(const Duration(minutes: 5));
      expect(local.avoidForAutoplay(original), isFalse);
      local.recordAnimeRun(original, stalled: false);
      expect(local.firstReady(lines.reversed), same(lines[1]));
      local.recordInterruption(original);
      now = now.add(const Duration(minutes: 6));
      expect(local.firstReady(lines.reversed), same(lines.last));
    },
  );

  test(
    'only a confirmed feature mirror expands a bare raw provider identifier',
    () async {
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'platform': '剧场版',
      });
      for (final (id, label) in [
        ('mk', '源E'),
        ('mi-6-2', '源F-6-2'),
        ('mh-7', '源G-7'),
        ('ys-2', '源AA-2'),
        ('yw-12-5', '源AB-12-5'),
      ]) {
        final row = _row(id)
          ..remove('tag')
          ..remove('provider_name')
          ..['source'] = 'catalogue';
        final line = (await _read([row], subject: movie)).single;
        expect(line.providerId, id);
        expect(line.animeFeatureMirror, isTrue);
        expect(playbackLineProviderLabel(line), label);
        final unknown = (await _read([
          {...row, 'catalog_source': 'other'},
        ], subject: movie)).single;
        final legacy = (await _read([
          {...row, 'origin_kind': 'other'},
        ], subject: movie)).single;
        expect(playbackLineProviderLabel(legacy), isNot(label));
        expect(unknown.animeFeatureMirror, isFalse);
        expect(playbackLineProviderLabel(unknown), isNot(label));
      }
    },
  );

  test(
    'animated features learn independently of TV and live action sessions',
    () async {
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'platform': '剧场版',
      });
      final movieLine = (await _read([_row('mi-6-2')], subject: movie)).single;
      expect(playbackLineProviderLabel(movieLine), '源F-6-2');
      expect(movieLine.providerId, 'mi-6-2');
      expect(movieLine.sourceName, 'mi-6-2');
      expect(movieLine.animeStationPromotion, isFalse);
      expect(movieLine.animeFeatureMirror, isTrue);
      expect(movieLine.animeEpisodeMirror, isFalse);
      final baseline = ranker.continuityOrder(movieLine);
      for (final c in [
        PlaybackLineController(),
        PlaybackLineController(allowBurnedInFallback: true),
        PlaybackLineController(catalogMovie: true, allowBurnedInFallback: true),
      ]) {
        addTearDown(c.dispose);
        c.onFirstFrame(movieLine, Duration.zero);
        for (int i = 1; i <= 12; i++) {
          c.onProgress(movieLine, Duration(seconds: i));
        }
        expect(ranker.continuityOrder(movieLine), baseline);
        c.onAnimeStall(movieLine);
        expect(ranker.avoidForAutoplay(movieLine), isFalse);
      }
      // The same request can appear under a separate catalogue category.
      // A movie must not inherit the TV episode's recent playback result.
      final tv = (await _read([_row('mi-6-2')])).single;
      expect(movieLine.episodeId, tv.episodeId);
      expect(movieLine.url, tv.url);
      ranker.recordAnimeRun(tv, stalled: true);
      expect(ranker.recentlyInterrupted(tv), isTrue);
      expect(ranker.recentlyInterrupted(movieLine), isFalse);
      expect(ranker.continuityOrder(movieLine), baseline);
      final film = PlaybackLineController(catalogMovie: true);
      addTearDown(film.dispose);
      film.onFirstFrame(movieLine, Duration.zero);
      for (var i = 1; i <= 10; i++) {
        film.onProgress(movieLine, Duration(seconds: i));
      }
      expect(ranker.continuityOrder(movieLine), lessThan(baseline));
      expect(ranker.recentlyInterrupted(tv), isTrue);
      film.onAnimeStall(movieLine);
      expect(ranker.recentlyInterrupted(movieLine), isTrue);
    },
  );

  test(
    'warmup and initial recovery spread equally safe routes across hosts',
    () {
      for (final feature in [false, true]) {
        final c = PlaybackLineController(catalogMovie: feature);
        addTearDown(c.dispose);
        final playing = _copy('a', 'a', feature: feature);
        final sibling = _copy('a2', 'A', feature: feature, ms: 25);
        final independent = _copy('b', 'b', feature: feature);
        final rows = [playing, sibling, independent];
        expect(c.preparedRoutes(rows, 1), [playing, independent]);
        expect(
          c.nextPlayableLine(currentLine: playing, lines: rows, starting: true),
          same(independent),
        );
        expect(c.preparedRoutes([playing, sibling], 1), [playing, sibling]);
        expect(c.preferredPlayableLine(rows), same(sibling));
      }
    },
  );

  test(
    'two host failures prefer a fresh host without banning sibling copies',
    () {
      const duration = Duration(seconds: 1560);
      for (final hls in [false, true]) {
        final c = PlaybackLineController();
        addTearDown(c.dispose);
        final a = _copy('a1', 'a', hls: hls);
        final a2 = _copy('a2', 'a', tag: '源A-2', hls: hls, ms: 25);
        final b = _copy('b1', 'b', tag: '源B', hls: hls);
        final b2 = _copy('b2', 'b', tag: '源B-2', hls: hls, ms: 30);
        final other = _copy('c', 'c', tag: '源C', hls: hls);
        PlaybackLine? reserve(List<PlaybackLine> rows) => c.nextPlayableLine(
          currentLine: b,
          currentDuration: duration,
          lines: rows,
          automaticReserve: true,
        );
        // The interrupted source cools down. Its sibling on the same CDN
        // stays healthy and is deferred only by the episode's host history.
        ranker
          ..recordInterruption(a)
          ..recordInterruption(b);
        expect(ranker.recentlyInterrupted(a), isTrue);
        expect(ranker.recentlyInterrupted(b), isTrue);
        expect(ranker.recentlyInterrupted(a2), isFalse);
        expect(ranker.recentlyInterrupted(b2), isFalse);
        expect(reserve([a2, other]), same(a2));
        c
          ..noteAnimeHostFailure(a)
          ..markFailure(a, definitive: true)
          ..noteAnimeHostFailure(b)
          ..markFailure(b, definitive: true);
        expect(reserve([a, b2, a2, other]), same(other));
        expect(reserve([a, b2, a2]), same(a2));
        expect(reserve([b2]), same(b2));
        expect(c.hasFailed(a2), isFalse);
        expect(c.manualOnly(a2), isFalse);
        c.clearAnimeHostFailures();
        expect(reserve([a, a2, other]), same(a2));
        expect(c.hasFailed(a), isTrue);
        c.noteAnimeHostFailure(a);
        expect(reserve([a2, other]), same(other));
        c.clearFailures();
        expect(reserve([a2, other]), same(a2));
        expect(c.hasFailed(a), isFalse);
        ranker.invalidateAnimeNetwork();
      }
    },
  );

  test(
    'a different host cannot promote stale, risky or incompatible media',
    () {
      final playing = _copy('now', 'a');
      final sibling = _copy('sibling', 'a', ms: 100);
      final other = _copy('peer', 'b', tag: '源B');
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      PlaybackLine? spare(List<PlaybackLine> lines) => c.nextPlayableLine(
        currentLine: playing,
        currentDuration: const Duration(seconds: 1560),
        automaticReserve: true,
        lines: lines,
      );
      for (final invalid in [
        _copy('wrong', 'b', episode: 2),
        _copy('movie', 'b', feature: true),
        other.withEvidence(episodeFound: false),
        other.withEvidence(matched: false),
        other.withEvidence(isLive: true),
        other.withEvidence(expiresAt: DateTime.utc(2000)),
        other.withEvidence(captionEvidence: RouteAdRisk.burnedIn),
        other.withEvidence(
          diagnosticStatus: PlaybackDiscoveryStatus.sourceDisabled,
        ),
        other.withEvidence(outcome: ClientProbeOutcome.rejected),
      ]) {
        expect(spare([invalid]), isNull, reason: invalid.id);
        expect(spare([invalid, sibling]), same(sibling));
      }
      final pending = _copy('server', 'b', checked: false);
      final shorter = _copy('short', 'b', seconds: 1500);
      expect(spare([shorter]), isNull);
      expect(c.preferredPlayableLine([shorter]), same(shorter));
      expect(spare([pending, shorter, sibling]), same(sibling));
      expect(c.preparedRoutes([playing, pending, sibling], 1), [
        playing,
        sibling,
      ]);
      final sameSource = _copy('other-file', 'c', tag: '源B');
      expect(spare([other, sibling]), same(other));
      c.reportAd(other);
      // Reporting follows a source tag across hosts. An independent source
      // on the current host is still an eligible fallback.
      expect(spare([sameSource]), isNull);
      expect(spare([sameSource, sibling]), same(sibling));
      expect(spare([other, sibling]), same(sibling));
    },
  );

  test(
    'a host failure defers automatic memory but not a safe explicit choice',
    () {
      final failed = _copy('a1', 'a');
      final remembered = _copy('a2', 'a', tag: '源B');
      final current = _copy('b', 'b');
      final independent = _copy('c', 'c');
      final rows = [remembered, independent];
      var choice = AnimeRouteChoice(remembered: remembered);
      final c = PlaybackLineController(
        animeOrder: () => AnimeRouteOrder(
          episodeId: 1,
          catalogKey: 'bangumi:1',
          choice: choice,
        ),
      );
      addTearDown(c.dispose);
      PlaybackLine? next() => c.nextPlayableLine(
        currentLine: current,
        currentDuration: const Duration(seconds: 1560),
        lines: rows,
      );
      expect(next(), same(remembered));
      c.noteAnimeHostFailure(failed);
      expect(next(), same(independent));
      expect(c.preferredPlayableLine(rows), same(remembered));
      choice = AnimeRouteChoice(pinned: remembered);
      expect(next(), same(remembered));
      c.markFailure(remembered, definitive: true);
      expect(next(), same(independent));
    },
  );

  test('after ten seconds a working copy clears only its own host penalty', () {
    final c = PlaybackLineController();
    addTearDown(c.dispose);
    final a = _copy('a1', 'a');
    final restored = _copy('a2', 'a');
    final b = _copy('b1', 'b');
    final third = _copy('c', 'c');
    PlaybackLine? next() => c.nextPlayableLine(
      currentLine: b,
      lines: [restored, third],
      currentDuration: const Duration(seconds: 1560),
    );
    c
      ..noteAnimeHostFailure(a)
      ..onFirstFrame(restored, Duration.zero);
    for (var i = 1; i <= 9; i++) {
      c.onProgress(restored, Duration(seconds: i));
    }
    expect(next(), same(third));
    c.onProgress(restored, const Duration(seconds: 10));
    // Forget per-request performance. The host hint is player-local.
    ranker.resetForTesting();
    expect(next(), same(restored));
  });

  test(
    'after a fault prefer a checked fast copy of the same cut on another host',
    () async {
      Map<String, Object> mirror(String tag, {double seconds = 1560}) =>
          _row(tag, duration: seconds, latency: 115)
            ..['quality'] = '1080P'
            ..['startup_profile'] = 'mp4_faststart';
      final rows = await _read([
        mirror('mi-9'),
        _row('源A', extra: false, duration: 1560, latency: 1700)
          ..['format'] = 'hls'
          ..['quality'] = '1080P'
          ..['startup_profile'] = 'hls'
          ..['url'] = 'https://v.byteimg.com/a.m3u8',
        mirror('mi-5'),
        mirror('mk-24')..['url'] = 'https://p6-imcloud.byteimg.com/other.mp4',
        mirror('mi-7', seconds: 1470),
      ]);
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final checked = rows
          .map((row) => row.withEvidence(outcome: ClientProbeOutcome.passed))
          .toList();
      PlaybackLine? spare(List<PlaybackLine> candidates) =>
          controller.nextPlayableLine(
            currentLine: checked.first,
            lines: candidates,
            currentDuration: const Duration(seconds: 1560),
          );
      expect(spare(checked), same(checked[3]));
      expect(spare([checked[1], rows[3]]), same(checked[1]));
      expect(spare([checked[1], checked[4]]), same(checked[1]));
      expect(
        spare([
          checked[1],
          checked[3].withEvidence(captionEvidence: RouteAdRisk.burnedIn),
        ]),
        same(checked[1]),
      );
      expect(spare([checked[1], checked[2]]), same(checked[2]));
      ranker.recordInterruption(checked[3]);
      expect(spare(checked), same(checked[2]));
    },
  );

  test(
    'anime recovery prefers a matching runtime and keeps the shorter cut selectable',
    () async {
      final rows = await _read([
        _row('源C', duration: 1470.147, extra: false),
        _row('源D', duration: 1440.148, extra: false),
        _row('mk-3', duration: 1461, size: 300000000),
        _row('mi-6', duration: 1470.101, size: 381335212),
      ], episode: 3);
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      const duration = Duration(milliseconds: 1470147);
      expect(
        c.nextPlayableLine(
          currentLine: rows.first,
          lines: rows,
          currentDuration: duration,
        ),
        same(rows.last),
      );
      expect(
        c.acceptsReserveCheck(rows[1], rows[1], duration: duration),
        isFalse,
      );
      expect(c.manualOnly(rows[1]), isFalse);
      expect(c.preferredPlayableLine([rows[1]]), same(rows[1]));
      // A refreshed panel may have no duration for a previously opened row.
      final refreshed = (await _read([
        _row('源D', extra: false)..remove('duration_seconds'),
      ], episode: 3)).single;
      expect(c.differentPlaybackEdit(duration, refreshed), isFalse);
      c.rememberDecodedLine(
        rows[1],
        duration: const Duration(milliseconds: 1440148),
      );
      expect(c.differentPlaybackEdit(duration, refreshed), isTrue);
      final replaced = (await _read([
        _row('源D', extra: false)
          ..remove('duration_seconds')
          ..['url'] = 'https://static.yximgs.com/m/replaced.mp4',
      ], episode: 3)).single;
      expect(c.differentPlaybackEdit(duration, replaced), isFalse);
      c.clearFailures();
      expect(c.differentPlaybackEdit(duration, refreshed), isFalse);
      final movie = AnimeSubject.fromJson({
        ..._subject.toJson(),
        'platform': '剧场版',
      });
      final film = (await _read([
        _row('源D', duration: 1440.148, extra: false),
      ], subject: movie)).single;
      final filmController = PlaybackLineController(catalogMovie: true);
      addTearDown(filmController.dispose);
      expect(
        filmController.acceptsReserveCheck(film, film, duration: duration),
        isTrue,
      );
    },
  );

  test(
    'reviewed metadata survives the same MP4 probe but not a changed rendition',
    () async {
      final row = (await _read([_row('mk-25')])).single;
      expect(
        row
            .withEvidence(
              outcome: ClientProbeOutcome.passed,
              vodSeconds: 1560.056,
            )
            .animeStationPromotion,
        isTrue,
      );
      for (final changed in [
        row.withEvidence(sizeBytes: 123000000),
        row.withEvidence(sizeEstimated: true),
        row.withEvidence(vodSeconds: 1560.1),
        row.withEvidence(replaceRendition: true),
        row.withEvidence(format: 'hls'),
        row.withEvidence(isLive: true),
      ]) {
        expect(changed.animeStationPromotion, isFalse);
      }
    },
  );

  test(
    'reviewed HD promotion accepts both recorded MP4 clocks but not the gap between them',
    () async {
      for (final (episode, bytes, header, decoded) in [
        (1, 407450571, 1560.056, 1560.102),
        (3, 381335212, 1470.101, 1470.147),
      ]) {
        final rows = await _read([
          _row('mi-6', size: bytes, duration: header),
          _row('mi-6-2', size: bytes, duration: decoded),
          _row('mi-6-3', size: bytes, duration: header + .023),
          _row('mi-6-4', size: bytes + 1, duration: header),
        ], episode: episode);
        expect(rows.map((r) => r.animeStationPromotion), [
          true,
          true,
          false,
          false,
        ]);
        expect(
          rows.first.withEvidence(vodSeconds: decoded).animeStationPromotion,
          isTrue,
        );
        expect(
          rows[1].withEvidence(vodSeconds: header).animeStationPromotion,
          isTrue,
        );
        expect(
          rows.first
              .withEvidence(vodSeconds: header + .023)
              .animeStationPromotion,
          isFalse,
        );
        expect(ranker.manualOnly(rows.first), isFalse);
      }
    },
  );

  test(
    'station credit only breaks ties and never blocks a working anime line',
    () async {
      final all = await _read([
        _row('mi-6-2'),
        _row('mk-25'),
        _row('源A-3', extra: false),
        _row('mk-25-2', size: 98290600, latency: 250),
      ]);
      final clean = all.singleWhere((l) => l.providerId == 'mk-25-2');
      final ads = all.where((l) => l != clean);
      expect(
        ads.map((line) => line.animeStationPromotion),
        everyElement(isTrue),
      );
      expect(ads.map(ranker.avoidForAutoplay), everyElement(isFalse));
      expect(ranker.adRisk(clean), RouteAdRisk.unknown);
      expect(rankPlaybackLinesForStartup(all).first, same(clean));
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      expect(c.preferredPlayableLine(all), same(clean));
      expect(
        c.nextPlayableLine(currentLine: ads.first, lines: all),
        same(clean),
      );
      expect(
        c.nextPlayableLine(
          currentLine: clean,
          lines: all,
          automaticReserve: true,
        ),
        isNotNull,
      );
      expect(
        c.nextPlayableLine(currentLine: clean, lines: all, excludeAds: true),
        isNull,
      );
      ranker.recordInterruption(clean);
      expect(c.preferredPlayableLine(all), isNot(same(clean)));
      c.preferredProviderId = 'mi-6-2';
      expect(c.preferredPlayableLine(all)?.providerId, 'mi-6-2');
      expect(c.preferredPlayableLine(ads.toList()), isNotNull);
      expect(ads.every((l) => l.available && !c.manualOnly(l)), isTrue);
      expect(
        ranker.adRisk(
          ads.first.withEvidence(captionEvidence: RouteAdRisk.burnedIn),
        ),
        RouteAdRisk.burnedIn,
      );
    },
  );

  test(
    'edition evidence needs the right anime, episode, exact bytes and measured MP4 duration',
    () async {
      final rows = [
        _row('mi-6-2', estimated: true),
        _row('mk-25', duration: 1560.3),
        _row('mi-2')..['format'] = 'hls',
        _row('wk-20')..['is_live'] = true,
        _row('yk-27')..['status'] = 'client_probe_required',
        _row('other-1')..['catalog_source'] = 'elsewhere',
      ];
      for (final group in [
        await _read(rows),
        await _read([_row('mi-6-2')], episode: 2),
        await _read(
          [_row('mi-6-2')],
          subject: AnimeSubject.fromJson({..._subject.toJson(), 'id': 400603}),
        ),
      ]) {
        expect(group, isNotEmpty);
        expect(
          group.map((line) => line.animeStationPromotion),
          everyElement(isFalse),
        );
      }
    },
  );

  test(
    'continuous playback beats probe latency, but a real stall or a report overrides it',
    () async {
      final lines = await _read([
        _row('mk-1', size: 98000000),
        _row('mi-6-2', latency: 120),
        _row('wk-5', size: 98100000),
      ]);
      final c = PlaybackLineController();
      addTearDown(c.dispose);
      final stable = lines.singleWhere((l) => l.providerId == 'mi-6-2');
      final fast = lines.first;
      expect(c.preferredPlayableLine(lines), same(fast));
      c.onFirstFrame(stable, Duration.zero);
      c.onProgress(stable, const Duration(minutes: 4));
      expect(c.preferredPlayableLine(lines), same(fast));
      for (int i = 1; i <= 12; i++) {
        c.onProgress(stable, Duration(seconds: 240 + i));
      }
      expect(c.preferredPlayableLine(lines), same(stable));
      expect(ranker.firstReady(lines), same(stable));
      expect(rankPlaybackLinesForStartup(lines).first, same(stable));
      expect(
        c.nextPlayableLine(currentLine: lines.last, lines: lines),
        same(stable),
      );
      final burned = stable.withEvidence(captionEvidence: RouteAdRisk.burnedIn);
      expect(c.manualOnly(burned), isTrue);
      expect(c.preferredPlayableLine([burned, fast]), same(fast));
      c.preferredProviderId = stable.providerId;
      c.onAnimeStall(stable);
      expect(c.preferredPlayableLine(lines), same(fast));
      expect(c.preferredPlayableLine([stable]), same(stable));
      expect(ranker.avoidForAutoplay(stable), isTrue);
      expect(ranker.avoidForAutoplay(fast), isFalse);
      final next = await _read([_row('mi-6-2')], episode: 2);
      expect(ranker.avoidForAutoplay(next.single), isFalse);
      ranker.markLineAsAd(stable);
      expect(c.manualOnly(stable), isTrue);
      expect(c.preferredPlayableLine([stable]), isNull);
    },
  );

  test(
    'all expanded anime families have stable labels independent of inventory order',
    () async {
      const tags = [
        'mk',
        'mi',
        'mh',
        'ec',
        'ek',
        'es',
        'fok',
        'fs',
        'ji',
        'jk',
        'wi',
        'wk',
        'ws',
        'xi',
        'xk',
        'xs',
        'yhi',
        'yhk',
        'yhs',
        'yhw',
        'yi',
        'yk',
        'ys',
        'yw',
      ];
      final rows = await _read([
        for (final tag in tags.reversed) _row('$tag-13-4'),
        _row('fb-19'),
        _row('mk-1', extra: false),
      ]);
      expect(rows, hasLength(26));
      final byId = {for (final line in rows) line.providerId: line};
      for (final (i, tag) in tags.indexed) {
        final line = byId['$tag-13-4']!;
        final code = i < 22
            ? String.fromCharCode(69 + i)
            : ['AA', 'AB'][i - 22];
        expect(playbackLineShortLabel(line), '源$code-13-4');
        expect(playbackLineProviderLabel(line), '源$code-13-4');
        expect(line.sourceName, '$tag-13-4');
      }
      expect(playbackLineProviderLabel(byId['fb-19']!), 'fb-19');
      expect(playbackLineProviderLabel(byId['mk-1']!), 'mk-1');
    },
  );
}
