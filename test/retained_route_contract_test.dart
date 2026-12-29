import 'dart:convert';
import 'dart:io';

import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart'
    show mergePlaybackLines;
import 'package:anime/src/rules/drpy_runtime.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _first = 'registered:0123456789abcdef01234567';
const _second = 'registered:111111111111111111111111';
const _media = 'https://media.example.test/feature.mp4';
const _subject = AnimeSubject(
  id: 1,
  title: '测试作品',
  originalTitle: 'Test Show',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2024',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 12,
  source: 'bangumi',
);
const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '第1集',
  airdate: null,
  duration: '',
  description: '',
);

Future<List<PlaybackLine>> _inventory(List<String> ids) async {
  final client = MockClient(
    (_) async => http.Response(
      jsonEncode([
        for (final id in ids)
          {
            'inventory_source_id': id,
            'provider_id': 'shared',
            'line_id': 'shared-line',
            'source': 'maccms:shared',
            'url': _media,
            'available': false,
            'status': 'client_probe_required',
          },
      ]),
      200,
    ),
  );
  addTearDown(client.close);
  return ZelunaBackendPlaybackRepository(
    baseUrl: 'https://catalog.example.test',
    client: client,
  ).linesForEpisodeMode(_subject, _episode, expandAll: true);
}

void main() {
  test(
    'equal provider, URL and line ID do not collapse registered sources',
    () async {
      final lines = await _inventory([_first, _second]);
      expect(lines.map((line) => line.id).toSet(), hasLength(2));
      expect(
        mergePlaybackLines(lines).map((line) => line.sourceInventoryId),
        unorderedEquals([_first, _second]),
      );
    },
  );

  test('merging repeated snapshots keeps distinct routes on one source', () {
    PlaybackLine route(String id, String inventoryId) => PlaybackLine(
      id: id,
      episodeId: _episode.id,
      providerId: 'shared',
      providerName: '测试来源',
      sourceInventoryId: inventoryId,
      title: '共享媒体',
      quality: '',
      format: 'mp4',
      url: _media,
    );
    final snapshot = [
      route('a', _first),
      route('b', _first),
      route('c', _second),
    ];
    expect(
      mergePlaybackLines([...snapshot, ...snapshot]).map((line) => line.id),
      unorderedEquals(['a', 'b', 'c']),
    );
  });

  // Both MP4 responses carry exactly the same valid 8 KiB prefix. The full
  // length in Content-Range, not the sample length, identifies a short clip.
  for (final (label, length, playable) in const [
    ('short file', 614400, false),
    ('full file', 412 * 1024 * 1024, true),
    ('HTML 200', null, false),
  ]) {
    test(
      'inventory candidate requires client verification of $label',
      () async {
        final candidate = (await _inventory([_first])).single;
        expect(candidate.episodeId, _episode.id);
        expect(candidate.available, isFalse);
        expect(candidate.requiresClientProbe, isTrue);
        expect(candidate.publicHttpOnly, isTrue);
        final seen = <Uri>[];
        final client = MockClient((request) async {
          seen.add(request.url);
          if (length == null) {
            return http.Response(
              '<html>blocked</html>',
              200,
              headers: {'content-type': 'text/html'},
            );
          }
          final sample = List<int>.filled(8192, 0)
            ..setRange(0, 12, [
              0,
              0,
              0,
              24,
              102,
              116,
              121,
              112,
              105,
              115,
              111,
              109,
            ]);
          return http.Response.bytes(
            sample,
            206,
            headers: {
              'content-type': 'video/mp4',
              'content-range': 'bytes 0-8191/$length',
            },
          );
        });
        addTearDown(client.close);
        final verified = await RulePlaybackResolver(
          client: client,
          drpyPublicClient: client,
          drpyRuntime: DrpyRuntime(
            addressLookup: (_) async => [InternetAddress('93.184.216.34')],
          ),
        ).verifyPlaybackLine(line: candidate, forceRefresh: true);
        expect(seen, isNotEmpty);
        expect(seen, everyElement(Uri.parse(_media)));
        expect(verified.sourceInventoryId, _first);
        expect(verified.episodeId, _episode.id);
        expect(verified.available, playable);
        expect(verified.clientVerified, playable);
      },
    );
  }
}
