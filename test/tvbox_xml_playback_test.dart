import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final (name, body, miss) in [
    ('empty RSS', '<rss><list/></rss>', true),
    ('bare list', '<list/>', true),
    ('error page', '<error>temporarily blocked</error>', false),
    (
      'XHTML challenge',
      '<html><body>verification required</body></html>',
      false,
    ),
    ('XHTML video', '<html><body><video src="promo"/></body></html>', false),
    ('RSS error', '<rss><list><error>unavailable</error></list></rss>', false),
  ]) {
    test(
      'only a catalogue can report a clean XML search miss: $name',
      () async {
        final resolver = RulePlaybackResolver(
          client: MockClient(
            (_) async => http.Response(
              body,
              200,
              headers: {'content-type': 'text/xml; charset=utf-8'},
            ),
          ),
        );
        addTearDown(resolver.clearCaches);
        final lines = await resolver.resolveRule(
          rule: _xmlApiRule,
          subject: _subject,
          episode: _episode,
        );
        expect(lines.any((l) => l.available), isFalse);
        expect(
          lines.any(
            (l) => l.diagnosticStatus == PlaybackDiscoveryStatus.searchMiss,
          ),
          miss,
        );
      },
    );
  }

  test(
    'TVBox XML API resolves the requested episode into a playable line',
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
<rss version="5.1">
  <list page="1" pagecount="1" pagesize="20" recordcount="1">
    <video>
      <id>7</id>
      <name><![CDATA[测试番剧]]></name>
      <dl>
        <dd flag="直连"><![CDATA[第1集\$https://cdn.example.com/ep1.m3u8#第2集\$https://cdn.example.com/ep2.m3u8]]></dd>
      </dl>
    </video>
  </list>
</rss>
''',
          200,
          headers: {'content-type': 'text/xml; charset=utf-8'},
        );
      });
      final resolver = RulePlaybackResolver(client: client);

      final lines = await resolver.resolveRule(
        rule: _xmlApiRule,
        subject: _subject,
        episode: _episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.available, isTrue);
      expect(lines.single.url, 'https://cdn.example.com/ep2.m3u8');
      expect(lines.single.providerName, '测试 XML 源');
      expect(lines.single.format, 'HLS');
    },
  );

  test('XML area separates same-title series before media probes', () async {
    final probes = <String>[];
    final client = MockClient((request) async {
      if (request.url.host == 'cdn.example.com') {
        if (!request.url.path.endsWith('.m3u8')) return _playableSegment();
        probes.add(request.url.path);
        return _playableHls();
      }
      return http.Response(
        r'''<rss><list>
          <video><name>远星</name><type>电视剧</type><area>美国</area>
            <dl><dd>第2集$https://cdn.example.com/other.m3u8</dd></dl></video>
          <video><name>远星</name><type>电视剧</type><area>中国大陆</area>
            <dl><dd>第2集$https://cdn.example.com/correct.m3u8</dd></dl></video>
        </list></rss>''',
        200,
        headers: {'content-type': 'text/xml; charset=utf-8'},
      );
    });
    final resolver = RulePlaybackResolver(client: client);
    addTearDown(resolver.clearCaches);
    await resolver.resolveRule(
      rule: _xmlApiRule.copyWith(contentType: RuleContentType.series),
      subject: AnimeSubject.fromJson({
        ..._subject.toJson(),
        'source': 'tmdb:tv:7',
        'title': '远星',
        'originalTitle': '远星',
        'region': 'CN',
        'platform': '电视剧',
        'categories': [],
        'tags': [],
      }),
      episode: _episode,
    );
    expect(probes.toSet(), {'/correct.m3u8'});
  });

  test('TVBox detail lookup falls back from detail to videolist', () async {
    var failedDetailRequests = 0;
    var successfulDetailRequests = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'cdn.example.com') {
        if (request.url.path.endsWith('.m3u8')) return _playableHls();
        return _playableSegment();
      }
      final hasVodId = request.url.queryParameters['ids'] == '7';
      if (!hasVodId) {
        return http.Response(
          '''
<rss><list><video><id>7</id><name><![CDATA[测试番剧]]></name></video></list></rss>
''',
          200,
          headers: {'content-type': 'text/xml; charset=utf-8'},
        );
      }
      if (request.url.queryParameters['ac'] == 'detail') {
        failedDetailRequests++;
        return http.Response('unsupported', 500);
      }
      successfulDetailRequests++;
      return http.Response(
        '''
<rss>
  <list>
    <video>
      <id>7</id>
      <name><![CDATA[测试番剧]]></name>
      <dl>
        <dd flag="直连"><![CDATA[第1集\$https://cdn.example.com/ep1.m3u8#第2集\$https://cdn.example.com/ep2.m3u8]]></dd>
      </dl>
    </video>
  </list>
</rss>
''',
        200,
        headers: {'content-type': 'text/xml; charset=utf-8'},
      );
    });
    final resolver = RulePlaybackResolver(client: client);

    final lines = await resolver.resolveRule(
      rule: _xmlApiRule,
      subject: _subject,
      episode: _episode,
    );

    expect(failedDetailRequests, 1);
    expect(successfulDetailRequests, 1);
    expect(lines, hasLength(1));
    expect(lines.single.available, isTrue);
    expect(lines.single.url, 'https://cdn.example.com/ep2.m3u8');
  });
}

http.Response _playableHls() => http.Response(
  '#EXTM3U\n#EXTINF:10.0,\nsegment.ts\n#EXT-X-ENDLIST\n',
  200,
  headers: {'content-type': 'application/vnd.apple.mpegurl'},
);

http.Response _playableSegment() {
  final bytes = List<int>.filled(188 * 2, 0);
  bytes[0] = 0x47;
  bytes[188] = 0x47;
  return http.Response.bytes(
    bytes,
    206,
    headers: {'content-type': 'video/mp2t'},
  );
}

final _xmlApiRule = RulePlugin(
  id: 'custom:tvbox:xml',
  name: '测试 XML 源',
  version: '1.0',
  source: RuleSourceKind.tvbox,
  contentType: RuleContentType.anime,
  engine: 'tvbox-xml-api',
  updatedAt: DateTime(2026, 7, 18),
  qualityScore: 80,
  tags: const ['TVBox', 'XML API'],
  baseUrl: 'https://api.example.com/api.php/provide/vod/at/xml/',
  searchUrl: 'https://api.example.com/api.php/provide/vod/at/xml/',
  searchable: true,
  quickSearch: true,
  filterable: false,
  permissionManifest: const RulePermissionManifest.untrusted(
    id: 'custom:tvbox:xml',
    name: '测试 XML 源',
    version: '1.0',
    engine: 'tvbox-xml-api',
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

const _episode = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '第二集',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '第二集',
);
