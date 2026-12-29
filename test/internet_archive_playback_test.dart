import 'dart:convert';

import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'legacy Archive history and local files keep the same playback identity',
    () {
      final row = {
        'subject': {
          'source': 'archive:open:movie',
          'id': 1,
          'title': 'Open Movie',
          'platform': 'Movie',
          'totalEpisodes': 1,
        },
        'episode': {'id': 10, 'subjectId': 1, 'number': 1, 'title': '正片'},
        'updatedAt': '2026-01-01T00:00:00Z',
        'positionSeconds': 128,
        'durationSeconds': 600,
      };
      final history = LibraryEntry.fromJson(row);
      final restored = LibraryEntry.fromJson(
        jsonDecode(jsonEncode(history)) as Map<String, dynamic>,
      );
      final key = stableSubjectKey(source: 'archive', identifier: 'open:movie');
      expect(restored.subject.identityKey, key);
      expect(restored.subject.source, 'archive:open:movie');
      final task = MediaDownloadTask.fromJson({
        ...row,
        'id': 'saved-open-movie',
        'status': 'completed',
        'format': 'MP4',
        'localPath': '/movies/open_movie_1080p.mp4',
      });
      expect(task.subject.identityKey, key);
      expect(
        restored.resumePositionFor(task.episode),
        const Duration(seconds: 128),
      );
      expect(
        task.copyWith(verificationPending: true).localPlaybackLine,
        isNull,
      );
      final line = task.localPlaybackLine!;
      expect(line.episodeId, 10);
      expect(line.providerId, 'offline');
      expect(line.available, isTrue);
      expect(line.format, 'MP4');
      expect(Uri.parse(line.url!).scheme, 'file');
      expect(line.url, endsWith('/open_movie_1080p.mp4'));
    },
  );
}
