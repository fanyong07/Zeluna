import 'package:anime/src/player/video/hls_ad_cleaner.dart';
import 'package:flutter_test/flutter_test.dart';

const _head = '#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n';
const _end = '#EXT-X-ENDLIST\n';
String _run(int start, int count, {int seconds = 6, String path = ''}) => [
  for (var i = start; i < start + count; i++) '#EXTINF:$seconds,\n$path$i.ts\n',
].join();

void main() {
  final base = Uri.https('media.example.test', '/show/series.m3u8');
  for (final split in [false, true]) {
    test(
      'consecutive 2s action shots are not evidence of an insert ($split)',
      () async {
        final boundary = split ? '#EXT-X-DISCONTINUITY\n' : '';
        final text =
            '$_head${_run(0, 10)}$boundary${_run(10, 2, seconds: 2)}$boundary${_run(12, 10)}$_end';
        final cleaned = await cleanVerifiedHlsPlaylist(
          text,
          baseUri: base,
          prefixDigest: (_) async => fail('unexpected signature request'),
        );
        expect(cleaned.report.changed, isFalse);
        expect(cleaned.report.segmentsKept, 22);
        expect(cleaned.playlist, text);
      },
    );
  }
  test('short scenes on a failover CDN are retained', () {
    final vod =
        '$_head${_run(0, 20)}#EXT-X-DISCONTINUITY\n'
        '${_run(20, 2, path: "https://mirror.example.test/show/")}'
        '#EXT-X-DISCONTINUITY\n${_run(22, 20)}$_end';
    expect(cleanHlsPlaylist(vod, baseUri: base).report.changed, isFalse);
  });
  test('a chapter encoded in another directory is not a proven insert', () {
    final text =
        '$_head${_run(0, 20, path: "show/shot")}#EXT-X-DISCONTINUITY\n'
        '${_run(20, 2, path: "credits/scene")}#EXT-X-DISCONTINUITY\n'
        '${_run(22, 20, path: "show/shot")}$_end';
    expect(cleanHlsPlaylist(text, baseUri: base).playlist, text);
  });
  test('temporarily clear programme segments retain sequential numbering', () {
    const key = '#EXT-X-KEY:METHOD=AES-128,URI="show.key"\n';
    final text =
        '$_head$key${_run(0, 20)}#EXT-X-DISCONTINUITY\n'
        '#EXT-X-KEY:METHOD=NONE\n${_run(20, 2)}#EXT-X-DISCONTINUITY\n'
        '$key${_run(22, 20)}$_end';
    expect(cleanHlsPlaylist(text, baseUri: base).playlist, text);
  });
  test('unparsed timeline types retain their exact source text', () {
    for (final tag in [
      '#EXT-X-PART:DURATION=0.333,URI="new.ts"',
      '#EXT-X-SKIP:SKIPPED-SEGMENTS=3',
      '#EXT-X-BYTERANGE:88@0',
    ]) {
      final text =
          '$_head${_run(0, 8)}$tag\n#EXT-X-CUE-OUT:6\n${_run(8, 1)}#EXT-X-CUE-IN\n${_run(9, 8)}$_end';
      expect(cleanHlsPlaylist(text, baseUri: base).playlist, text);
    }
  });
  test('GAP, timestamp, unknown tags and comments keep their segment', () {
    final text =
        '$_head${_run(0, 3)}#EXT-X-GAP\n'
        '#EXT-X-PROGRAM-DATE-TIME:2026-01-01T12:00:18Z\n'
        '#EXT-X-CUSTOM:KEEP\n${_run(3, 3)}# trailing comment\n$_end';
    expect(cleanHlsPlaylist(text).playlist, text);
    final withBreak =
        '$_head${_run(0, 4)}#EXT-X-CUE-OUT:6\n${_run(4, 1)}'
        '#EXT-X-CUE-IN\n${_run(5, 3)}#EXT-X-GAP\n${_run(8, 2)}$_end';
    final result = cleanHlsPlaylist(withBreak);
    expect(result.playlist, contains('7.ts\n#EXT-X-GAP\n#EXTINF:6,\n8.ts'));
    expect(result.playlist, isNot(contains('4.ts')));
    expect(result.playlist, isNot(contains('#EXT-X-CUE-')));
  });
  test('pre-roll GAP and time stay with the removed first segment', () {
    final text =
        '$_head#EXT-X-CUE-OUT:6\n#EXT-X-GAP\n'
        '#EXT-X-PROGRAM-DATE-TIME:2026-01-01T12:00:00Z\n'
        '${_run(0, 1)}#EXT-X-CUE-IN\n${_run(1, 9)}$_end';
    final result = cleanHlsPlaylist(text);
    expect(result.report.segmentsKept, 9);
    expect(result.playlist, '$_head${_run(1, 9)}$_end');
  });
  test('ambiguous splice markers invalidate every proposed edit', () {
    for (final invalid in [
      '#EXT-X-CUE-OUT:6\n',
      '#EXT-X-CUE-IN\n',
      '#EXT-X-CUE-OUT:6\n#EXT-X-CUE-OUT:6\n${_run(5, 1)}#EXT-X-CUE-IN\n',
    ]) {
      final text =
          '$_head${_run(0, 4)}#EXT-X-CUE-OUT:6\n'
          '${_run(4, 1)}#EXT-X-CUE-IN\n$invalid${_run(6, 6)}$_end';
      expect(cleanHlsPlaylist(text).playlist, text);
    }
  });
  test(
    'a title card can interrupt then rejoin the same scene number sequence',
    () {
      final text =
          '$_head${_run(0, 20, path: "show/shot")}#EXT-X-DISCONTINUITY\n'
          '${_run(0, 2, path: "credits/title")}#EXT-X-DISCONTINUITY\n'
          '${_run(20, 20, path: "show/shot")}$_end';
      expect(cleanHlsPlaylist(text, baseUri: base).playlist, text);
    },
  );
  test('plain 1200-segment VOD benchmark retains all programme bytes', () {
    final text = '$_head${_run(0, 1200)}$_end';
    HlsCleanResult run() => cleanHlsPlaylist(text, baseUri: base);
    for (var i = 0; i < 5; i++) {
      run();
    }
    final times = <int>[];
    for (var i = 0; i < 25; i++) {
      final sw = Stopwatch()..start();
      final result = run();
      times.add(sw.elapsedMicroseconds);
      expect(result.playlist, same(text));
      expect(result.report.segmentsKept, 1200);
      expect(result.report.changed, isFalse);
    }
    times.sort();
    // Only the in-memory cleaning stage. Never include a media URL in output.
    // ignore: avoid_print
    print('plain_vod_clean_1200 median_us=${times[12]} p95_us=${times[23]}');
  });
}
