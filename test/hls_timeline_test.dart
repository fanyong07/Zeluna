import 'package:anime/src/player/video/hls_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _videoPacket(int milliseconds) {
  final ticks = milliseconds * 90;
  return List<int>.filled(188, 0xff)..setAll(0, [
    0x47,
    0x41,
    0,
    0x30,
    1,
    0,
    0,
    0,
    1,
    0xe0,
    0,
    0,
    0x80,
    0x80,
    5,
    0x21 | (ticks >> 29 & 0xe),
    ticks >> 22 & 0xff,
    1 | (ticks >> 14 & 0xfe),
    ticks >> 7 & 0xff,
    1 | (ticks << 1 & 0xfe),
  ]);
}

final _base = Uri.https('cdn.example.test', '/film/index.m3u8');
final _vod = [
  '#EXTM3U',
  '#EXT-X-TARGETDURATION:3',
  for (var i = 0; i < 360; i++) ...[
    '#EXTINF:3.000,part $i',
    '# preserve this comment',
    '$i.ts',
  ],
  '#EXT-X-ENDLIST',
  '',
].join('\n');

int _number(Uri segment) =>
    int.parse(segment.pathSegments.last.split('.').first);

// Presentation timestamps and playlist offsets observed at four independent
// positions of a 25 fps VOD. The reported runtime was over five minutes short.
void main() {
  const observed = [
    (0, 1480),
    (1950240, 2062640),
    (3904560, 4128240),
    (5821000, 6154080),
  ];
  test('clock drift must be proportional at independent positions', () {
    final factor = hlsTimelineScale(observed);
    expect(factor, isNotNull);
    for (final item in [
      (224800, 239040),
      (295360, 313640),
      (529640, 561680),
      (2199960, 2326680),
      (5759480, 6089000),
    ]) {
      expect(item.$1 * factor!, closeTo(item.$2 - 1480, 500));
    }
    expect(hlsTimelineScale(observed.take(3).toList()), isNull);
    expect(hlsTimelineScale([...observed.take(3), (5821000, 0)]), isNull);
    expect(
      hlsTimelineScale([
        observed.first,
        (1950240, 1951720),
        ...observed.skip(2),
      ]),
      isNull,
    );
    expect(
      hlsTimelineScale([
        (0, 1480),
        (1000000, 1001480),
        (2000000, 2001480),
        (3000000, 3001480),
      ]),
      isNull,
    );
  });

  test('ignore partial, scrambled, audio or invalid PES timestamps', () {
    final packet = List<int>.filled(188, 0xff);
    packet.setAll(0, [
      0x47,
      0x41,
      0,
      0x10,
      0,
      0,
      1,
      0xe0,
      0,
      0,
      0x80,
      0x80,
      5,
      0x21,
      0,
      9,
      0x10,
      0xa1,
    ]);
    expect(firstVideoPtsMillis(packet), 1480);
    for (final field in [
      (0, 0),
      (1, 1),
      (3, 0xd0),
      (7, 0xc0),
      (11, 0),
      (12, 2),
      (13, 0x20),
      (15, 0),
      (17, 0),
    ]) {
      expect(firstVideoPtsMillis([...packet]..[field.$1] = field.$2), isNull);
    }
    expect(firstVideoPtsMillis(packet.sublist(0, 17)), isNull);
  });

  test('correct all durations without moving or replacing content', () async {
    final requested = <int>[];
    final output = await alignVodTimeline(
      _vod,
      base: _base,
      readPrefix: (segment) async {
        requested.add(_number(segment));
        return _videoPacket(1480 + _number(segment) * 3160);
      },
    );
    expect(requested, [0, 120, 240, 349]);
    expect(
      output,
      _vod
          .replaceAll('#EXTINF:3.000,', '#EXTINF:3.160000,')
          .replaceFirst('TARGETDURATION:3', 'TARGETDURATION:4'),
    );
  });

  test('preserve CRLF, including the adjusted target duration', () async {
    final input = _vod.replaceAll('\n', '\r\n');
    final output = await alignVodTimeline(
      input,
      base: _base,
      readPrefix: (uri) async => _videoPacket(1480 + _number(uri) * 3160),
    );
    expect(
      output,
      input
          .replaceAll('#EXTINF:3.000,', '#EXTINF:3.160000,')
          .replaceFirst('TARGETDURATION:3', 'TARGETDURATION:4'),
    );
  });

  test(
    'normal clocks, missing samples and isolated edits are unchanged',
    () async {
      for (final read in <List<int>? Function(int)>[
        (i) => _videoPacket(1480 + i * 3000),
        (i) => i == 120 ? null : _videoPacket(1480 + i * 3160),
        (i) => _videoPacket(1480 + i * 3160 + (i == 240 ? 19000 : 0)),
        (i) => _videoPacket(1480 + i * 3160).take(100).toList(),
      ]) {
        expect(
          await alignVodTimeline(
            _vod,
            base: _base,
            readPrefix: (uri) async => read(_number(uri)),
          ),
          _vod,
        );
      }
    },
  );

  test('no segment sampling on unsuitable timelines or requests', () async {
    for (final playlist in [
      _vod.replaceFirst('#EXTM3U', ''),
      _vod.replaceFirst('#EXT-X-ENDLIST', ''),
      _vod.replaceFirst('#EXT-X-ENDLIST', '#EXT-X-ENDLIST-INVALID'),
      _vod.replaceFirst('#EXT-X-TARGETDURATION:3', '#EXT-X-TARGETDURATION:0'),
      _vod.replaceFirst('# preserve', '  #EXT-X-DISCONTINUITY\n# preserve'),
      _vod.replaceFirst('# preserve', '#EXT-X-DISCONTINUITY\n# preserve'),
      _vod.replaceFirst('# preserve', '#EXT-X-BYTERANGE:300@0\n# preserve'),
      _vod.replaceFirst('# preserve', '#EXT-X-KEY:METHOD=NONE\n# preserve'),
      _vod.replaceFirst('120.ts', 'https://other.example.test/120.ts'),
      _vod.replaceFirst('118.ts', 'https://other.example.test/118.ts'),
      _vod.replaceFirst('118.ts', 'https://[oops/118.ts'),
      _vod.replaceFirst('120.ts', 'https://[oops/120.ts'),
      _vod.replaceFirst('118.ts', '118.ts?variant=2'),
      _vod.replaceFirst('120.ts', '120.ts?variant=2'),
      _vod.replaceFirst('120.ts', '120.ts#part'),
      _vod.replaceFirst('120.ts', '0.ts'),
      _vod.replaceFirst('3.000,', 'NaN,'),
      _vod.replaceFirst('3.000,', '0.000,'),
    ]) {
      var calls = 0;
      final result = await alignVodTimeline(
        playlist,
        base: _base,
        readPrefix: (_) async {
          calls++;
          return null;
        },
      );
      expect(calls, 0);
      expect(result, playlist);
    }
  });
}
