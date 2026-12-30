import 'dart:convert';

import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/playback/catalog_short_clip.dart';
import 'package:anime/src/playback/live_action_routes.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 7,
  number: 1,
  title: '第1集',
  airdate: null,
  duration: '',
  description: '',
);

AnimeSubject _title({
  required bool film,
  required bool animated,
  String origin = '中国',
}) => AnimeSubject(
  id: 7,
  source: film ? 'tmdb:movie:7' : 'tmdb:tv:7',
  title: '北岸',
  originalTitle: 'North Shore',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2023-01-01',
  platform: film ? '电影' : '电视剧',
  language: '中文',
  region: origin,
  status: '完结',
  categories: animated ? const [AnimeCategory(name: '动画')] : const [],
  tags: const [],
  totalEpisodes: film ? 1 : 12,
);

Future<List<PlaybackLine>> _twoRoutes(
  AnimeSubject subject, {
  Object? count,
}) async {
  final repository = ZelunaBackendPlaybackRepository(
    baseUrl: 'https://backend.example.com',
    client: MockClient(
      (_) async => http.Response(
        jsonEncode([
          for (final id in ['slow', 'fast'])
            {
              'provider_id': id,
              if (id == 'fast' && count != null) 'series_episode_count': count,
              'source_name': id,
              'status': 'server_verified',
              'url': 'https://$id.example.com/1.m3u8',
              'format': 'hls',
              'available': true,
            },
        ]),
        200,
      ),
    ),
  );
  addTearDown(repository.dispose);
  final routes = await repository.linesForEpisode(subject, _episode);
  expect(routes, hasLength(2));
  return [
    for (final line in routes)
      line.withEvidence(
        outcome: ClientProbeOutcome.passed,
        latency: Duration(milliseconds: line.providerId == 'fast' ? 120 : 950),
        captionEvidence: line.providerId == 'fast'
            ? RouteAdRisk.recurringOverlay
            : RouteAdRisk.unknown,
      ),
  ];
}

