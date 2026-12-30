import 'dart:convert';

import 'package:anime/src/data/zeluna_backend_playback_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'a full anime response preserves old labels and separate same-host mirrors',
    () async {
      const subject = AnimeSubject(
        id: 554779,
        title: '学生会也有洞！',
        originalTitle: '',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: '2026',
        platform: 'TV',
        language: '',
        region: '',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 12,
      );
      const episode = AnimeEpisode(
        id: 554779001,
        subjectId: 554779,
        number: 1,
        title: '第1集',
        airdate: null,
        duration: '',
        description: '',
      );
      final base = [
        for (final (source, count) in [('A', 3), ('B', 3), ('C', 11), ('D', 3)])
          for (var n = 1; n <= count; n++) n == 1 ? '源$source' : '源$source-$n',
      ];
      final tags = [
        ...base,
        'ec-19',
        'ec-19-2',
        'ji-17',
        'mi-5-2',
        'mi-5-3',
        'mi-5-4',
        'mi-5-5',
        'mi-2',
        'mi-2-2',
        'mk-24-2',
        'mk-24-3',
        'mk-24-4',
        'mk-24-5',
        'fok-23',
        'mk-21',
        'mk-21-2',
        'ek-20',
        'ek-20-2',
        'jk-16',
        'jk-10',
        'fs-7',
        'mh-6',
        'mh-6-2',
        'mh-6-3',
        'mh-6-4',
        'es-6',
      ];
      final repo = ZelunaBackendPlaybackRepository(
        baseUrl: 'https://backend.example.com',
        client: MockClient(
          (request) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                for (final (i, tag) in tags.indexed)
                  {
                    'source': tag,
                    'tag': tag,
                    'catalog_source': '聚合线路',
                    'provider_id': tag,
                    'provider_name': tag,
                    'line_id': 'route:$i',
                    if (i >= base.length) 'origin_kind': 'anime_mirror',
                    'url': 'https://same.example.org/episode/$i.mp4',
                    'format': 'mp4',
                    'available': true,
                    'status': 'server_verified',
                    'size_bytes': 300000000,
                    'duration_seconds': 1420.1,
                  },
              ]),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      addTearDown(repo.dispose);
      final lines = await repo.linesForEpisodeMode(
        subject,
        episode,
        expandAll: true,
      );
      expect(lines, hasLength(46));
      expect(lines.map((l) => l.id).toSet(), hasLength(tags.length));
      final names = [
        ...base,
        '源H-19',
        '源H-19-2',
        '源M-17',
        '源F-5-2',
        '源F-5-3',
        '源F-5-4',
        '源F-5-5',
        '源F-2',
        '源F-2-2',
        '源E-24-2',
        '源E-24-3',
        '源E-24-4',
        '源E-24-5',
        '源K-23',
        '源E-21',
        '源E-21-2',
        '源I-20',
        '源I-20-2',
        '源N-16',
        '源N-10',
        '源L-7',
        '源G-6',
        '源G-6-2',
        '源G-6-3',
        '源G-6-4',
        '源J-6',
      ];
      expect(lines.map(playbackLineProviderLabel), unorderedEquals(names));
      expect(lines.map(playbackLineShortLabel), unorderedEquals(names));
      expect(lines.map((l) => l.providerId), unorderedEquals(tags));
      expect(
        lines.every(
          (l) => l.episodeId == episode.id && l.animeMirror && l.available,
        ),
        isTrue,
      );
    },
  );
}
