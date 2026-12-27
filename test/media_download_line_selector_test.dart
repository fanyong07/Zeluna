import 'package:anime/src/data/media_download_line_selector.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final slot = AnimeEpisode.fromJson({
    'id': 8,
    'subjectId': 12,
    'number': 8,
    'title': '风沙将至',
    'duration': '00:20:26',
  });
  PlaybackLine version(
    String name,
    double? seconds, {
    String runtime = '00:20:26',
    String format = 'hls',
    bool live = false,
  }) => PlaybackLine(
    id: name,
    episodeId: slot.id,
    providerId: 'inventory',
    providerName: '源A',
    title: name,
    format: format,
    quality: '1080p',
    catalogRuntime: runtime,
    serverVerified: true,
    available: true,
    isLive: live,
    vodSeconds: seconds,
    url: 'https://media.example/$name.${format == 'hls' ? 'm3u8' : 'mp4'}',
  );
  List<String> choices(List<PlaybackLine> lines, {bool film = false}) =>
      automaticDownloadCandidates(
        lines,
        subject: AnimeSubject.fromJson({
          'id': 12,
          'source': 'bangumi',
          'title': '作品',
          'platform': film ? '剧场版' : 'TV',
          'totalEpisodes': film ? 1 : 15,
        }),
        episode: slot,
        now: DateTime.utc(2026),
      ).map((line) => line.id).toList();

  test('a suspicious long substitute cannot win an automatic download', () {
    final substitute = version('wrong', 6739.983, format: 'mp4');
    final normal = version('correct', 1227);
    expect(choices([substitute, normal]), ['correct']);
    expect(choices([substitute, version('wrong-hls', 6739.983)]), isEmpty);
    expect(
      choices([
        normal,
        version('credits', 1605),
        version('unknown', null),
        version('placeholder', 6739.983, runtime: '24:00'),
        version('live', 1227, live: true),
      ]),
      ['correct', 'credits', 'unknown', 'placeholder'],
    );
    expect(substitute.available, isTrue);
  });
  test('feature mismatches stay out of automatic downloads', () {
    const runtime = '02:12:00';
    expect(
      choices([
        version('other', 6739.983, runtime: runtime),
        version('feature', 7900, runtime: runtime),
      ], film: true),
      ['feature'],
    );
  });
  test('a query filename cannot hide a playlist or enable DASH', () {
    PlaybackLine line(String path, String format) => PlaybackLine(
      id: 'download',
      episodeId: 1,
      providerId: 'one',
      providerName: 'One',
      title: 'Example',
      quality: 'auto',
      format: format,
      url: 'https://media.example/$path',
      available: true,
    );

    final hls = line('list.m3u8?name=movie.mp4', 'HLS');
    final dash = line('movie.mp4?format=mpd', 'MP4');
    final actualFile = line('movie.mp4?type=m3u8', 'MP4');
    final lines = [hls, dash, actualFile];
    expect(singleFileDownloadCandidates(lines), [actualFile]);
    expect(hlsDownloadCandidates(lines), [hls]);
    expect(isSegmentedDownloadLine(dash), isTrue);
  });

  test('extensionless MPEGURL streams enter only the HLS queue', () {
    const line = PlaybackLine(
      id: 'hls',
      episodeId: 1,
      providerId: 'one',
      providerName: 'One',
      title: 'HLS',
      quality: 'auto',
      format: 'application/vnd.apple.mpegurl',
      url: 'https://cdn.example/play',
      available: true,
    );
    expect(isSegmentedDownloadLine(line), isTrue);
    expect(singleFileDownloadCandidates([line]), isEmpty);
    expect(hlsDownloadCandidates([line]), [line]);
  });

  test('single-file download candidates prefer direct media and skip HLS', () {
    final lines = singleFileDownloadCandidates(const [
      PlaybackLine(
        id: 'hls',
        episodeId: 1,
        providerId: 'one',
        providerName: 'HLS first',
        title: 'HLS',
        quality: '1080p',
        format: 'HLS',
        url: 'https://cdn.example/master.m3u8',
        available: true,
      ),
      PlaybackLine(
        id: 'unknown',
        episodeId: 1,
        providerId: 'two',
        providerName: 'Unknown API',
        title: 'Unknown',
        quality: '720p',
        format: 'unknown',
        url: 'https://cdn.example/play?id=1',
        available: true,
      ),
      PlaybackLine(
        id: 'mp4',
        episodeId: 1,
        providerId: 'three',
        providerName: 'Direct MP4',
        title: 'MP4',
        quality: '720p',
        format: 'MP4',
        url: 'https://cdn.example/video.mp4?token=1',
        available: true,
      ),
    ]);

    expect(lines.map((item) => item.id), ['mp4', 'unknown']);
    expect(
      hlsDownloadCandidates(const [
        PlaybackLine(
          id: 'hls',
          episodeId: 1,
          providerId: 'one',
          providerName: 'HLS first',
          title: 'HLS',
          quality: '1080p',
          format: 'HLS',
          url: 'https://cdn.example/master.m3u8',
          available: true,
        ),
      ]).single.id,
      'hls',
    );
  });

  test('manifest query parameters are recognized as segmented media', () {
    const line = PlaybackLine(
      id: 'query-hls',
      episodeId: 1,
      providerId: 'one',
      providerName: 'HLS',
      title: 'HLS',
      quality: 'auto',
      format: 'unknown',
      url: 'https://cdn.example/play?type=m3u8&id=1',
      available: true,
    );

    expect(isSegmentedDownloadLine(line), isTrue);
    expect(singleFileDownloadCandidates(const [line]), isEmpty);
  });
}
