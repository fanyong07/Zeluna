import 'dart:convert';

import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('后端目录把稳定 ID 映射为客户端作品身份', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/home/tv');
      expect(request.url.queryParameters['limit'], '240');
      return _jsonResponse([
        {
          'stable_id': 'tmdb:tv:42',
          'title': '测试剧集',
          'original_title': 'Test Series',
          'summary': '简介',
          'cover_url': 'https://img.example/poster.jpg',
          'banner_url': 'https://img.example/backdrop.jpg',
          'date': '2026-01-01',
          'language': 'zh',
          'region': 'CN',
          'status': 'Returning Series',
          'genres': ['剧情'],
          'total_episodes': 12,
          'rating': 8.5,
          'rating_count': 100,
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final subjects = await repository.home(SubjectContentType.series);

    expect(subjects, hasLength(1));
    expect(subjects.single.id, 42);
    expect(subjects.single.source, 'tmdb:series:42');
    expect(stableSubjectId(subjects.single), 'tmdb:tv:42');
    expect(subjects.single.categories.single.name, '剧情');
  });

  test('首页候选保留服务端榜单证据且兼容时间戳', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/home/movie');
      expect(request.url.queryParameters['limit'], '240');
      return _jsonResponse([
        {
          'stable_id': 'tmdb:movie:99',
          'title': '榜单电影',
          'genres': ['科幻'],
          'external_ids': {'imdb': 'tt1234567'},
          'ranking': {
            'batchId': 'tmdb:movie:1770000000123',
            'rankedAt': 1770000000.123,
            'globalScore': 0.875,
            'lists': [
              {'provider': 'tmdb', 'kind': 'trending_week', 'rank': 2},
              {'provider': 'tmdb', 'kind': 'popular', 'rank': 5},
              {'provider': '', 'kind': 'invalid', 'rank': 1},
              {'provider': 'tmdb', 'kind': 'invalid', 'rank': 0},
            ],
          },
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final candidates = await repository.homeCandidates(
      SubjectContentType.movie,
    );

    expect(candidates, hasLength(1));
    final candidate = candidates.single;
    expect(candidate.subject.title, '榜单电影');
    expect(candidate.contentType, SubjectContentType.movie);
    expect(candidate.evidence.batchId, 'tmdb:movie:1770000000123');
    expect(
      candidate.evidence.rankedAt,
      DateTime.fromMillisecondsSinceEpoch(1770000000123, isUtc: true),
    );
    expect(candidate.evidence.globalScore, 0.875);
    expect(candidate.evidence.lists, hasLength(2));
    expect(candidate.evidence.lists.first.provider, 'tmdb');
    expect(candidate.evidence.lists.first.kind, 'trending_week');
    expect(candidate.evidence.lists.first.rank, 2);
    expect(candidate.externalIds, {'imdb': 'tt1234567'});
  });

  test('旧 home 接口保持只返回作品的兼容行为', () async {
    final client = MockClient((request) async {
      return _jsonResponse([
        {
          'stable_id': 'bangumi:123',
          'title': '兼容动画',
          'genres': const [],
          'ranking': {
            'batchId': 'bangumi:anime:test',
            'rankedAt': '2026-08-09T00:00:00Z',
            'globalScore': 0.9,
            'lists': const [],
          },
        },
      ]);
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final subjects = await repository.home(SubjectContentType.anime);

    expect(subjects, hasLength(1));
    expect(subjects.single.title, '兼容动画');
  });
  test('客户端不会缓存后台返回的轻量目录记录', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '测试动画',
        'summary': '',
        'genres': const [],
        'total_episodes': 0,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    expect(await repository.detail(_bangumiSubject()), isNull);
  });

  test('后台只返回部分真实分集时保留已加载分集和总集数', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '分批加载的动画',
        'genres': const ['剧情'],
        'total_episodes': 1350,
        'episodes': [
          _episodeJson(number: 39, title: '第三十九集'),
          _episodeJson(number: 40, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.totalEpisodes, 1350);
    expect(detail.episodes.map((episode) => episode.number), [39, 40]);
    expect(detail.episodes.map((episode) => episode.title), ['第三十九集', '第四十集']);
  });

  test('后台部分详情没有声明总集数时不把窗口末集误报成总集数', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '未完成详情',
        'genres': const [],
        'total_episodes': 0,
        'episodes': [
          _episodeJson(number: 39, title: '第三十九集'),
          _episodeJson(number: 40, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.totalEpisodes, 0);
    expect(detail.episodes.map((episode) => episode.displayNumber), [39, 40]);
  });

  test('有季号但缺少季内集号时不会把绝对集号改成第一二集', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'tmdb:tv:42',
        'title': '跨季测试剧集',
        'genres': const [],
        'total_episodes': 40,
        'episodes': [
          _episodeJson(number: 39, season: 2, title: '第三十九集'),
          _episodeJson(number: 40, season: 2, title: '第四十集'),
        ],
        'detail_complete': false,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 42,
      title: '跨季测试剧集',
      originalTitle: 'Seasoned Test Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:42',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes.map((episode) => episode.number), [39, 40]);
    expect(detail.episodes.map((episode) => episode.seasonEpisodeNumber), [
      null,
      null,
    ]);
  });

  test(
    'Bangumi source episode id keeps detail and metadata episode identity aligned',
    () async {
      final client = MockClient((request) async {
        return _jsonResponse({
          'stable_id': 'bangumi:316247',
          'title': 'Re:Zero part two',
          'genres': const [],
          'total_episodes': 50,
          'episodes': [
            {
              'number': 39,
              'source_episode_id': '994750',
              'season_episode_number': 1,
              'title': 'Part episode 1',
            },
          ],
          'detail_complete': false,
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail = await repository.detail(_bangumiSubject());
      expect(detail, isNotNull);
      expect(
        detail!.episodes.single.stableKey,
        'bangumi:316247:episode:994750',
      );
      expect(detail.episodes.single.id, 994750);
    },
  );

  test(
    'complete local Bangumi split part exposes local total while preserving source numbers',
    () async {
      final client = MockClient((request) async {
        return _jsonResponse({
          'stable_id': 'bangumi:316247',
          'title': 'Re:Zero part two',
          'genres': const [],
          'total_episodes': 50,
          'episodes': [
            for (var index = 1; index <= 12; index++)
              {
                'number': index + 38,
                'source_episode_id': '${994749 + index}',
                'season_episode_number': index,
                'title': 'Part episode $index',
              },
          ],
          'detail_complete': false,
        });
      });
      addTearDown(client.close);
      final repository = ZelunaBackendCatalogRepository(
        baseUrl: 'https://backend.example',
        client: client,
      );
      final detail = await repository.detail(_bangumiSubject());
      expect(detail, isNotNull);
      expect(detail!.subject.totalEpisodes, 12);
      expect(detail.episodes.map((episode) => episode.number), [
        for (var index = 39; index <= 50; index++) index,
      ]);
      expect(detail.episodes.map((episode) => episode.displayNumber), [
        for (var index = 1; index <= 12; index++) index,
      ]);
    },
  );

  test('完整后台详情会补齐简介分类和占位集数', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/bangumi:590786');
      return _jsonResponse({
        'stable_id': 'bangumi:590786',
        'title': '测试动画',
        'summary': '完整中文简介',
        'region': '日本',
        'genres': const ['冒险', '奇幻'],
        'total_episodes': 12,
        'episodes': const [],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );

    final detail = await repository.detail(_bangumiSubject());

    expect(detail, isNotNull);
    expect(detail!.subject.summary, '完整中文简介');
    expect(detail.subject.categories.map((item) => item.name), ['冒险', '奇幻']);
    expect(detail.episodes, hasLength(12));
  });

  test('TMDB 剧集按季和季内集号保留稳定 identity', () async {
    var responseIndex = 0;
    final responses = [
      [
        _episodeJson(number: 1, season: 2, seasonEpisode: 1, title: '第二季第一集'),
        _episodeJson(number: 1, season: 1, seasonEpisode: 1, title: '第一季第一集'),
        _episodeJson(number: 2, season: 2, seasonEpisode: 2, title: '第二季第二集'),
        _episodeJson(number: 2, season: 1, seasonEpisode: 2, title: '第一季第二集'),
      ],
      [
        _episodeJson(number: 2, season: 1, seasonEpisode: 2, title: '第一季第二集'),
        _episodeJson(number: 2, season: 2, seasonEpisode: 2, title: '第二季第二集'),
        _episodeJson(number: 1, season: 1, seasonEpisode: 1, title: '第一季第一集'),
        _episodeJson(number: 1, season: 2, seasonEpisode: 1, title: '第二季第一集'),
      ],
    ];
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/tmdb:tv:42');
      final episodes = responses[responseIndex++];
      return _jsonResponse({
        'stable_id': 'tmdb:tv:42',
        'title': '测试剧集',
        'genres': const [],
        'total_episodes': 4,
        'episodes': episodes,
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 42,
      title: '测试剧集',
      originalTitle: 'Test Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:42',
    );

    final first = await repository.detail(subject);
    final second = await repository.detail(subject);

    expect(first, isNotNull);
    expect(second, isNotNull);
    expect(first!.episodes, hasLength(4));
    expect(second!.episodes, hasLength(4));

    Map<String, AnimeEpisode> bySeasonEpisode(AnimeDetailBundle detail) => {
      for (final episode in detail.episodes)
        '${episode.seasonNumber}x${episode.seasonEpisodeNumber}': episode,
    };

    final firstByIdentity = bySeasonEpisode(first);
    final secondByIdentity = bySeasonEpisode(second);
    expect(firstByIdentity.keys, containsAll(['1x1', '1x2', '2x1', '2x2']));
    expect(firstByIdentity, hasLength(4));
    for (final key in firstByIdentity.keys) {
      expect(secondByIdentity[key]!.id, firstByIdentity[key]!.id);
      expect(
        secondByIdentity[key]!.identityKey(subjectKey: subject.identityKey),
        firstByIdentity[key]!.identityKey(subjectKey: subject.identityKey),
      );
    }
    expect(
      firstByIdentity.values.map((episode) => episode.id).toSet(),
      hasLength(4),
    );
  });

  test('缺少季内集号时仍按季隔离相同绝对集号', () async {
    final client = MockClient((request) async {
      return _jsonResponse({
        'stable_id': 'tmdb:tv:43',
        'title': '缺少季内号的剧集',
        'genres': const [],
        'total_episodes': 2,
        'episodes': [
          _episodeJson(number: 1, season: 1, title: '第一季第一集'),
          _episodeJson(number: 1, season: 2, title: '第二季第一集'),
        ],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 43,
      title: '缺少季内号的剧集',
      originalTitle: 'Missing Relative Episode Series',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: 'TV',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:series:43',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes, hasLength(2));
    expect(detail.episodes.map((episode) => episode.seasonNumber), [1, 2]);
    expect(detail.episodes.map((episode) => episode.id).toSet(), hasLength(2));
  });

  test('TMDB 电影详情始终只保留一个正片项', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/v3/catalog/subject/tmdb:movie:99');
      return _jsonResponse({
        'stable_id': 'tmdb:movie:99',
        'title': '测试电影',
        'genres': const [],
        'total_episodes': 3,
        'episodes': [
          _episodeJson(number: 7, title: '正片'),
          _episodeJson(number: 2, title: '错误重复项'),
        ],
        'detail_complete': true,
      });
    });
    addTearDown(client.close);
    final repository = ZelunaBackendCatalogRepository(
      baseUrl: 'https://backend.example',
      client: client,
    );
    const subject = AnimeSubject(
      id: 99,
      title: '测试电影',
      originalTitle: 'Test Movie',
      summary: '',
      coverUrl: null,
      bannerUrl: null,
      date: null,
      platform: '电影',
      language: 'zh',
      region: 'CN',
      status: '',
      categories: [],
      tags: [],
      totalEpisodes: 0,
      source: 'tmdb:movie:99',
    );

    final detail = await repository.detail(subject);

    expect(detail, isNotNull);
    expect(detail!.episodes, hasLength(1));
    expect(detail.subject.totalEpisodes, 1);
    expect(detail.episodes.single.number, 1);
    expect(detail.episodes.single.title, '正片');
  });
}

AnimeSubject _bangumiSubject() => const AnimeSubject(
  id: 590786,
  title: '测试动画',
  originalTitle: 'Test Anime',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: 'TV',
  language: 'ja',
  region: '日本',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 0,
);

http.Response _jsonResponse(Object value) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(value)),
    200,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

Map<String, Object?> _episodeJson({
  required int number,
  int? season,
  int? seasonEpisode,
  required String title,
}) => {
  'number': number,
  'season_number': ?season,
  'episode_number': ?seasonEpisode,
  'title': title,
};
