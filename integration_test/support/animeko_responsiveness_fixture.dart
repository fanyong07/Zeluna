import 'dart:convert';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/animeko_webview_sniffer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// A common URL rule contains a greedy prefix before an optional player link.
// A page with no such link must not block touch input or hide the JSON video.
const slowVideoPattern =
    r'(^https?://(?!.*https?://).+(\.mp4|m3u8).*)|(.+player/\?url=(?<v>.+))';
const fixtureVideoUrl = 'https://example.com/fixture.mp4';
const _subject = AnimeSubject(
  id: 1,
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
  totalEpisodes: 2,
);
const _episode = AnimeEpisode(
  id: 2,
  subjectId: 1,
  number: 2,
  title: '第2集',
  airdate: null,
  duration: '',
  description: '',
);

/// All requests, including the real media probe, go through MockClient.
Future<List<PlaybackLine>> resolveFixturePage({
  required String page,
  String pattern = slowVideoPattern,
  String nestedPattern = '',
  String nestedPage = '',
  String channelPattern = '',
  String channelName = '线路',
  RulePlaybackCancellationToken? cancellation,
  AnimekoWebViewSniffer? sniffer,
  void Function(String path)? onRequest,
}) {
  const search = 'https://example.com/search?wd={keyword}';
  final rule = RulePlugin(
    id: 'custom:animeko:fixture',
    name: 'Fixture',
    version: '1',
    source: RuleSourceKind.custom,
    contentType: RuleContentType.anime,
    engine: 'animeko-web-selector',
    updatedAt: DateTime.utc(2026),
    qualityScore: 80,
    tags: const [],
    baseUrl: 'https://example.com/',
    searchUrl: search,
    searchable: true,
    quickSearch: true,
    filterable: false,
    animeko: AnimekoWebSelectorConfig(
      searchUrl: search,
      subjectFormatId: 'a',
      channelFormatId: 'index-grouped',
      subjectA: const AnimekoSubjectAConfig(selectLists: '.result a'),
      channelFlattened: AnimekoChannelFlattenedConfig(
        selectChannelNames: '.channel',
        matchChannelName: channelPattern,
        selectEpisodeLists: '.playlist',
        selectEpisodesFromList: 'a',
        matchEpisodeSortFromName: r'第\s*(?<ep>\d+)',
      ),
      matchVideoUrl: pattern,
      enableNestedUrl: nestedPattern.isNotEmpty,
      matchNestedUrl: nestedPattern,
    ),
  );
  http.Response html(String value) => http.Response(
    value,
    200,
    headers: const {'content-type': 'text/html; charset=utf-8'},
  );
  final client = MockClient((request) async {
    final path = request.url.path;
    onRequest?.call(path);
    return switch (path) {
      '/search' => html('<div class="result"><a href="/detail">测试番剧</a></div>'),
      '/detail' => html(
        '<div class="channel">$channelName</div>'
        '<div class="playlist"><a href="/play">第2集</a></div>',
      ),
      '/play' => html(page),
      '/nested' => html(nestedPage),
      '/fixture.mp4' => http.Response.bytes(
        [0, 0, 0, 24, ...ascii.encode('ftyp'), ...List.filled(16, 0)],
        200,
        headers: const {'content-type': 'video/mp4'},
      ),
      _ => http.Response('not found', 404),
    };
  });
  return RulePlaybackResolver(
        client: client,
        animekoWebViewSniffer: sniffer ?? const _NoBrowser(),
      )
      .resolveRule(
        rule: rule,
        subject: _subject,
        episode: _episode,
        verifyPlayable: false,
        cancellationToken: cancellation,
      )
      .whenComplete(client.close);
}

class _NoBrowser implements AnimekoWebViewSniffer {
  const _NoBrowser();
  @override
  bool get supported => false;
  @override
  Future<AnimekoWebViewSniffResult?> sniff(
    AnimekoWebViewSniffRequest request,
  ) => throw StateError('The offline fixture must never launch a browser.');
}
