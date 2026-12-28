import 'dart:async';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'dart:convert';
import 'package:anime/src/core/network/media_request_headers.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final full in [false, true]) {
    test(
      'same media in concurrent lookups keeps its own cancellation (full=$full)',
      () async {
        final entered = [Completer<void>(), Completer<void>()];
        final gates = [Completer<void>(), Completer<void>()];
        final first = RulePlaybackCancellationToken();
        var opens = 0;
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            if (request.url.host == 'api.example.com') {
              return http.Response(
                jsonEncode({
                  'list': [
                    {
                      'vod_name': _subject.title,
                      'vod_play_from': 'source',
                      'vod_play_url':
                          r'第2集$https://cdn.example.com/shared.m3u8',
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            if (request.url.path.endsWith('.ts')) return _playableSegment();
            final slot = opens++;
            entered[slot].complete();
            await gates[slot].future;
            return _playableHls();
          }),
        );
        addTearDown(() {
          for (final gate in gates) {
            if (!gate.isCompleted) gate.complete();
          }
          resolver.clearCaches();
        });

        Future<List<PlaybackLine>> lookup([
          RulePlaybackCancellationToken? token,
        ]) => resolver.resolveRule(
          rule: _jsonApiRule,
          subject: _subject,
          episode: _episode,
          cancellationToken: token,
          verifyPlayable: full,
        );

        final abandoned = lookup(first);
        await entered.first.future.timeout(const Duration(seconds: 3));
        final current = lookup();
        await entered.last.future.timeout(const Duration(seconds: 3));
        first.cancel();
        gates.last.complete();
        final ready = await current;
        expect(ready.single.clientVerified, isTrue);
        gates.first.complete();
        expect((await abandoned).any((line) => line.available), isFalse);
        expect((await lookup()).single.url, ready.single.url);
        expect(opens, 2);
      },
    );
  }

  test('only one extra batch can be opened for high-risk fallbacks', () async {
    final manifests = <String>[];
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        if (request.url.host == 'api.example.com') {
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_name': _subject.title,
                  'vod_play_from': List.generate(
                    8,
                    (i) => 'line$i',
                  ).join(r'$$$'),
                  'vod_play_url': [
                    for (var i = 0; i < 8; i++)
                      '第2集\$https://play.modujx$i.test/$i.m3u8',
                  ].join(r'$$$'),
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (request.url.path.endsWith('.ts')) return _playableSegment();
        manifests.add(request.url.path);
        return _playableHls();
      }),
    );
    addTearDown(resolver.clearCaches);
    final lines = await resolver.resolveRule(
      rule: _jsonApiRule,
      subject: _subject,
      episode: _episode,
      verifyPlayable: false,
    );
    expect(lines.single.available, isTrue);
    expect(
      manifests,
      unorderedEquals([for (var i = 0; i < 6; i++) '/$i.m3u8']),
    );
  });

  for (final quick in [true, false]) {
    test('short VOD does not win over the full episode (quick=$quick)', () async {
      final resolver = RulePlaybackResolver(
        client: MockClient((r) async {
          if (r.url.host == 'api.example.com') {
            return http.Response(
              jsonEncode({
                'list': [
                  {
                    'vod_id': 7,
                    'vod_name': _subject.title,
                    'vod_play_from': r'short$$$part$$$full',
                    'vod_play_url': ['short', 'part', 'full']
                        .map(
                          (name) => '第2集\$https://cdn.example.com/$name.m3u8',
                        )
                        .join(r'$$$'),
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          final name = r.url.pathSegments.last;
          if (name.endsWith('.ts')) return _playableSegment();
          if (name == 'part.m3u8') {
            return http.Response(
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=921000\nchild.m3u8\n',
              200,
            );
          }
          if (name == 'full.m3u8') {
            await Future<void>.delayed(const Duration(milliseconds: 45));
          }
          final count = switch (name) {
            'short.m3u8' => 15,
            'child.m3u8' => 75,
            _ => 138,
          };
          return http.Response(
            '#EXTM3U\n#EXT-X-TARGETDURATION:10\n'
            '${List.generate(count, (i) => "#EXTINF:10,\n$i.ts\n").join()}#EXT-X-ENDLIST\n',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        }),
      );
      Future<List<PlaybackLine>> resolve(String expected, {String? key}) =>
          resolver.resolveRule(
            rule: _jsonApiRule,
            subject: _subject,
            verifyPlayable: !quick,
            episode: AnimeEpisode.fromJson({
              ..._episode.toJson(),
              'duration': expected,
              'stableKey': ?key,
            }),
          );
      final lines = await resolve('00:24:00');
      expect(lines.where((l) => l.available).map((l) => l.url), [
        'https://cdn.example.com/full.m3u8',
      ]);
      final numeric = await resolve('24', key: 'v1|tmdb:tv:7|episode:2');
      expect(numeric.where((l) => l.available).map((l) => l.url), [
        'https://cdn.example.com/full.m3u8',
      ]);
      if (!quick) {
        expect(
          lines.where(
            (l) =>
                l.sourceErrorCategory == 'incomplete_episode' && l.url == null,
          ),
          hasLength(2),
        );
        // The episode comparison is outside the shared URL probe cache.
        for (final duration in ['', '24:00', '00:02:31', '00:73:09']) {
          expect(
            (await resolve(duration)).where((l) => l.available),
            hasLength(3),
          );
        }
      }
    });
  }

  group('same-title series from different regions', () {
    const domestic = {
      'vod_name': '三体',
      'type_name': '国产剧',
      'vod_year': '2023',
      'vod_area': '中国大陆',
      'vod_play_url': r'第1集$https://cdn.example.com/domestic.m3u8',
    };
    const remake = {
      'vod_name': '三体 第一季',
      'type_name': '欧美剧',
      'vod_year': '2024',
      'vod_area': '美国 / 中国大陆 / 英国',
      'vod_play_url': r'第1集$https://cdn.example.com/remake.m3u8',
    };
    Future<Set<String>> resolve(
      List<Map<String, String>> items, {
      String region = 'CN',
      String date = '2023-01-15',
      String title = '三体',
      String duration = '',
      int seconds = 2716,
      Map<String, String>? detail,
    }) async {
      final probes = <String>{};
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          if (request.url.host == 'api.example.com') {
            return http.Response(
              jsonEncode({
                'list':
                    detail != null &&
                        request.url.queryParameters.containsKey('ids')
                    ? [detail]
                    : items,
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (request.url.path.endsWith('.m3u8')) {
            probes.add(request.url.path);
            return http.Response(
              '#EXTM3U\n#EXTINF:$seconds,\nsegment.ts\n#EXT-X-ENDLIST\n',
              200,
              headers: {'content-type': 'application/vnd.apple.mpegurl'},
            );
          }
          return _playableSegment();
        }),
      );
      addTearDown(resolver.clearCaches);
      await resolver.resolveRule(
        rule: _jsonApiRule.copyWith(contentType: RuleContentType.series),
        subject: AnimeSubject.fromJson({
          ..._videoSubject(RuleContentType.series).toJson(),
          'title': title,
          'originalTitle': title,
          'region': region,
          'date': date,
          'totalEpisodes': 30,
        }),
        episode: AnimeEpisode.fromJson({
          ..._firstEpisode.toJson(),
          'seasonNumber': 1,
          'seasonEpisodeNumber': 1,
          'stableKey': 'v1|tmdb:tv:7|episode:season:1:episode:1',
          'duration': duration,
        }),
        verifyPlayable: false,
      );
      return probes;
    }

    const detailHit = {
      'vod_id': '7',
      'vod_name': '重启人生',
      'type_name': '日本剧',
      'vod_year': '2023',
    };
    for (final (extra, allowed) in [
      (const {'type': '短剧'}, false),
      (const {'type_name': '', 'type': '国产剧'}, false),
      (const {'year': '2012'}, false),
      (const {'vod_year': '', 'year': '2012'}, false),
      (const {'type_name': '', 'vod_year': ''}, true),
    ]) {
      test('detail identity fields $extra override search aliases', () async {
        final probes = await resolve(
          [detailHit],
          title: '重启人生',
          region: 'JP',
          duration: '45',
          detail: {
            'vod_id': '7',
            'vod_play_url': domestic['vod_play_url']!,
            ...extra,
          },
        );
        expect(
          probes,
          allowed ? {'/domestic.m3u8'} : isEmpty,
          reason: '$extra',
        );
      });
    }

    test('重启人生 avoids a same-title vertical drama before probing', () async {
      final entry = {
        ...domestic,
        'vod_name': '重启人生',
        'vod_area': '',
        'type_name': '短剧',
      };
      for (final runtime in ['45', '00:45:00']) {
        expect(
          await resolve(
            [entry],
            title: '重启人生',
            region: 'JP',
            duration: runtime,
          ),
          isEmpty,
        );
      }
      // Unknown metadata and a real short-form programme stay eligible.
      for (final runtime in ['', '2', '00:01:30', '24:00']) {
        expect(
          await resolve(
            [entry],
            title: '重启人生',
            region: 'JP',
            duration: runtime,
            seconds: 78,
          ),
          {'/domestic.m3u8'},
        );
      }
    });
    test('explicit East Asian region conflicts are symmetric', () async {
      for (final (locale, category) in [
        ('JP', '日剧'),
        ('日本', '日本剧'),
        ('KR', '韩国剧'),
        ('韓國', '韓劇'),
        ('TW', '台剧'),
        ('HK', '港剧'),
      ]) {
        final other = {
          ...remake,
          'vod_name': '三体',
          'type_name': category,
          'vod_area': '',
          'vod_year': '2023',
        };
        expect(await resolve([domestic, other], region: locale), {
          '/remake.m3u8',
        }, reason: locale);
        expect(await resolve([other]), isEmpty, reason: category);
        expect(
          await resolve([
            {...domestic, 'type_name': '电视剧'},
          ], region: locale),
          isEmpty,
        );
      }
      expect(
        await resolve([
          {...domestic, 'type_name': '电视剧', 'vod_area': '日本 / 中国大陆'},
        ], region: 'JP'),
        {'/domestic.m3u8'},
      );
    });
    for (final (name, actual) in [
      ('重启人生', '回复术士的重启人生（回复术士的重来人生）【日语】'),
      ('长夜', '漫长夜色'),
      ('漫长夜色', '长夜'),
      ('庆余年', '庆余年外传'),
      ('赤道', '赤道风暴【国语】'),
      ('星海', '星海剧场版'),
    ]) {
      test('a title fragment cannot identify $name as $actual', () async {
        expect(
          await resolve(
            [
              {...domestic, 'vod_name': actual},
            ],
            title: name,
            region: '',
          ),
          isEmpty,
        );
      });
    }

    test(
      'a matching search ID cannot override an unrelated detail title',
      () async {
        expect(
          await resolve(
            [detailHit],
            title: '重启人生',
            region: 'JP',
            detail: {
              ...detailHit,
              'vod_name': '回复术士的重启人生（回复术士的重来人生）【日语】',
              'vod_play_url': r'第1集$https://cdn.example.com/other.m3u8',
            },
          ),
          isEmpty,
        );
      },
    );
    test('complete aliases, versions and seasons remain usable', () async {
      for (final name in [
        '三体 第一季',
        '三体 S01',
        '三体（2023）',
        '三体（国语）',
        '三体【中文字幕】',
        '三体 / Three Body',
        'Three Body（三体）',
        '三体（Three Body）【国语】',
        '三体 第一季（国语）',
      ]) {
        expect(
          await resolve([
            {...domestic, 'vod_name': name},
          ]),
          {'/domestic.m3u8'},
          reason: name,
        );
      }
    });

    test('an inferred first season cannot outrank the exact title', () async {
      expect(await resolve([remake, domestic], region: ''), {'/domestic.m3u8'});
    });
    test(
      'rejects a different adaptation even with the same listed year',
      () async {
        expect(
          await resolve([
            {...remake, 'vod_year': '2023'},
          ]),
          isEmpty,
        );
        expect(await resolve([remake, domestic]), {'/domestic.m3u8'});
        expect(
          await resolve([domestic, remake], region: 'US', date: '2024-03-21'),
          {'/remake.m3u8'},
        );
      },
    );
    test('explicit year suffix beats an inconsistent metadata field', () async {
      expect(
        await resolve([
          {...domestic, 'vod_name': '三体2024', 'type_name': '电视剧'},
        ]),
        isEmpty,
      );
      expect(
        await resolve([
          {...domestic, 'vod_name': '三体2023', 'type_name': '电视剧'},
        ]),
        {'/domestic.m3u8'},
      );
    });
  });

  group('flat catalogue against a season-by-season series feed', () {
    Map<String, String> season(
      int n,
      int count, {
      int? year,
      String? label,
      String category = '欧美剧',
      bool irregular = false,
    }) => {
      'vod_name': label ?? '远星 第$n季',
      'type_name': category,
      'vod_year': '${year ?? 2018 + n}',
      'vod_play_url': [
        for (var i = 1; i <= count; i++)
          '第${irregular && i == 2 ? 1 : i}集\$https://cdn.example.com/s${n}e$i.m3u8',
      ].join('#'),
    };
    Future<Set<String>> selected(
      List<Map<String, String>> entries, {
      int number = 5,
      int total = 9,
      int? seasonNo,
      int? local,
      bool raceFirstSeason = false,
    }) async {
      final seen = <String>{};
      final client = MockClient((request) async {
        if (request.url.host == 'cdn.example.com') {
          if (request.url.path.endsWith('.m3u8')) {
            seen.add(request.url.path);
            return _playableHls();
          }
          return _playableSegment();
        }
        final fast =
            raceFirstSeason && request.url.queryParameters['ac'] == 'videolist';
        if (raceFirstSeason && !fast) {
          await Future<void>.delayed(const Duration(milliseconds: 24));
        }
        return http.Response(
          jsonEncode({
            'list': fast ? [entries.first] : entries,
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final lines = await RulePlaybackResolver(client: client).resolveRule(
        rule: _jsonApiRule.copyWith(contentType: RuleContentType.series),
        subject: AnimeSubject.fromJson({
          ..._subject.toJson(),
          'title': '远星',
          'originalTitle': 'Far Stars',
          'region': 'US',
          'source': 'tmdb:tv:1',
          'platform': '电视剧',
          'totalEpisodes': total,
          'date': '2019-01-02',
          'categories': [],
          'tags': [],
        }),
        episode: AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'number': number,
          'seasonNumber': ?seasonNo,
          'seasonEpisodeNumber': ?local,
        }),
      );
      for (final line in lines.where((l) => l.available)) {
        expect(line.episodeId, _episode.id);
      }
      return seen;
    }

    test(
      'the season boundary uses its local number and preserves progress identity',
      () async {
        final all = [
          season(2, 9, label: '远星：另一个故事 第二季'),
          season(2, 1, category: '电影解说'),
          season(3, 2),
          season(1, 3),
          season(2, 4),
        ];
        for (final (number, path) in [
          (3, 's1e3'),
          (4, 's2e1'),
          (5, 's2e2'),
          (9, 's3e2'),
        ]) {
          expect(await selected(all, number: number), {'/$path.m3u8'});
        }
      },
    );
    test(
      'an early response missing this episode lets the complete search win',
      () async {
        expect(
          await selected([season(1, 3), season(2, 6)], raceFirstSeason: true),
          {'/s2e2.m3u8'},
        );
      },
    );
    test(
      'ambiguous season counts or conflicting identities cannot create a mapping',
      () async {
        for (final rows in [
          [season(1, 3), season(2, 4)],
          [season(1, 3), season(3, 6)],
          [season(1, 3), season(2, 6), season(2, 6)],
          [season(1, 3), season(2, 6, irregular: true)],
          [season(1, 3), season(2, 6, year: 2016)],
          [season(1, 3), season(2, 6, category: '国产动漫')],
          [season(1, 3), season(2, 6, label: '远星传 第二季')],
        ]) {
          expect(await selected(rows), isEmpty);
        }
      },
    );
    test(
      'a known season and a local number beat an unrelated absolute number',
      () async {
        expect(await selected([season(2, 6)], seasonNo: 2, local: 2), {
          '/s2e2.m3u8',
        });
      },
    );
  });

  group('verified native VOD handoff', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
    });

    const root = 'https://cdn.example.com/master.m3u8';
    const master = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\nvod.m3u8\n';
    const vod = '#EXTM3U\n#EXTINF:10.0,\nfirst.ts\n#EXT-X-ENDLIST\n';
    final fallback = master.replaceFirst(
      '#EXTM3U\n',
      '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\ndead.m3u8\n',
    );
    Future<(RulePlaybackResolver, PlaybackLine)> resolve({
      String body = vod,
      String rootText = master,
      Map<String, String> rootHeaders = const {},
      Map<String, String> responseHeaders = const {},
      bool quick = false,
      bool direct = false,
      int status = 200,
      bool missingSegment = false,
      bool redirect = false,
      int? segmentBytes,
    }) async {
      final client = MockClient((request) async {
        if (request.url.host == 'api.example.com') {
          return http.Response(
            jsonEncode({
              'list': [
                {'vod_name': _subject.title, 'vod_play_url': '第2集\$$root'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (request.url.path == '/master.m3u8' && !direct) {
          return http.Response(
            rootText,
            200,
            request: request,
            headers: rootHeaders,
          );
        }
        if (request.url.path == '/dead.m3u8') {
          return http.Response('missing', 404, request: request);
        }
        if (request.url.path.endsWith('.m3u8')) {
          if (redirect && request.url.path == '/vod.m3u8') {
            return http.Response('', 302, headers: {'location': 'moved.m3u8'});
          }
          return http.Response(
            body,
            status,
            headers: responseHeaders,
            request: request,
          );
        }
        return missingSegment
            ? http.Response('', 404)
            : _playableSegment(segmentBytes);
      });
      final resolver = RulePlaybackResolver(client: client);
      addTearDown(resolver.clearCaches);
      final lines = await resolver.resolveRule(
        rule: _jsonApiRule,
        subject: _subject,
        episode: _episode,
        verifyPlayable: !quick,
      );
      return (resolver, lines.single);
    }

    test(
      'the only surviving plain rendition can hand off its exact two playlists once',
      () async {
        final (owner, line) = await resolve(rootText: fallback);
        final uri = Uri.parse(root);
        final headers = line.headers;
        final hint = owner.vodForNativeOpen(line, allowBody: false);
        expect(hint, isNotNull);
        expect(hint!.take(uri, headers), isNull);
        final start = owner.takeVerifiedVod(line);
        expect(start, isNotNull);
        final open = start!.move(uri, headers, fromStart: true)!;
        expect(open.take(uri, headers), master);
        expect(open.takeOpeningSegment(), isNull);
        expect(open.take(uri.resolve('vod.m3u8'), headers), vod);
        expect(open.takeOpeningSegment(), uri.resolve('first.ts'));
        expect(owner.takeVerifiedVod(line), isNull);
        final next = owner.vodForNativeOpen(line)!;
        expect(next.take(uri, headers), isNull);
        expect(
          next.selectVariants(uri, headers, utf8.encode(fallback), fallback),
          master,
        );
      },
    );

    test(
      'even discarded references and root cache policy constrain reuse',
      () async {
        for (final text in [
          fallback.replaceFirst('dead.m3u8', 'dead.m3u8?private'),
          fallback.replaceFirst(
            'dead.m3u8',
            'https://other.example.com/dead.m3u8',
          ),
          fallback.replaceFirst(
            '#EXTM3U',
            '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,URI="track.m3u8"',
          ),
          '$fallback#EXT-X-STREAM-INF:BANDWIDTH=100000\nother.m3u8\n',
        ]) {
          final (owner, line) = await resolve(rootText: text);
          expect(line.available, isTrue);
          expect(owner.takeVerifiedVod(line), isNull);
        }
        final (owner, line) = await resolve(
          rootText: fallback,
          rootHeaders: {'cache-control': 'no-store'},
        );
        expect(owner.takeVerifiedVod(line), isNull);
        expect(owner.vodForNativeOpen(line, allowBody: false), isNotNull);
      },
    );

    test('Android only receives a fresh-root choice after fallback', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final (owner, line) = await resolve(rootText: fallback);
      expect(owner.takeVerifiedVod(line), isNull);
      final next = owner.vodForNativeOpen(line, allowBody: false)!;
      final uri = Uri.parse(root);
      expect(next.take(uri, line.headers), isNull);
      expect(
        next.selectVariants(uri, line.headers, utf8.encode(fallback), fallback),
        master,
      );
    });

    test(
      'returning to a verified master always requires fresh bytes',
      () async {
        final (owner, line) = await resolve();
        final (other, foreign) = await resolve();
        final uri = Uri.parse(root);
        final headers = effectiveMediaRequestHeaders(line.headers);
        expect(owner.vodForNativeOpen(foreign), isNull);
        expect(other.vodForNativeOpen(line), isNull);
        final first = owner.vodForNativeOpen(line)!;
        expect(first.take(uri, headers), master);
        final second = owner.vodForNativeOpen(line)!;
        expect(second.take(uri, headers), isNull);
        expect(second.take(uri.resolve('vod.m3u8'), headers), isNull);
        expect(second.move(uri.resolve('other.m3u8'), headers), isNull);
        expect(
          second.move(uri, {...headers, 'Origin': 'https://other.test'}),
          isNull,
        );
        final moved = second.move(uri, headers)!;
        expect(second.move(uri, headers), isNull);
        final bytes = utf8.encode(master);
        http.StreamedResponse response({
          Uri? url,
          Map<String, String> extra = const {},
          int? length,
        }) => http.StreamedResponse(
          const Stream.empty(),
          200,
          headers: extra,
          contentLength: length ?? bytes.length,
          request: http.Request('GET', url ?? uri)..headers.addAll(headers),
        );
        expect(moved.confirmFreshRoot(uri, response(), bytes), isTrue);
        expect(moved.confirmFreshRoot(uri, response(), bytes), isFalse);
        for (final rejected in [
          response(url: uri.resolve('another.m3u8')),
          response(extra: {'cache-control': 'no-store'}),
          response(extra: {'set-cookie': 'private=1'}),
          response(extra: {'vary': '*'}),
          response(length: bytes.length + 1),
        ]) {
          final opened = owner.vodForNativeOpen(line)!.move(uri, headers)!;
          expect(opened.confirmFreshRoot(uri, rejected, bytes), isFalse);
          expect(opened.confirmFreshRoot(uri, response(), bytes), isFalse);
        }
        final altered = utf8.encode(master.replaceFirst('500000', '500001'));
        final check = owner.vodForNativeOpen(line)!.move(uri, headers)!;
        expect(check.confirmFreshRoot(uri, response(), altered), isFalse);
        owner.resetExecutionScope();
        expect(owner.vodForNativeOpen(line), isNull);
      },
    );

    test('reopening a single playlist checks a fresh response once', () async {
      final (owner, line) = await resolve(direct: true);
      final uri = Uri.parse(root);
      final headers = effectiveMediaRequestHeaders(line.headers);
      final first = owner.vodForNativeOpen(line)!;
      expect(first.take(uri, headers), vod);
      expect(first.take(uri, headers), isNull);
      final bytes = utf8.encode(vod);
      final changed = utf8.encode(vod.replaceFirst('first.ts', 'other.ts'));
      http.StreamedResponse fresh({Map<String, String> extra = const {}}) =>
          http.StreamedResponse(
            const Stream.empty(),
            200,
            headers: extra,
            contentLength: bytes.length,
            request: http.Request('GET', uri)..headers.addAll(headers),
          );
      for (final (response, body, allowed) in [
        (fresh(), bytes, true),
        (fresh(), changed, false),
        (fresh(extra: {'cache-control': 'no-store'}), bytes, false),
      ]) {
        final candidate = owner.vodForNativeOpen(line)!;
        expect(candidate.take(uri, headers), isNull);
        final moved = candidate.move(uri, headers, fromStart: true)!;
        expect(candidate.move(uri, headers), isNull);
        expect(moved.take(uri, headers), isNull);
        expect(moved.takeOpeningSegment(), isNull);
        expect(moved.confirmFreshRoot(uri, response, body), allowed);
        expect(moved.confirmFreshRoot(uri, fresh(), bytes), isFalse);
      }
    });

    test('a shared playlist cannot hide a flagged segment origin', () async {
      final (resolver, line) = await resolve(
        body: vod.replaceFirst('first.ts', 'https://v.bfvvs.example/first.ts'),
      );
      expect(line.available, isTrue);
      expect(line.url, root);
      expect(LocalRouteRanker.instance.adRisk(line), RouteAdRisk.burnedIn);
      expect(resolver.takeVerifiedVod(line), isNull);
      final (_, peer) = await resolve();
      expect(LocalRouteRanker.instance.adRisk(peer), RouteAdRisk.unknown);
    });

    test(
      'a refreshed public reserve can pass its own VOD to the decoder',
      () async {
        final (resolver, line) = await resolve();
        expect(resolver.takeVerifiedVod(line), isNotNull);
        final fresh = await resolver.verifyPlaybackLine(
          line: line,
          enrichMetadata: false,
          forceRefresh: true,
        );
        expect(fresh.available, isTrue);
        expect(resolver.takeVerifiedVod(line), isNull);
        expect(resolver.takeVerifiedVod(fresh), isNotNull);
        expect(resolver.takeVerifiedVod(fresh), isNull);
      },
    );

    test(
      'use measured VOD opening cost, not a placeholder variant rate',
      () async {
        for (final quick in [false, true]) {
          const heavy = '#EXTM3U\n#EXTINF:4.671,\nfirst.ts\n#EXT-X-ENDLIST\n';
          for (final (body, size, expected) in [
            (heavy, 6015812, PlaybackStartupProfile.hlsLargeOpening),
            (heavy, 800000, PlaybackStartupProfile.hls),
            (vod, 6015812, PlaybackStartupProfile.hls),
            (
              heavy.replaceFirst(
                'first.ts',
                '#EXT-X-BYTERANGE:65536@0\nfirst.ts',
              ),
              6015812,
              PlaybackStartupProfile.hls,
            ),
            (
              heavy.replaceFirst('#EXT-X-ENDLIST', ''),
              6015812,
              PlaybackStartupProfile.hls,
            ),
          ]) {
            final (_, line) = await resolve(
              quick: quick,
              body: body,
              segmentBytes: size,
            );
            expect(line.available, isTrue);
            expect(line.startupProfile, expected);
          }
        }
      },
    );
    for (final quick in [false, true]) {
      test(
        'the decoder may overlap only the verified opening TS (quick=$quick)',
        () async {
          for (final fromStart in [false, true]) {
            final (resolver, line) = await resolve(quick: quick);
            final uri = Uri.parse(root);
            final original = resolver.takeVerifiedVod(line)!;
            final copy = original.move(
              uri,
              line.headers,
              fromStart: fromStart,
            )!;
            expect(original.takeOpeningSegment(), isNull);
            expect(copy.takeOpeningSegment(), isNull);
            expect(copy.take(uri, line.headers), master);
            expect(copy.takeOpeningSegment(), isNull);
            expect(copy.take(uri.resolve('vod.m3u8'), line.headers), vod);
            expect(
              copy.takeOpeningSegment(),
              fromStart ? uri.resolve('first.ts') : null,
            );
            expect(copy.takeOpeningSegment(), isNull);
          }
        },
      );

      test(
        'complete master and verified child are handed off once (quick=$quick)',
        () async {
          final (resolver, line) = await resolve(quick: quick);
          expect(line.clientVerified, isTrue);
          final start = resolver.takeVerifiedVod(line);
          expect(start, isNotNull);
          expect(resolver.takeVerifiedVod(line), isNull);
          final uri = Uri.parse(root);
          expect(start!.take(uri, {'User-Agent': 'another'}), isNull);
          expect(start.take(uri.resolve('other.m3u8'), line.headers), isNull);
          expect(start.take(uri, line.headers), master);
          expect(start.take(uri, line.headers), isNull);
          expect(start.take(uri.resolve('vod.m3u8'), line.headers), vod);
        },
      );
    }
    test(
      'scope changes and failed or redirected probes cannot seed the relay',
      () async {
        final (owner, good) = await resolve();
        final (foreign, other) = await resolve();
        expect(foreign.takeVerifiedVod(good), isNull);
        expect(foreign.takeVerifiedVod(other), isNotNull);
        owner.resetExecutionScope();
        expect(owner.takeVerifiedVod(good), isNull);
        final (dead, bad) = await resolve(missingSegment: true);
        expect(dead.takeVerifiedVod(bad), isNull);
        final (redirected, moved) = await resolve(redirect: true);
        expect(redirected.takeVerifiedVod(moved), isNull);
      },
    );
    test(
      'only complete range responses can supply a single media playlist',
      () async {
        final length = utf8.encode(vod).length;
        for (final delta in [0, 10]) {
          final (owner, line) = await resolve(
            direct: true,
            status: 206,
            responseHeaders: {
              'content-range': 'bytes 0-${length - 1}/${length + delta}',
            },
          );
          expect(owner.takeVerifiedVod(line), delta == 0 ? isNotNull : isNull);
        }
      },
    );
    test(
      'private, varying, expired and session-bound responses stay on the network path',
      () async {
        for (final headers in [
          {'cache-control': 'private, max-age=60'},
          {'cache-control': 'No-Store'},
          {'cache-control': 'no-cache'},
          {'cache-control': 'max-age=0'},
          {'vary': 'User-Agent'},
          {'set-cookie': 'session=fake'},
          {'expires': 'Thu, 01 Jan 1970 00:00:00 GMT'},
        ]) {
          final (owner, line) = await resolve(responseHeaders: headers);
          expect(owner.takeVerifiedVod(line), isNull);
        }
      },
    );
    test(
      'no copying of signed URLs, foreign renditions, keys, live or event windows',
      () async {
        for (final body in [
          vod.replaceAll('first.ts', 'first.ts?q=1'),
          vod.replaceAll('first.ts', 'https://other.example.com/first.ts'),
          vod.replaceAll('#EXT-X-ENDLIST', ''),
          vod.replaceFirst('#EXTINF', '#EXT-X-KEY:METHOD=NONE\n#EXTINF'),
          vod.replaceFirst('#EXTINF', '#EXT-X-PLAYLIST-TYPE:EVENT\n#EXTINF'),
        ]) {
          final (owner, line) = await resolve(body: body);
          expect(owner.takeVerifiedVod(line), isNull);
        }
      },
    );
    test('Android accepts an anonymous unmodified VOD exactly once', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final (owner, line) = await resolve(quick: true);
      expect(line.clientVerified, isTrue);
      final plan = owner.vodForNativeOpen(line)!;
      final uri = Uri.parse(root);
      expect(plan.take(uri, line.headers), master);
      expect(plan.take(uri.resolve('vod.m3u8'), line.headers), vod);
      expect(owner.takeVerifiedVod(line), isNull);
      final (changed, moved) = await resolve(redirect: true);
      expect(changed.takeVerifiedVod(moved), isNull);
    });
    test('other platforms retain their usual manifest requests', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final (owner, line) = await resolve();
      expect(line.clientVerified, isTrue);
      expect(owner.takeVerifiedVod(line), isNull);
    });
  });

  group('TVBox adaptation and season identity', () {
    Map<String, String> entry(
      String title,
      String category,
      String year,
      String name,
    ) => {
      'vod_name': title,
      'type_name': category,
      'vod_year': year,
      'vod_play_url': '第2集\$https://cdn.example.com/$name.m3u8',
    };

    Future<Set<String>> probesFor(
      List<Map<String, String>> items, {
      int? season,
      bool detailOnly = false,
    }) async {
      final seen = <String>{};
      final client = MockClient((request) async {
        if (request.url.host == 'cdn.example.com') {
          if (request.url.path.endsWith('.m3u8')) {
            seen.add(request.url.path);
            return _playableHls();
          }
          return _playableSegment();
        }
        final search = !request.url.queryParameters.containsKey('ids');
        final results = detailOnly && search
            ? [
                {'vod_name': '时光代理人', 'vod_id': '42'},
              ]
            : items;
        return http.Response(
          jsonEncode({'list': results}),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      await RulePlaybackResolver(client: client).resolveRule(
        rule: _jsonApiRule.copyWith(
          rawConfig: const {'searchAction': 'detail'},
        ),
        subject: AnimeSubject.fromJson({
          ..._subject.toJson(),
          'title': '时光代理人',
          'originalTitle': 'Link Click',
          'date': '2021-04-30',
          'source': 'bangumi:320224',
        }),
        episode: AnimeEpisode.fromJson({
          ..._episode.toJson(),
          'seasonNumber': ?season,
        }),
      );
      return seen;
    }

    test(
      'an exact live-action title cannot beat the original animation',
      () async {
        expect(
          await probesFor([
            entry('时光代理人', '国产剧', '2024', 'live'),
            entry('时光代理人', '电影解说', '2021', 'recap'),
            entry('时光代理人 第三季', '国产动漫', '2026', 'season3'),
            entry('时光代理人 第一季', '国产动漫', '2021', 'original'),
          ]),
          {'/original.m3u8'},
        );
      },
    );

    test(
      'an unrelated exact-year category match cannot create a title match',
      () async {
        expect(
          await probesFor([entry('无关作品', '国产动漫', '2021', 'other')]),
          isEmpty,
        );
      },
    );

    test(
      'a later season or mislabeled live-action remake is not a substitute',
      () async {
        expect(
          await probesFor([
            entry('时光代理人 第二季', '国产动漫', '2022', 'later'),
            entry('时光代理人', '国产动漫', '2024', 'remake'),
          ]),
          isEmpty,
        );
      },
    );

    test(
      'the requested season wins over the unqualified series title',
      () async {
        expect(
          await probesFor([
            entry('时光代理人', '国产动漫', '2021', 'first'),
            entry('时光代理人 S02', '国产动漫', '2023', 'second'),
          ], season: 2),
          {'/second.m3u8'},
        );
      },
    );

    test(
      'a detail response cannot change the selected work to a drama',
      () async {
        expect(
          await probesFor([
            entry('时光代理人', '国产剧', '2021', 'drama'),
          ], detailOnly: true),
          isEmpty,
        );
      },
    );

    test('old catalogues without a type and year still play', () async {
      expect(await probesFor([entry('时光代理人', '', '', 'legacy')]), {
        '/legacy.m3u8',
      });
    });
  });

  for (final (title, category, year, shouldMatch) in [
    ('功夫丈母娘', '反转爽文', '0', false),
    ('功夫足球', '喜剧片', '2004', false),
    ('功夫2', '喜剧片', '2004', false),
    ('功夫', '短剧', '2004', false),
    ('功夫', '动作片', '2026', false),
    ('功夫2026', '动作片', '', false),
    ('功夫（粤语版）', '喜剧片', '2004', true),
    ('功夫2004', '喜剧片', '2004', true),
  ]) {
    test('film identity before probing $title $category $year', () async {
      final probes = <String>[];
      final lines = await _resolveFilm(
        probes,
        (_) => {
          'list': [_filmItem(title, category, year)],
        },
      );
      expect(probes.isNotEmpty, shouldMatch);
      expect(lines.any((line) => line.available), shouldMatch);
    });
  }

  for (final (labels, indices) in <(List<String>, List<int>)>[
    (['HD', 'HD国语', '第01集', '第02集'], [0, 1]),
    (['第01集', '第02集', '预告片', 'HD国语'], [3]),
    (['正片预告', '花絮', '正片', '第01集'], [2]),
    (['第01集', '第02集', 'HD解说'], []),
    (['第01集', '第02集'], []),
    (['[01]', '[02]'], []),
    (['EP-01', 'EP-02'], []),
    (['第一集', '第二集'], []),
    (['12 Angry Men'], [0]),
    (['007 皇家赌场'], [0]),
  ]) {
    test('film variants must not select a TV episode from $labels', () async {
      final probes = <String>[];
      final lines = await _resolveFilm(
        probes,
        (_) => {
          'list': [
            {
              ..._filmItem('功夫', '动作片', '2004'),
              'vod_play_url': [
                for (final (i, name) in labels.indexed)
                  '$name\$https://cdn.example.com/$i.m3u8',
              ].join('#'),
            },
          ],
        },
      );
      final valid = lines.where((line) => line.available);
      expect(valid.length, indices.length);
      expect(valid.map((line) => line.id).toSet(), hasLength(indices.length));
      expect(probes.where((path) => path.endsWith('.m3u8')).toSet(), {
        for (final index in indices) '/$index.m3u8',
      });
    });
  }
  test('a short film title can occur on a later catalog page', () async {
    final pages = <int>[];
    final probes = <String>[];
    final lines = await _resolveFilm(probes, (page) {
      pages.add(page);
      return {
        'pagecount': '30',
        'page': page,
        'list': [
          _filmItem('功夫足球', '香港剧', '2004'),
          _filmItem('功夫英雄$page', '动作片', ''),
          if (page == 3) _filmItem('功夫2004', '动作片', '2004'),
        ],
      };
    });
    expect(pages, [1, 2, 3]);
    expect(lines.single.available, isTrue);
    expect(probes, isNotEmpty);
  });

  for (final (number, local, titles, expected)
      in <(int, int?, List<String>, int?)>[
        (27, null, ['第1集', '第2集'], null),
        (27, 2, ['第1集', '第2集'], 1),
        (27, 2, ['第2集', '第27集'], 1),
        (27, 2, ['全集'], null),
        (1, null, ['第10集', '第11集'], null),
        (1, null, ['第叁集', '第肆集'], null),
        (3, null, ['第肆集', '第叁集'], 1),
        (1, null, ['第1百集', '第2百集'], null),
        (3, null, ['[04]', '[03]'], 1),
        (3, null, ['04 脱出', '03 站台'], 1),
        (3, null, ['EP04. 脱出', 'EP03. 站台'], 1),
        (3, null, ['EP-04', 'EP-03'], 1),
        (3, null, ['〔０４〕', '〔０３〕'], 1),
        (3, null, ['第3、4集', '第5、6集'], null),
        (3, null, ['EP-03.5', 'EP-04'], null),
        (3, null, ['[03] 第四话', '[04] 第三话'], null),
        (3, null, ['[03] 预告', '[03] 正片'], 1),
        (1, null, ['03 站台', '04 脱出'], null),
        (1, null, ['EP03. 站台', 'EP04. 脱出'], null),
        (1, null, ['EP-03', 'EP-04'], null),
        (1, null, ['〔03〕', '〔04〕'], null),
        (1, null, ['第3、4集', '第5、6集'], null),
        (1, null, ['[03]', '[04]'], null),
        (1, null, ['3', '4'], null),
        (1, null, ['站台', '脱出'], 0),
        (1, null, ['空地址', '脱出', '终点'], null),
        (2, null, ['空地址', '脱出', '终点'], 1),
        (1, null, ['第3集', '第4集'], null),
        (2, null, ['第2集预告', '第2集'], 1),
      ]) {
    test('v303 TVBox $number/$local $titles', () async {
      final playlists = <String>{};
      final client = MockClient((request) async {
        if (request.url.host == 'cdn.example.com') {
          if (request.url.path.endsWith('.m3u8')) {
            playlists.add(request.url.path);
          }
          return request.url.path.endsWith('.m3u8')
              ? _playableHls()
              : _playableSegment();
        }
        return http.Response(
          jsonEncode({
            'list': [
              {
                'vod_name': _subject.title,
                'vod_play_from': 'direct',
                'vod_play_url': [
                  for (final e in titles.indexed)
                    e.$2 == '空地址'
                        ? r'空地址$'
                        : '${e.$2}\$https://cdn.example.com/${e.$1}.m3u8',
                ].join('#'),
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final ep = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'number': number,
        'seasonEpisodeNumber': local,
      });
      final lines = await RulePlaybackResolver(
        client: client,
      ).resolveRule(rule: _jsonApiRule, subject: _subject, episode: ep);
      expect(playlists, expected == null ? isEmpty : {'/$expected.m3u8'});
      expect(
        lines.where((l) => l.available).map((l) => l.url),
        expected == null ? isEmpty : ['https://cdn.example.com/$expected.m3u8'],
      );
    });
  }

  test(
    'slow TVBox probes do not erase enumerated routes at the full-scan deadline',
    () async {
      final client = MockClient((request) async {
        if (request.url.host == 'cdn.example.com') {
          if (request.url.path != '/0.m3u8' &&
              request.url.path != '/segment.ts') {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          return request.url.path.endsWith('.m3u8')
              ? _playableHls()
              : _playableSegment();
        }
        return http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': 7,
                'vod_name': _subject.title,
                'vod_play_from': List.generate(12, (i) => '线路$i').join(r'$$$'),
                'vod_play_url': List.generate(
                  12,
                  (i) => '第2集\$https://cdn.example.com/$i.m3u8',
                ).join(r'$$$'),
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final lines = await RulePlaybackResolver(
        client: client,
        timeout: const Duration(milliseconds: 80),
      ).resolveRule(rule: _jsonApiRule, subject: _subject, episode: _episode);
      expect(lines, hasLength(12));
      expect(lines.map((line) => line.id).toSet(), hasLength(12));
      expect(lines.any((line) => line.available), isTrue);
      expect(
        lines
            .where((line) => !line.available)
            .every((line) => line.url != null),
        isTrue,
      );
    },
  );

  test(
    'full rule stream lists every route even when the quick route is denied',
    () async {
      final client = MockClient(
        (request) async => http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': 7,
                'vod_name': _subject.title,
                'vod_play_from': List.generate(
                  12,
                  (i) => '未授权线路$i',
                ).join(r'$$$'),
                'vod_play_url': List.generate(
                  12,
                  (i) => '第2集\$https://unapproved.example/$i.m3u8',
                ).join(r'$$$'),
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      final state = RulePluginState(
        installedIds: {_jsonApiRule.id},
        enabledIds: {_jsonApiRule.id},
        approvedPermissionDigests: {
          _jsonApiRule.id: _jsonApiRule.effectiveManifest.permissionDigest,
        },
      );
      final repository = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [_jsonApiRule]),
        ruleState: state,
        resolver: RulePlaybackResolver(client: client),
        cacheNamespace: 'full-denied-inventory',
      );
      final updates = await repository
          .lineUpdatesForEpisode(_subject, _episode)
          .toList();
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.lines, hasLength(12));
      expect(updates.last.lines.every((line) => !line.available), isTrue);
    },
  );

  for (final sameUrl in [false, true]) {
    test(
      'full lookup preserves twelve TVBox routes, same URL=$sameUrl',
      () async {
        final client = MockClient((request) async {
          if (request.url.host == 'cdn.example.com') {
            return request.url.path.endsWith('.m3u8')
                ? _playableHls()
                : _playableSegment();
          }
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_id': 7,
                  'vod_name': _subject.title,
                  'vod_play_from': List.generate(
                    12,
                    (i) => '线路$i',
                  ).join(r'$$$'),
                  'vod_play_url': List.generate(
                    12,
                    (i) =>
                        '第2集\$https://cdn.example.com/${sameUrl ? 0 : i}.m3u8',
                  ).join(r'$$$'),
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
        final lines = await RulePlaybackResolver(
          client: client,
        ).resolveRule(rule: _jsonApiRule, subject: _subject, episode: _episode);
        expect(lines, hasLength(12));
        expect(lines.map((line) => line.id).toSet(), hasLength(12));
      },
    );
  }
  test(
    'a denied private TVBox media domain remains visible without being requested',
    () async {
      var forbiddenRequests = 0;
      final client = MockClient((request) async {
        if (request.url.host == '127.0.0.1') forbiddenRequests++;
        return http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': 7,
                'vod_name': _subject.title,
                'vod_play_from': '未授权线路',
                'vod_play_url': r'第2集$https://127.0.0.1/2.m3u8',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final lines = await RulePlaybackResolver(
        client: client,
      ).resolveRule(rule: _jsonApiRule, subject: _subject, episode: _episode);
      expect(forbiddenRequests, 0);
      expect(lines.single.available, isFalse);
      expect(lines.single.url, 'https://127.0.0.1/2.m3u8');
      expect(lines.single.message, contains('未授权'));
    },
  );

  for (final marker in ['curation', 'video-fallback', 'ad-risk']) {
    test(
      'curated $marker stays behind regular video after rechecking',
      () async {
        final rule = RulePlugin.fromJson({
          ..._jsonApiRule.toJson(),
          'contentType': 'movie',
          'tags': marker == 'curation' ? ['curated'] : [marker],
          if (marker == 'curation')
            'rawConfig': {
              'curation': {'adFallback': true},
            },
        });
        final subject = _videoSubject(RuleContentType.movie);
        final resolver = RulePlaybackResolver(
          client: MockClient((request) async {
            if (request.url.host == 'api.example.com') {
              return http.Response(
                jsonEncode({
                  'list': [
                    {
                      'vod_name': subject.title,
                      'type_name': '电影',
                      'vod_play_from': 'one',
                      'vod_play_url': r'正片$https://cdn.example.com/fast.m3u8',
                    },
                  ],
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return request.url.path.endsWith('.m3u8')
                ? _playableHls()
                : _playableSegment();
          }),
        );
        addTearDown(resolver.clearCaches);
        final first = (await resolver.resolveRule(
          rule: rule,
          subject: subject,
          episode: _firstEpisode,
          verifyPlayable: false,
        )).single;
        final verified = await resolver.verifyPlaybackLine(
          line: first,
          forceRefresh: true,
          enrichMetadata: false,
        );
        final merged = mergePlaybackLineSnapshot(
          currentLines: [first],
          snapshotLines: [verified],
        ).single;
        final video = PlaybackLineController(allowBurnedInFallback: true);
        final anime = PlaybackLineController();
        const regular = PlaybackLine(
          id: 'regular',
          episodeId: 102,
          providerId: 'normal',
          providerName: '普通来源',
          title: '正片',
          quality: 'HD',
          format: 'HLS',
          url: 'https://cdn.example.com/slower.m3u8',
          latency: Duration(milliseconds: 900),
          available: true,
          clientVerified: true,
        );
        final enriched = mergePlaybackLineMediaMetadata(
          current: merged,
          metadata: verified,
        );
        for (final line in [first, verified, merged, enriched]) {
          expect(line.available, isTrue);
          expect(video.preferredPlayableLine([line, regular]), same(regular));
          expect(video.preferredPlayableLine([line]), same(line));
          expect(
            video.nextPlayableLine(
              currentLine: regular,
              lines: [regular, line],
            ),
            same(line),
          );
          expect(anime.preferredPlayableLine([line]), isNull);
        }
      },
    );
  }

  for (final type in [RuleContentType.movie, RuleContentType.series]) {
    for (final scenario in ['ready', 'unavailable', 'stalled', 'cancelled']) {
      test('quick ${type.name} checks past three risky mirrors '
          '($scenario)', () async {
        final movie = type == RuleContentType.movie;
        final subject = _videoSubject(type);
        final label = movie ? '正片' : '第1集';
        final cancel = RulePlaybackCancellationToken();
        final stalled = scenario == 'stalled' || scenario == 'cancelled';
        final cleanAvailable = scenario != 'unavailable';
        final release = Completer<void>();
        final pending = Completer<void>();
        var cleanRequests = 0;
        addTearDown(() => release.complete());
        final client = MockClient((request) async {
          final uri = request.url;
          if (uri.host == 'api.example.com') {
            return http.Response(
              jsonEncode({
                'list': [
                  {
                    'vod_name': subject.title,
                    'type_name': type.label,
                    'vod_play_from': ['a', 'b', 'c', 'd'].join(r'$$$'),
                    'vod_play_url': [
                      for (final i in [1, 2, 3])
                        '$label\$https://play.modujx$i.test/$i.m3u8',
                      '$label\$https://cdn.example.com/clean.m3u8',
                    ].join(r'$$$'),
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (stalled && (uri.path == '/2.m3u8' || uri.path == '/3.m3u8')) {
            if (!pending.isCompleted) pending.complete();
            await release.future;
            return http.Response('cancelled', 503);
          }
          if (uri.host == 'cdn.example.com') cleanRequests++;
          if (!cleanAvailable && uri.host == 'cdn.example.com') {
            return http.Response('not found', 404);
          }
          return uri.path.endsWith('.m3u8')
              ? _playableHls()
              : _playableSegment();
        });
        final resolver = RulePlaybackResolver(client: client);
        addTearDown(resolver.clearCaches);
        final lookup = resolver.resolveRule(
          rule: _jsonApiRule.copyWith(contentType: type),
          subject: subject,
          episode: _firstEpisode,
          verifyPlayable: false,
          cancellationToken: cancel,
        );
        if (scenario == 'cancelled') {
          await pending.future.timeout(const Duration(seconds: 1));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          cancel.cancel();
          final lines = await lookup.timeout(const Duration(milliseconds: 500));
          expect(lines.any((line) => line.available), isFalse);
          expect(cleanRequests, 0);
          return;
        }
        final lines = await lookup;
        expect(lines.single.available, isTrue);
        expect(
          LocalRouteRanker.instance.adRisk(lines.single),
          cleanAvailable ? RouteAdRisk.unknown : RouteAdRisk.burnedIn,
        );
        if (cleanAvailable) {
          expect(lines.single.url, 'https://cdn.example.com/clean.m3u8');
        }
      });
    }
  }

  for (final nextHost in ['regular', 'dbokutv', 'bfvvs']) {
    test(
      'quick multi-route lookup considers a pending $nextHost sibling',
      () async {
        final hosts = ['bfvvs', nextHost, 'xluuss', 'fourth'];
        var fourth = false;
        final client = MockClient((request) async {
          final uri = request.url;
          if (uri.host == 'api.example.com') {
            return http.Response(
              jsonEncode({
                'list': [
                  {
                    'vod_name': _subject.title,
                    'vod_play_from': ['a', 'b', 'c', 'd'].join(r'$$$'),
                    'vod_play_url': [
                      for (final (i, host) in hosts.indexed)
                        '第2集\$https://test.$host.test/$i.m3u8',
                    ].join(r'$$$'),
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (uri.path == '/3.m3u8') fourth = true;
          if (uri.path == '/1.m3u8') {
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          return uri.path.endsWith('.m3u8')
              ? _playableHls()
              : _playableSegment();
        });
        final resolver = RulePlaybackResolver(client: client);
        addTearDown(resolver.clearCaches);
        final lines = await resolver
            .resolveRule(
              rule: _jsonApiRule,
              subject: _subject,
              episode: _episode,
              verifyPlayable: false,
            )
            .timeout(const Duration(milliseconds: 920));
        expect(lines.single.available, isTrue);
        // All three of the starting routes can be manual-only. In that
        // case a regular fourth route must not be hidden from quick play.
        final needAnother = nextHost == 'bfvvs';
        final expected = needAnother ? 'fourth' : nextHost;
        expect(Uri.parse(lines.single.url!).host, 'test.$expected.test');
        expect(fourth, needAnother);
      },
    );
  }

  test(
    'TVBox JSON API resolves the requested episode into a playable line',
    () async {
      final client = MockClient((request) async {
        if (request.url.host == 'cdn.example.com') {
          if (request.url.path.endsWith('.m3u8')) return _playableHls();
          return _playableSegment();
        }
        expect(request.url.host, 'api.example.com');
        expect(request.url.queryParameters['wd'], '测试番剧');
        return http.Response(
          '''
{
  "code": 1,
  "list": [
    {
      "vod_id": 7,
      "vod_name": "测试番剧",
      "vod_play_from": "直连",
      "vod_play_url": "第1集\$https://cdn.example.com/ep1.m3u8#第2集\$https://cdn.example.com/ep2.m3u8"
    }
  ]
}
''',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final resolver = RulePlaybackResolver(client: client);

      final lines = await resolver.resolveRule(
        rule: _jsonApiRule,
        subject: _subject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/ep2.m3u8');
      expect(lines.single.providerName, '测试 JSON 源');
      expect(lines.single.format, 'HLS');
    },
  );
}

http.Response _playableHls() => http.Response(
  '#EXTM3U\n#EXTINF:10.0,\nsegment.ts\n#EXT-X-ENDLIST\n',
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

http.Response _playableSegment([int? total]) {
  final bytes = List<int>.filled(188 * 2, 0);
  bytes[0] = 0x47;
  bytes[188] = 0x47;
  return http.Response.bytes(
    bytes,
    206,
    headers: {
      'content-type': 'video/mp2t',
      if (total != null) 'content-range': 'bytes 0-${bytes.length - 1}/$total',
    },
  );
}

final _jsonApiRule = RulePlugin(
  id: 'custom:tvbox:json',
  name: '测试 JSON 源',
  version: '1.0',
  source: RuleSourceKind.tvbox,
  contentType: RuleContentType.anime,
  engine: 'tvbox-json-api',
  updatedAt: DateTime(2026, 7, 13),
  qualityScore: 80,
  tags: const ['TVBox', 'JSON API'],
  baseUrl: 'https://api.example.com/api.php/provide/vod',
  searchUrl: 'https://api.example.com/api.php/provide/vod',
  searchable: true,
  quickSearch: true,
  filterable: false,
  permissionManifest: const RulePermissionManifest.untrusted(
    id: 'custom:tvbox:json',
    name: '测试 JSON 源',
    version: '1.0',
    engine: 'tvbox-json-api',
    contentTypes: ['anime'],
    pageDomains: ['api.example.com'],
    mediaDomains: ['cdn.example.com'],
    customReferer: true,
  ),
);

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全12集',
  categories: [AnimeCategory(name: '动画')],
  tags: [AnimeTag(name: '番剧')],
  totalEpisodes: 12,
);

AnimeSubject _videoSubject(RuleContentType type) => AnimeSubject.fromJson({
  ..._subject.toJson(),
  'source': type == RuleContentType.movie ? 'tmdb:movie:7' : 'tmdb:tv:7',
  'platform': type.label,
  'title': '测试${type.label}',
  'categories': [],
  'tags': [],
  'totalEpisodes': type == RuleContentType.movie ? 1 : 12,
});

final _firstEpisode = AnimeEpisode.fromJson({
  ..._episode.toJson(),
  'number': 1,
});

const _episode = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '第二集',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '第二集',
);

Map<String, String> _filmItem(String title, String type, String year) => {
  'vod_name': title,
  'type_name': type,
  'vod_year': year,
  'vod_play_url': r'正片$https://cdn.example.com/movie.m3u8',
};

Future<List<PlaybackLine>> _resolveFilm(
  List<String> probes,
  Map<String, Object> Function(int page) catalog,
) {
  final client = MockClient((request) async {
    if (request.url.host == 'cdn.example.com') {
      probes.add(request.url.path);
      return request.url.path.endsWith('.m3u8')
          ? _playableHls()
          : _playableSegment();
    }
    return http.Response(
      jsonEncode(catalog(int.parse(request.url.queryParameters['pg'] ?? '1'))),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
  final film = AnimeSubject.fromJson({
    ..._subject.toJson(),
    'title': '功夫',
    'originalTitle': '功夫',
    'platform': '电影',
    'source': 'tmdb:movie:9470',
    'date': '2004-02-10',
    'totalEpisodes': 1,
  });
  return RulePlaybackResolver(client: client).resolveRule(
    rule: _jsonApiRule.copyWith(
      contentType: RuleContentType.movie,
      rawConfig: const {'searchAction': 'detail'},
    ),
    subject: film,
    episode: AnimeEpisode.fromJson({..._episode.toJson(), 'number': 1}),
  );
}