void main() {
  test(
    'a reviewed cut applies only to the checked episode, request and clock',
    () {
      const key = 'tmdb:tv:7';
      const url = 'https://media.example.com/series/6.m3u8';
      final cut = ReviewedSeriesCut(
        catalogKey: key,
        season: 1,
        number: 6,
        requests: {
          stableDigest(url): (playlistMs: 3888082, decodedMs: 3819815),
        },
      );
      PlaybackLine line({
        String media = url,
        int number = 6,
        int season = 1,
        bool managed = true,
        bool live = false,
        bool verified = true,
        double? seconds = 3888.081721,
      }) => PlaybackLine(
        id: 'checked',
        providerId: 'fixture',
        providerName: 'Fixture',
        title: '第06集',
        quality: 'HD',
        format: 'HLS',
        url: media,
        episodeId: stableInt63(
          stableEpisodeKey(
            subjectKey: key,
            normalizedNumber: 'season:$season:episode:$number',
          ),
        ),
        managedLiveAction: managed,
        clientVerified: verified,
        isLive: live,
        vodSeconds: seconds,
      );
      expect(cut.matches(line(), key), isTrue);
      expect(
        cut.matches(line(seconds: null), key, measuredSeconds: 3819.815),
        isTrue,
      );
      expect(cut.matches(line(), 'tmdb:tv:8'), isFalse);
      expect(cut.matches(line(), 'bangumi:7'), isFalse);
      expect(cut.matches(line(), 'tmdb:movie:7'), isFalse);
      for (final other in [
        line(number: 7),
        line(season: 2),
        line(media: '$url?cut=new'),
        line(managed: false),
        line(live: true),
        line(verified: false),
        line(seconds: 3888.044),
        line(seconds: null),
        line(seconds: double.nan),
      ]) {
        expect(cut.matches(other, key), isFalse);
      }
    },
  );

  final ranker = LocalRouteRanker.instance;
  setUp(ranker.resetForTesting);
  tearDown(ranker.resetForTesting);

  test(
    'a catalogued server recut remains visible but cannot start automatically',
    () async {
      final series = _title(film: false, animated: false);
      for (final (subject, count, conflict) in <(AnimeSubject, Object?, bool)>[
        (series, 18, true),
        (series, 12, false),
        (series, null, false),
        (series, '18', false),
        (series.copyWith(status: '更新中'), 18, false),
        (series.copyWith(totalEpisodes: 0), 18, false),
        (_title(film: false, animated: true), 18, false),
        (_title(film: true, animated: false), 18, false),
      ]) {
        final lines = await _twoRoutes(subject, count: count);
        for (final line in lines) {
          expect(line.available, isTrue);
          expect(
            catalogEditionConflict(
              line,
              movie: subject.platform == '电影',
              catalogKey: 'test',
            ),
            conflict && line.providerId == 'fast',
          );
        }
      }
    },
  );

  test(
    'a half-size release needs a measured double-length chapter to conflict',
    () async {
      final series = _title(
        film: false,
        animated: false,
      ).copyWith(totalEpisodes: 32);
      for (final (count, runtime, seconds, conflict) in [
        (16, '00:35:00', 3824.0, true),
        (16, '00:35:00', 2090.0, false),
        (16, '24:00', 3824.0, false),
        (15, '00:35:00', 3824.0, false),
        (32, '00:35:00', 3824.0, false),
      ]) {
        final lines = await _twoRoutes(series, count: count);
        final line = lines
            .singleWhere((v) => v.providerId == 'fast')
            .withEvidence(catalogRuntime: runtime);
        expect(
          catalogEditionConflict(line, movie: false, catalogKey: 'test'),
          isFalse,
        );
        expect(
          catalogEditionConflict(
            line,
            movie: false,
            catalogKey: 'test',
            measuredSeconds: seconds,
          ),
          conflict,
        );
      }
    },
  );

  test(
    'a partial reply cannot erase an observed series cut on the same episode',
    () async {
      final series = _title(film: false, animated: false);
      Future<PlaybackLine> pick(AnimeSubject subject, {int? count}) async =>
          (await _twoRoutes(
            subject,
            count: count,
          )).singleWhere((v) => v.providerId == 'fast');
      final measured = await pick(series, count: 18);
      final partial = await pick(series);
      final merged = mergePlaybackLineSnapshot(
        currentLines: [measured],
        snapshotLines: [partial],
      ).single;
      expect(
        catalogEditionConflict(merged, movie: false, catalogKey: 'test'),
        isTrue,
      );
      final current = await pick(series, count: 12);
      final updated = mergePlaybackLineSnapshot(
        currentLines: [merged],
        snapshotLines: [current],
      ).single;
      expect(
        catalogEditionConflict(updated, movie: false, catalogKey: 'test'),
        isFalse,
      );
      final animation = await pick(_title(film: false, animated: true));
      final separate = mergePlaybackLineSnapshot(
        currentLines: [merged],
        snapshotLines: [animation],
      ).single;
      expect(separate.seriesEpisodeCounts, isNull);
    },
  );

  final endpoint = 'https://catalog.example.com/api.php/provide/vod';
  final feed = RulePlugin(
    id: 'managed:cinema',
    name: '综合资源',
    version: '1',
    source: RuleSourceKind.tvbox,
    contentType: RuleContentType.movie,
    engine: 'tvbox-json-api',
    updatedAt: DateTime.utc(2026),
    qualityScore: 0,
    tags: const ['ad-risk'],
    baseUrl: endpoint,
    searchUrl: endpoint,
    searchable: true,
    quickSearch: true,
    filterable: false,
    managedInternal: true,
  );

  test(
    'managed on-device verification keeps evidence without an ad penalty',
    () async {
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.host == 'catalog.example.com') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'list': [
                    {
                      'vod_name': '北岸',
                      'vod_year': '2023',
                      'type_name': '剧情片',
                      'vod_play_from': 'first',
                      'vod_play_url': r'正片$https://site.example.com/film.m3u8',
                    },
                  ],
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (request.url.path.endsWith('.m3u8')) {
            return http.Response(
              '#EXTM3U\n#EXTINF:10.0,\nsegment.ts\n#EXT-X-ENDLIST\n',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          final bytes = List<int>.filled(376, 0)
            ..[0] = 0x47
            ..[188] = 0x47;
          return http.Response.bytes(
            bytes,
            206,
            headers: {'content-type': 'video/mp2t'},
          );
        }),
      );
      addTearDown(resolver.clearCaches);
      final first = (await resolver.resolveRule(
        rule: feed,
        subject: _title(film: true, animated: false),
        episode: _episode,
        verifyPlayable: false,
      )).single;
      final checked = await resolver.verifyPlaybackLine(
        line: first,
        forceRefresh: true,
        enrichMetadata: false,
      );
      final shown = mergePlaybackLineSnapshot(
        currentLines: [first],
        snapshotLines: [checked],
      ).single;
      for (final line in [first, checked, shown]) {
        expect(line.available, isTrue);
        expect(line.adFallback, isTrue);
        expect(ranker.avoidForAutoplay(line), isFalse);
      }
    },
  );

  test(
    'a remembered managed video feed in the first wave stays ahead of ad hints',
    () async {
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final feeds = [
        for (var i = 0; i < 8; i++)
          feed.copyWith(
            id: 'managed:$i',
            name: i == 6 ? '红牛资源' : '测试$i',
            baseUrl: 'https://site$i.example.com/api.php/provide/vod',
            searchUrl: 'https://site$i.example.com/api.php/provide/vod',
            groupId: 'movies',
            priority: i == 7 ? 1 : 100,
            tags: i == 6 ? const ['ad-risk'] : const [],
          ),
      ];
      final visited = <String>{};
      final state = RulePluginState(
        installedIds: {for (final f in feeds) f.id},
        enabledIds: {for (final f in feeds.take(7)) f.id},
        approvedPermissionDigests: {
          for (final f in feeds) f.id: f.effectiveManifest.permissionDigest,
        },
        customRules: feeds,
      );
      final repo = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: feeds),
        ruleState: state,
        resolver: RulePlaybackResolver(
          client: MockClient((request) async {
            visited.add(request.url.host);
            return http.Response(
              '{"list":[]}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );
      await repo.linesForEpisodeWithPreferredProvider(
        _title(film: true, animated: false),
        _episode,
        preferredProviderId: feeds[6].id,
      );
      expect(visited, hasLength(7));
      expect(visited, isNot(contains('site7.example.com')));
      expect(visited.first, 'site6.example.com');
    },
  );

  test(
    'a full expanded video search keeps every previously eligible feed',
    () async {
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final feeds = [
        for (var i = 0; i < 25; i++)
          feed.copyWith(
            id: 'managed:film$i',
            name: '影库$i',
            baseUrl: 'https://film$i.example.com/api.php/provide/vod',
            searchUrl: 'https://film$i.example.com/api.php/provide/vod',
            groupId: 'movies',
            priority: i == 24 ? 1 : 100,
            rawConfig: {if (i == 24) 'liveActionOnly': true},
            tags: const [],
          ),
      ];
      final visited = <String>{};
      final repo = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: feeds),
        ruleState: RulePluginState(
          installedIds: {for (final f in feeds) f.id},
          enabledIds: {for (final f in feeds) f.id},
          approvedPermissionDigests: {
            for (final f in feeds) f.id: f.effectiveManifest.permissionDigest,
          },
          customRules: feeds,
        ),
        resolver: RulePlaybackResolver(
          client: MockClient((request) async {
            visited.add(request.url.host);
            return http.Response(
              '{"list":[]}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );
      final subject = _title(film: true, animated: false);
      await repo.lineUpdatesForEpisode(subject, _episode).drain<void>();
      expect(visited, {for (var i = 0; i < 24; i++) 'film$i.example.com'});
      visited.clear();
      await repo.linesForEpisodeWithPreferredProvider(
        subject,
        _episode,
        preferredProviderId: feeds.last.id,
      );
      expect(visited, contains('film24.example.com'));
    },
  );

  Future<List<PlaybackLine>> episodes(
    List<String> groups, {
    AnimeEpisode episode = _episode,
    bool managed = true,
    bool supplement = false,
    String? name,
    String? catalog,
    Map<String, Object?>? Function(Uri)? catalogPage,
    String origin = '中国',
    String? area,
    String? language,
    Object? typeId,
    Map<String, String>? filmTypes,
    String year = '2023',
    String category = '国产剧',
    bool film = false,
    bool animated = false,
    String status = 'Ended',
    String? cachedStatus,
    bool expanded = false,
    int total = 12,
  }) async {
    final subject = _title(film: film, animated: animated, origin: origin)
        .copyWith(
          status: status,
          title: catalog,
          originalTitle: catalog,
          totalEpisodes: total,
        );
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.host == 'catalog.example.com') {
          if (catalog != null && request.url.queryParameters['wd'] != name) {
            return http.Response('{"list": []}', 200);
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(
                catalogPage?.call(request.url) ??
                    {
                      'list': [
                        {
                          'vod_name': name ?? subject.title,
                          'vod_year': year,
                          'vod_area': ?area,
                          'vod_lang': ?language,
                          'type_id': ?typeId,
                          'type_name': category,
                          'vod_play_from': [
                            for (final (i, _) in groups.indexed) 'v$i',
                          ].join(r'$$$'),
                          'vod_play_url': groups.join(r'$$$'),
                        },
                      ],
                    },
              ),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (request.url.path.endsWith('.m3u8')) {
          return http.Response(
            '#EXTM3U\n#EXTINF:10.0,\nsegment.ts\n#EXT-X-ENDLIST\n',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }
        final bytes = List<int>.filled(376, 0)
          ..[0] = 0x47
          ..[188] = 0x47;
        return http.Response.bytes(
          bytes,
          206,
          headers: {'content-type': 'video/mp2t'},
        );
      }),
    );
    addTearDown(resolver.clearCaches);
    final rule = feed.copyWith(
      managedInternal: managed,
      contentType: film ? RuleContentType.movie : RuleContentType.series,
      rawConfig: {
        'liveActionOnly': supplement,
        'liveActionFilmTypes': ?filmTypes,
      },
    );
    if (cachedStatus != null || expanded) {
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final repo = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: RulePluginState(
          installedIds: {rule.id},
          enabledIds: {rule.id},
          approvedPermissionDigests: {
            rule.id: rule.effectiveManifest.permissionDigest,
          },
          customRules: [rule],
        ),
        resolver: resolver,
      );
      Future<List<PlaybackLine>> usable(AnimeSubject item) async {
        final rows = await repo.linesForEpisodeMode(item, episode);
        return rows
            .where((line) => line.available && line.url != null)
            .toList();
      }

      if (expanded) {
        final updates = await repo
            .lineUpdatesForEpisode(subject, episode)
            .toList();
        expect(updates.first.lines.where((line) => line.available), isEmpty);
        return updates.last.lines.where((line) => line.available).toList();
      }
      expect(
        await usable(subject.copyWith(status: cachedStatus)),
        hasLength(1),
      );
      return usable(subject);
    }
    final lines = await resolver.resolveRule(
      rule: rule,
      subject: subject,
      episode: episode,
      verifyPlayable: true,
    );
    return lines.where((line) => line.available && line.url != null).toList();
  }

  String run(int count, {String host = 'edition', bool repeat = false}) => [
    for (var i = 1; i <= count; i++)
      '第$i集\$https://$host.example.com/${repeat && i == 2 ? 1 : i}.m3u8',
  ].join('#');

  test(
    'expanded old feeds retain a different cut for manual selection only',
    () async {
      final result = await episodes([run(18)], expanded: true);
      expect(result, hasLength(1));
      final line = result.single;
      expect(line.url, 'https://edition.example.com/1.m3u8');
      expect(line.seriesEpisodeCounts, (catalog: 12, release: 18));
      expect(
        catalogEditionConflict(line, movie: false, catalogKey: 'test'),
        isTrue,
      );
      expect(
        await episodes([run(18)], expanded: true, supplement: true),
        isEmpty,
      );
    },
  );

  test(
    'a longer re-cut of a completed series cannot win by episode number',
    () async {
      final useful = await episodes([run(18), run(12, host: 'right')]);
      expect(useful, hasLength(2));
      final eligible = useful.where(
        (line) =>
            !catalogEditionConflict(line, movie: false, catalogKey: 'test'),
      );
      expect(eligible.map((line) => line.url), [
        'https://right.example.com/1.m3u8',
      ]);
    },
  );

  test(
    'local complete half seasons need corroborating length evidence',
    () async {
      for (final (group, conflict) in [
        (run(16), true),
        (run(16).replaceFirst('第6集', '第9集'), false),
        (run(16).replaceFirst('/6.m3u8', '/9.m3u8'), false),
        (run(17), false),
      ]) {
        final result = await episodes([group], total: 32);
        final measured = result.single.withEvidence(catalogRuntime: '00:35:00');
        expect(
          catalogEditionConflict(
            measured,
            movie: false,
            catalogKey: 'test',
            measuredSeconds: 3824,
          ),
          conflict,
        );
      }
    },
  );

  test(
    'supplemental feeds require a confirmed work, year and series label',
    () async {
      final eps = [run(12)];
      expect(await episodes(eps, supplement: true), hasLength(1));
      expect(await episodes(eps, supplement: true, year: '2022'), isEmpty);
      expect(await episodes(eps, supplement: true, year: ''), isEmpty);
      expect(await episodes(eps, supplement: true, category: ''), isEmpty);
      expect(await episodes(eps, supplement: true, name: '北岸 第二季'), isEmpty);
      expect(await episodes(eps, supplement: true, category: '短剧'), isEmpty);
      expect(await episodes([run(18)], supplement: true), isEmpty);
      expect(
        await episodes([run(12).replaceFirst('第1集', '')], supplement: true),
        isEmpty,
      );
      expect(await episodes(eps, year: '2022'), hasLength(1));
    },
  );

  test(
    'a completed supplement needs the full unique episode map before use',
    () async {
      for (final group in [
        run(6),
        run(12).replaceFirst('第12集', '第11集'),
        run(12).replaceFirst('/12.m3u8', '/10.m3u8'),
        run(12).replaceFirst('第8集', '第19集'),
      ]) {
        expect(await episodes([group], supplement: true), isEmpty);
      }
      expect(
        await episodes([run(6)], status: 'Returning Series', supplement: true),
        hasLength(1),
      );
      expect(
        await episodes([run(18)], status: 'Returning Series', supplement: true),
        isEmpty,
      );
      expect(
        await episodes([
          run(12).split('#').reversed.join('#'),
        ], supplement: true),
        hasLength(1),
      );
    },
  );

  test(
    'a bare supplement cannot substitute the local number of a later season',
    () async {
      const secondSeason = AnimeEpisode(
        id: 109,
        subjectId: 7,
        number: 9,
        seasonNumber: 2,
        seasonEpisodeNumber: 1,
        title: '第1集',
        airdate: null,
        duration: '',
        description: '',
      );
      Future<List<PlaybackLine>> lookup(int available) => episodes(
        [run(available)],
        episode: secondSeason,
        total: 16,
        supplement: true,
        status: 'Returning Series',
      );
      final exact = (await lookup(9)).single;
      expect(exact.episodeId, secondSeason.id);
      expect(exact.url, endsWith('/9.m3u8'));
      expect(await lookup(8), isEmpty);
    },
  );

  test(
    'a named second season does not turn its own count into a series cut',
    () async {
      const episode = AnimeEpisode(
        id: 109,
        subjectId: 7,
        number: 9,
        title: '第9集',
        airdate: null,
        duration: '',
        description: '',
      );
      final line = (await episodes(
        [],
        episode: episode,
        total: 16,
        origin: 'US',
        catalogPage: (_) => {
          'list': [
            for (final season in [1, 2])
              {
                'vod_name': '北岸 第$season季',
                'type_name': '欧美剧',
                'vod_year': '${2022 + season}',
                'vod_play_url': run(8, host: 'part$season'),
              },
          ],
        },
      )).single;
      expect(line.episodeId, episode.id);
      expect(line.url, endsWith('part2.example.com/1.m3u8'));
      expect(line.seriesEpisodeCounts, isNull);
    },
  );

  test(
    'a completed series cannot inherit the cached partial directory of a sparse card',
    () async {
      final rows = await episodes(
        [run(16)],
        total: 32,
        supplement: true,
        cachedStatus: '',
        status: 'Ended',
      );
      expect(rows, isEmpty);
    },
  );

  test('only a matching parenthesized catalogue year is auxiliary', () async {
    Future<List<PlaybackLine>> check(String title) =>
        episodes([run(12)], supplement: true, catalog: title, name: '北岸');
    expect(await check('北岸（2023）'), hasLength(1));
    expect(await check('北岸 (2023)'), hasLength(1));
    expect(await check('北岸（2022）'), isEmpty);
    expect(await check('北岸2023'), isEmpty);
    expect(await check('北岸（第二季）'), isEmpty);
    expect(await episodes([run(12)], catalog: '北岸（2023）', name: '北岸'), isEmpty);
  });

  test('supplemental film lookups reject an unconfirmed remake', () async {
    const item = [r'正片$https://edition.example.com/feature.m3u8'];
    Future<List<PlaybackLine>> film(String year, String genre) => episodes(
      item,
      film: true,
      year: year,
      category: genre,
      supplement: true,
    );
    expect(await film('2023', '剧情片'), hasLength(1));
    expect(await film('2022', '剧情片'), isEmpty);
    expect(await film('', '剧情片'), isEmpty);
    expect(await film('2023', '动画片'), isEmpty);
    expect(await film('2023', '电视剧'), isEmpty);
  });

  test(
    'a translated title and release year can match unrelated films',
    () async {
      Future<List<PlaybackLine>> regional(
        String origin,
        String area, {
        bool supplement = true,
      }) => episodes(
        [r'正片$https://edition.example.com/feature.m3u8'],
        film: true,
        origin: origin,
        area: area,
        category: '剧情片',
        supplement: supplement,
      );
      expect(await regional('US', '韩国'), isEmpty);
      expect(await regional('FR', '韓國'), isEmpty);
      expect(await regional('KR', '韩国'), hasLength(1));
      expect(await regional('HK', '中国大陆 / 中国香港'), hasLength(1));
      expect(await regional('CN', '大陆'), hasLength(1));
      expect(await regional('US', '韩国', supplement: false), hasLength(1));
    },
  );

  test(
    'region filtering does not hide the next advertised film page',
    () async {
      final result = await episodes(
        [r'正片$https://edition.example.com/target.m3u8'],
        film: true,
        supplement: true,
        origin: 'US',
        area: '美国',
        category: '剧情片',
        catalogPage: (uri) => uri.queryParameters['pg'] == '2'
            ? null
            : {
                'pagecount': 2,
                'list': [
                  {
                    'vod_id': 15,
                    'vod_name': '北岸',
                    'vod_year': '2023',
                    'type_name': '剧情片',
                    'vod_area': '韩国',
                    'vod_play_url':
                        r'正片$https://edition.example.com/another.m3u8',
                  },
                ],
              },
      );
      expect(result.single.url, endsWith('/target.m3u8'));
    },
  );

  test(
    'a conflicting film detail area cannot hide behind the search alias',
    () async {
      Future<List<PlaybackLine>> lookup(
        String detailArea, {
        bool supplement = true,
      }) => episodes(
        const [],
        film: true,
        supplement: supplement,
        origin: 'US',
        catalogPage: (uri) => {
          'list': [
            {
              'vod_id': 15,
              'vod_name': '北岸',
              'vod_year': '2023',
              'type_name': '剧情片',
              if (uri.queryParameters['ids'] == '15') ...{
                'area': detailArea,
                'vod_play_url': r'正片$https://edition.example.com/feature.m3u8',
              } else
                'vod_area': '美国',
            },
          ],
        },
      );
      expect(await lookup('美国'), hasLength(1));
      expect(await lookup('韩国', supplement: false), hasLength(1));
      expect(await lookup('韩国'), isEmpty);
    },
  );

  test('a genre id alone cannot establish that a listing is a film', () async {
    Future<List<PlaybackLine>> lookup(
      Object? id,
      String category, [
      Map<String, String>? types,
    ]) => episodes(
      [r'正片$https://edition.example.com/feature.m3u8'],
      film: true,
      typeId: id,
      category: category,
      filmTypes: types,
      supplement: true,
    );
    const reviewed = {'7': '喜剧', '11': '剧情'};
    expect(await lookup(7, '喜剧'), isEmpty);
    expect(await lookup(7, '喜剧', reviewed), isEmpty);
    expect(await lookup('11', '剧情', reviewed), isEmpty);
    expect(await lookup(11, '喜剧', reviewed), isEmpty);
    expect(await lookup(null, '喜剧', reviewed), isEmpty);
    expect(await lookup('1', '短剧', {'1': '短剧'}), isEmpty);
    expect(await lookup('1', '动画', {'1': '动画'}), isEmpty);
    expect(await lookup('1', '国产剧', {'1': '国产剧'}), isEmpty);
    expect(await lookup('1', '访谈', {'1': '访谈'}), isEmpty);
  });

  test(
    'supplemental films may use a single confirmed audio language as label',
    () async {
      for (final language in ['英语', '日语']) {
        final label = '$language\$https://edition.example.com/feature.m3u8';
        for (final declared in [language, '德语', null]) {
          final lines = await episodes(
            [label],
            film: true,
            total: 1,
            category: '剧情片',
            supplement: true,
            language: declared,
          );
          expect(lines, hasLength(declared == language ? 1 : 0));
        }
        final trailer = await episodes(
          ['$language预告片\$https://edition.example.com/t.m3u8'],
          film: true,
          total: 1,
          category: '剧情片',
          supplement: true,
          language: language,
        );
        expect(trailer, isEmpty);
      }
    },
  );

  test(
    'a supplement cannot present a trailer or one TV chapter as a film',
    () async {
      for (final label in [
        '第01集',
        '预告片',
        '高清预告片',
        '电影解说',
        '花絮',
        '第1部上集',
        '试看',
      ]) {
        expect(
          await episodes(
            ['$label\$https://edition.example.com/feature.m3u8'],
            film: true,
            total: 1,
            category: '剧情片',
            supplement: true,
          ),
          isEmpty,
          reason: label,
        );
      }
    },
  );

  test(
    'a supplement may not advertise the same feature more than once',
    () async {
      const url = r'正片$https://edition.example.com/feature.m3u8';
      final lines = await episodes(
        [url, url, url.replaceFirst('https:', '')],
        film: true,
        total: 1,
        category: '剧情片',
        supplement: true,
      );
      expect(lines, hasLength(1));
    },
  );

  test(
    'different URL spellings cannot duplicate an episode in a new source',
    () async {
      final repeated = run(12, repeat: true).replaceFirst('https:', '');
      expect(await episodes([repeated], supplement: true), isEmpty);
      final separate = run(12).replaceFirst('https:', '');
      expect(await episodes([separate], supplement: true), hasLength(1));
    },
  );

  test(
    'a repeated URL cannot stand in for two distinct numbered episodes',
    () async {
      expect(await episodes([run(12, repeat: true)]), isEmpty);
      expect(await episodes([run(12)]), hasLength(1));
    },
  );

  test(
    'conflicting duplicate labels do not shift or replace an episode',
    () async {
      const other = r'第01集$https://other.example.com/wrong.m3u8';
      const same = r'第01集$https://edition.example.com/1.m3u8';
      const extra = r'第02集$https://other.example.com/two.m3u8';
      expect(await episodes(['${run(11)}#$other']), isEmpty);
      expect(await episodes(['${run(11)}#$same']), hasLength(1));
      expect(await episodes(['${run(11)}#$extra']), hasLength(1));
      expect(await episodes([run(11).split('#').skip(1).join('#')]), isEmpty);
    },
  );

  test(
    'different seasons, extra clips and incomplete metadata stay usable',
    () async {
      for (final group in [
        run(6),
        '${run(12)}#花絮\$https://extra.example.com/more.m3u8',
        run(12).split('#').reversed.join('#'),
      ]) {
        expect(await episodes([group]), hasLength(1));
      }
      expect(
        await episodes([run(18)], status: 'Returning Series'),
        hasLength(1),
      );
      expect(await episodes([run(18)], total: 0), hasLength(1));
      expect(await episodes([run(18)], managed: false), hasLength(1));
      // The existing animation policy rejects this series-only catalogue.
      expect(await episodes([run(18)], animated: true), isEmpty);
    },
  );

  test(
    'animated films use enabled anime rules but keep film matching',
    () async {
      final film = _title(film: true, animated: false);
      final cartoon = _title(film: true, animated: true);
      final series = _title(film: false, animated: false);
      final rules = [
        for (final type in RuleContentType.values)
          feed.copyWith(
            id: 'test:${type.name}',
            name: type.name,
            contentType: type,
            managedInternal: false,
            baseUrl: 'https://${type.name}.example.org/api.php/provide/vod',
            searchUrl: 'https://${type.name}.example.org/api.php/provide/vod',
          ),
      ];
      final seen = <String>{};
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.host == 'media.example.org') {
            if (request.url.path.endsWith('.m3u8')) {
              return http.Response(
                '#EXTM3U\n#EXTINF:10,\nsegment.ts\n#EXT-X-ENDLIST\n',
                200,
                headers: {'content-type': 'application/vnd.apple.mpegurl'},
              );
            }
            return http.Response.bytes(
              List<int>.filled(376, 0)
                ..[0] = 0x47
                ..[188] = 0x47,
              206,
              headers: {'content-type': 'video/mp2t'},
            );
          }
          seen.add(request.url.host);
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'list': [
                  for (final (category, year, label, file) in [
                    ('动漫', '2023', '第1集', 'series'),
                    ('动画片', '2015', '正片', 'older'),
                    ('动画电影', '2023', '正片', 'feature'),
                  ])
                    {
                      'vod_name': '北岸',
                      'vod_year': year,
                      'type_name': category,
                      'vod_play_from': 'first',
                      'vod_play_url':
                          '$label\$https://media.example.org/$file.m3u8',
                    },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(resolver.clearCaches);
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      RulePlaybackSourceRepository repository({bool animeEnabled = true}) =>
          RulePlaybackSourceRepository(
            repository: RulePluginRepository(extraRules: rules),
            ruleState: RulePluginState(
              installedIds: {for (final rule in rules) rule.id},
              enabledIds: {
                for (final rule in rules)
                  if (animeEnabled || rule.contentType != RuleContentType.anime)
                    rule.id,
              },
              approvedPermissionDigests: {
                for (final rule in rules)
                  rule.id: rule.effectiveManifest.permissionDigest,
              },
              customRules: rules,
            ),
            resolver: resolver,
          );
      final repo = repository();
      expect(subjectContentTypeOf(cartoon), SubjectContentType.movie);
      for (final (subject, expected) in [
        (cartoon, RuleContentType.anime),
        (film, RuleContentType.movie),
        (series, RuleContentType.series),
      ]) {
        for (final rule in rules) {
          expect(
            repo.canResolveProvider(subject, providerId: rule.id),
            rule.contentType == expected,
            reason: '$expected ${rule.id}',
          );
        }
      }
      final quick = await repo.linesForEpisodeWithPreferredProvider(
        cartoon,
        _episode,
        preferredProviderId: 'test:movie',
      );
      expect(quick.single.providerId, 'test:anime');
      expect(quick.single.url, endsWith('/feature.m3u8'));
      expect(seen, {'anime.example.org'});
      seen.clear();
      final full = await repo.linesForEpisodeMode(
        cartoon,
        _episode,
        expandAll: true,
        forceRefresh: true,
      );
      expect(full.single.url, quick.single.url);
      expect(seen, {'anime.example.org'});
      seen.clear();
      await repository(animeEnabled: false).linesForEpisodeMode(
        cartoon,
        _episode,
        expandAll: true,
        forceRefresh: true,
      );
      expect(seen, isEmpty);
    },
  );

  test(
    'a live-action supplement cannot receive animated film lookups',
    () async {
      final extra = feed.copyWith(rawConfig: const {'liveActionOnly': true});
      final film = _title(film: true, animated: false);
      final cartoon = _title(film: true, animated: true);
      var requests = 0;
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          requests++;
          return http.Response(
            '{"list":[]}',
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(resolver.clearCaches);
      final state = RulePluginState(
        installedIds: {extra.id},
        enabledIds: {extra.id},
        approvedPermissionDigests: {
          extra.id: extra.effectiveManifest.permissionDigest,
        },
        customRules: [extra],
      );
      final repo = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [extra]),
        ruleState: state,
        resolver: resolver,
      );
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      expect(repo.canResolveProvider(film, providerId: extra.id), isTrue);
      expect(repo.canResolveProvider(cartoon, providerId: extra.id), isFalse);
      await resolver.resolveRule(
        rule: extra,
        subject: cartoon,
        episode: _episode,
      );
      await repo.linesForEpisodeWithPreferredProvider(
        cartoon,
        _episode,
        preferredProviderId: extra.id,
      );
      await repo.linesForEpisodeMode(cartoon, _episode, expandAll: true);
      expect(requests, isZero);
      await repo.linesForEpisodeMode(film, _episode);
      expect(requests, greaterThan(0));
    },
  );

  test(
    'only the long-play qualified supplement gets a live-action tie break',
    () async {
      final feeds = [
        for (final (i, name) in [
          '🎬-爱奇艺-',
          '🎬360 资源',
          '🎬非凡资源',
          '🎬豪华资源',
          '🎬厂长资源',
        ].indexed)
          feed.copyWith(
            id: 'managed:sample-$i',
            name: name,
            rawConfig: {if (i == 4) 'liveActionOnly': true},
            baseUrl: 'https://provider$i.example.com/api.php/provide/vod',
            searchUrl: 'https://provider$i.example.com/api.php/provide/vod',
            groupId: 'catalog',
            priority: 100,
            tags: const [],
          ),
      ];
      final visited = <String>{};
      final repo = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: feeds),
        ruleState: RulePluginState(
          installedIds: {for (final f in feeds) f.id},
          enabledIds: {for (final f in feeds) f.id},
          approvedPermissionDigests: {
            for (final f in feeds) f.id: f.effectiveManifest.permissionDigest,
          },
          customRules: feeds,
        ),
        resolver: RulePlaybackResolver(
          client: MockClient((request) async {
            visited.add(request.url.host);
            return http.Response(
              '{"list":[]}',
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      await repo.linesForEpisodeMode(
        _title(film: true, animated: false),
        _episode,
      );
      expect(visited, hasLength(5));
      expect(visited.first, 'provider4.example.com');
      for (final rule in feeds) {
        expect(
          LocalRouteRanker.liveActionFeedTieBreak(
            rule.name,
            supplement: rule.liveActionOnly,
          ),
          rule.liveActionOnly ? -1 : 0,
        );
      }
      expect(
        LocalRouteRanker.liveActionFeedTieBreak('🎬厂长资源', supplement: false),
        0,
      );
    },
  );

  for (final film in [false, true]) {
    final kind = film ? 'film' : 'series';
    test(
      '$kind playback uses measured speed despite an observed overlay',
      () async {
        final routes = await _twoRoutes(_title(film: film, animated: false));
        final fast = routes.singleWhere((line) => line.providerId == 'fast');
        expect(ranker.adRisk(fast), RouteAdRisk.recurringOverlay);
        expect(ranker.avoidForAutoplay(fast), isFalse);
        expect(ranker.manualOnly(fast), isFalse);
        expect(sortPlaybackLinesForDisplay(routes).first, same(fast));
        final controller = PlaybackLineController(allowBurnedInFallback: true);
        addTearDown(controller.dispose);
        final current = routes.singleWhere((line) => line.providerId == 'slow');
        PlaybackLine? backup({bool afterReport = false}) =>
            controller.nextPlayableLine(
              currentLine: current,
              lines: [fast],
              automaticReserve: !afterReport,
              excludeAds: afterReport,
            );
        expect(backup(), same(fast));
        expect(backup(afterReport: true), isNull);
        controller.rememberDecodedLine(fast);
        expect(controller.preferredProviderId, 'fast');
        controller.reportAd(fast);
        expect(backup(), isNull);
        expect(controller.manualOnly(fast), isTrue);
        expect(sortPlaybackLinesForDisplay(routes).first.providerId, 'slow');
      },
    );

    test(
      'an animated $kind retains its normal priorities even on the same host',
      () async {
        final routes = await _twoRoutes(_title(film: film, animated: true));
        final fast = routes.singleWhere((line) => line.providerId == 'fast');
        expect(ranker.manualOnly(fast), isTrue);
        expect(ranker.avoidForAutoplay(fast), isTrue);
        expect(sortPlaybackLinesForDisplay(routes).first.providerId, 'slow');
      },
    );
  }
}
