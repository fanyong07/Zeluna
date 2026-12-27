import 'package:anime/src/player/video/hls_ad_cleaner.dart';
import 'package:flutter_test/flutter_test.dart';

const _head = '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n';

String _seg(double seconds, String name) =>
    '#EXTINF:${seconds.toStringAsFixed(3)},\n$name\n';

String _regularVod({String prefix = '', int inserts = 1}) {
  final p = StringBuffer(_head);
  for (var block = 0; block < 18; block++) {
    if (block > 0) p.writeln('#EXT-X-DISCONTINUITY');
    final inserted = block >= 6 && block < 6 + inserts;
    final times = inserted
        ? [4.0, 4.0, 4.0, 4.0, 3.88]
        : block == 3
        ? [1.04, 1.12, 1.48, 1.96, 1.20]
        : [9.0, 7.0, 7.8, 9.0, 9.0];
    for (final (n, time) in times.indexed) {
      p.write(_seg(time, '${inserted ? prefix : ''}clip${block}_$n.ts'));
    }
  }
  return (p..writeln('#EXT-X-ENDLIST')).toString();
}

void main() {
  final base = Uri.https('video.example', '/show/index.m3u8');
  group('two independent clock resets on unrelated public VODs', () {
    const fingerprints = [
      'c4f50ab2996cfacb4528d96b5eb504ba6f9909479e2357a02216421b7636f515',
      '728dd30500e7db9cf85ae59f726f23edf38c610057c5d034521e99b48f5aa906',
    ];
    const inserts = [
      [5.567, 2.933, 5.700, 3.333, 1.533],
      [6.667, 2.133, 3.233, 5.433],
    ];
    String observed({bool end = false}) {
      final text = StringBuffer(_head);
      for (final (i, count) in [74, 300, 349].indexed) {
        if (i == 2 && end) break;
        text.writeln('#EXT-X-DISCONTINUITY');
        for (var j = 0; j < count; j++) {
          text.write(_seg(4, 'show-$i-$j.ts'));
        }
        if (i < inserts.length) {
          text.writeln('#EXT-X-DISCONTINUITY');
          for (final (j, duration) in inserts[i].indexed) {
            text.write(_seg(duration, 'sample-$i-$j.ts'));
          }
        }
      }
      return (text..writeln('#EXT-X-ENDLIST')).toString();
    }

    test(
      'the 36.532 s discrepancy disappears without losing a scene',
      () async {
        final probed = <String>[];
        final result = await cleanVerifiedHlsPlaylist(
          observed(),
          baseUri: base,
          prefixDigest: (uri) async {
            probed.add(uri.pathSegments.last);
            return fingerprints[uri.path.endsWith('sample-0-0.ts') ? 0 : 1];
          },
        );
        expect(probed, unorderedEquals(['sample-0-0.ts', 'sample-1-0.ts']));
        expect(result.report.verifiedBreaks, 2);
        expect(result.report.segmentsKept, 723);
        expect(result.report.segmentsCut, 9);
        expect(result.report.secondsCut, closeTo(36.532, .001));
        expect(result.playlist, isNot(contains('sample-')));
        expect(result.playlist, isNot(contains('#EXT-X-DISCONTINUITY')));
        expect(
          RegExp(
            r'show-\d-\d+\.ts',
          ).allMatches(result.playlist).map((m) => m[0]),
          RegExp(r'show-\d-\d+\.ts').allMatches(observed()).map((m) => m[0]),
        );
      },
    );

    test('wrong prefix, timeouts and unconfirmed credits survive', () async {
      final source = observed();
      final none = await cleanVerifiedHlsPlaylist(
        source,
        baseUri: base,
        prefixDigest: (uri) async {
          if (uri.path.endsWith('sample-0-0.ts')) throw StateError('missing');
          return fingerprints.first;
        },
      );
      expect(none.playlist, source);
      final credits = await cleanVerifiedHlsPlaylist(
        observed(end: true),
        baseUri: base,
        prefixDigest: (_) async => fingerprints.last,
      );
      expect(credits.playlist, observed(end: true));
      final one = await cleanVerifiedHlsPlaylist(
        source.replaceFirst('5.567', '5.568'),
        baseUri: base,
        prefixDigest: (_) async => fingerprints.last,
      );
      expect(one.report.verifiedBreaks, 1);
      expect(one.playlist, contains('sample-0-4.ts'));
      expect(one.playlist, isNot(contains('sample-1-0.ts')));
    });
  });

  group('verified internal inserts across different VOD layouts', () {
    for (final clip in [
      (
        durations: [4.867, 3.333, 5.6, 2.867, 2.967],
        a: '467f92139bb9dcd44643cda2c470781865ca0a409217d2ce5561a9b6be506a83',
        b: '6105f80176f47e572ab455e79ea85d59a5dcea6e7824a280b4ae9008b4d77361',
      ),
      (
        durations: [6.033, 3.333, 5.767, 2.233],
        a: '061434369da9e7a602c706c74ca4177798012b28d3e85b15d1140bfcb7da4a57',
        b: 'ab347becf024cd6e2fa117b1283ca507a487a51c054052dae7804b34cd038522',
      ),
    ]) {
      final n = clip.durations.length;
      final boundary = n - 3;
      String layout({required bool split}) {
        final playlist = StringBuffer(_head);
        for (var i = 0; i < 75; i++) {
          playlist.write(_seg(4.1, 'a$i.ts'));
        }
        playlist.writeln('#EXT-X-DISCONTINUITY');
        for (final (i, length) in clip.durations.indexed) {
          if (split && i == boundary) playlist.writeln('#EXT-X-DISCONTINUITY');
          playlist.write(_seg(length, 'insert$i.ts'));
        }
        playlist.writeln('#EXT-X-DISCONTINUITY');
        for (var i = 0; i < 90; i++) {
          playlist.write(_seg(4.1, 'b$i.ts'));
        }
        return (playlist..writeln('#EXT-X-ENDLIST')).toString();
      }

      for (final split in [false, true]) {
        test(
          'removes only the confirmed $n-part insert (split=$split)',
          () async {
            final probes = <Uri>[];
            final result = await cleanVerifiedHlsPlaylist(
              layout(split: split),
              baseUri: base,
              prefixDigest: (uri) async {
                probes.add(uri);
                return uri.path.endsWith('insert0.ts') ? clip.a : clip.b;
              },
            );
            expect(probes, [
              base.resolve('insert0.ts'),
              if (split) base.resolve('insert$boundary.ts'),
            ]);
            expect(result.report.verifiedBreaks, 1);
            expect(result.report.segmentsKept, 165);
            expect(result.report.segmentsCut, n);
            expect(result.playlist, isNot(contains('insert')));
            expect(result.playlist, contains('a74.ts'));
            expect(result.playlist, contains('b0.ts'));
          },
        );
      }
      test('partial or foreign $n-part proof preserves both groups', () async {
        final split = layout(split: true);
        for (final skipFirst in [false, true]) {
          final result = await cleanVerifiedHlsPlaylist(
            split,
            baseUri: base,
            prefixDigest: (uri) async {
              final first = uri.path.endsWith('insert0.ts');
              if (skipFirst == first) return null;
              return first ? clip.a : clip.b;
            },
          );
          expect(result.report.changed, isFalse);
          expect(result.report.verifiedBreaks, 0);
        }
        var requests = 0;
        final result = await cleanVerifiedHlsPlaylist(
          split.replaceFirst(
            'insert$boundary.ts',
            'https://other.example/site.ts',
          ),
          baseUri: base,
          prefixDigest: (_) async {
            requests++;
            return clip.a;
          },
        );
        expect(requests, 0);
        expect(result.report.changed, isFalse);
      });
    }
  });
  test(
    'repeated internal and trailing spots require independent proof',
    () async {
      const first =
          '39209521f18d337a1062a0def2cd0c0401b9e042280fbed2edd6da69d22ce5c5';
      const second =
          '47c5079cd6cca36ff68032b2898124385fe340124de0325397e097f387df37e4';
      final text = StringBuffer(_head);
      for (var i = 0; i < 3; i++) {
        if (i > 0) text.writeln('#EXT-X-DISCONTINUITY');
        for (var j = 0; j < 80; j++) {
          text.write(_seg(4.0, 'scene-$i-$j.ts'));
        }
        text.writeln('#EXT-X-DISCONTINUITY');
        final lengths = i == 1
            ? [5.933, 3.333, 2.800, 5.300, 0.300]
            : [6.633, 3.333, 4.800, 1.700];
        for (final (k, length) in lengths.indexed) {
          text.write(_seg(length, 'spot-$i-$k.ts'));
        }
      }
      text.writeln('#EXT-X-ENDLIST');
      final vod = text.toString();
      final result = await cleanVerifiedHlsPlaylist(
        vod,
        baseUri: base,
        prefixDigest: (uri) async => switch (uri.pathSegments.last) {
          'spot-0-0.ts' => first,
          'spot-1-0.ts' => second,
          _ => 'unconfirmed',
        },
      );
      expect(result.report.verifiedBreaks, 2);
      expect(result.report.secondsCut, closeTo(34.132, 0.001));
      expect(result.report.segmentsKept, 244);
      expect(result.playlist, contains('spot-2-0.ts'));
      expect(result.playlist, contains('scene-0-79.ts'));
      expect(result.playlist, contains('scene-1-0.ts'));
      final altered = await cleanVerifiedHlsPlaylist(
        vod.replaceFirst('6.633', '6.632'),
        baseUri: base,
        prefixDigest: (_) async => first,
      );
      expect(altered.report.verifiedBreaks, 1);
      expect(altered.playlist, contains('spot-0-0.ts'));
      expect(altered.playlist, contains('spot-1-0.ts'));
      expect(altered.playlist, isNot(contains('spot-2-0.ts')));
      expect(altered.playlist, contains('scene-2-79.ts'));
    },
  );
  const prefix =
      '33c7bcf6bae687a75cf2ca8546287860c0fab4449b82800b4972562f4bf8dc8e';
  test(
    'short programme groups and unconfirmed inserts remain intact',
    () async {
      final vod = _regularVod();
      final untouched = cleanHlsPlaylist(vod, baseUri: base);
      expect(untouched.report.changed, isFalse);
      expect(untouched.report.segmentsKept, 90);
      for (final digest in [null, 'unrecognized', 'failed']) {
        final result = await cleanVerifiedHlsPlaylist(
          vod,
          baseUri: base,
          prefixDigest: (_) async {
            if (digest == 'failed') throw StateError('unavailable');
            return digest;
          },
        );
        expect(result.playlist, untouched.playlist);
        expect(result.report.verifiedBreaks, 0);
      }
    },
  );
  test('confirmed insert removal preserves every neighbouring scene', () async {
    final probes = <Uri>[];
    final result = await cleanVerifiedHlsPlaylist(
      _regularVod(),
      baseUri: base,
      prefixDigest: (uri) async {
        probes.add(uri);
        return prefix;
      },
    );
    expect(probes, [base.resolve('clip6_0.ts')]);
    expect(result.report.verifiedBreaks, 1);
    expect(result.report.segmentsCut, 5);
    expect(result.report.microCut, 0);
    expect(result.report.secondsCut, closeTo(19.88, 0.001));
    expect(result.report.segmentsKept, 85);
    expect(result.playlist, isNot(contains('/clip6_')));
    expect(result.playlist, contains('/clip3_2.ts'));
    expect(
      result.playlist,
      contains(
        '/clip5_4.ts\n#EXTINF:9.000,\nhttps://video.example/show/clip7_0.ts',
      ),
    );
  });
  test(
    'no optional range on live, foreign, encrypted or ranged media',
    () async {
      final vod = _regularVod();
      var calls = 0;
      for (final variant in [
        vod.replaceFirst('#EXT-X-ENDLIST', ''),
        _regularVod(prefix: 'https://other.example/'),
        _regularVod(prefix: 'http://video.example/'),
        vod.replaceFirst(_head, '$_head#EXT-X-KEY:METHOD=AES-128,URI="key"\n'),
        vod.replaceFirst(_head, '$_head#EXT-X-MAP:URI="part.mp4"\n'),
        vod.replaceFirst('clip6_0.ts', '#EXT-X-BYTERANGE:8192@0\nclip6_0.ts'),
      ]) {
        final result = await cleanVerifiedHlsPlaylist(
          variant,
          baseUri: base,
          prefixDigest: (_) async {
            calls++;
            return prefix;
          },
        );
        expect(result.report.verifiedBreaks, 0);
      }
      expect(calls, 0);
    },
  );
  test(
    'the optional confirmation pass has a hard per-playlist limit',
    () async {
      var calls = 0;
      final result = await cleanVerifiedHlsPlaylist(
        _regularVod(inserts: 7),
        baseUri: base,
        prefixDigest: (_) async {
          calls++;
          return null;
        },
      );
      expect(calls, 4);
      expect(result.report.changed, isFalse);
    },
  );

  test(
    'cuts domestic mid-roll ad island with matching duration but divergent path',
    () {
      final buf = StringBuffer(_head);
      for (var i = 0; i < 15; i++) {
        buf.write(
          _seg(6.0, '/202611/ep1/index${i.toString().padLeft(4, '0')}.ts'),
        );
      }
      buf.write('#EXT-X-DISCONTINUITY\n');
      for (var i = 0; i < 3; i++) {
        buf.write(_seg(5.0, '/adjump/casino_$i.ts'));
      }
      buf.write('#EXT-X-DISCONTINUITY\n');
      for (var i = 15; i < 30; i++) {
        buf.write(
          _seg(6.0, '/202611/ep1/index${i.toString().padLeft(4, '0')}.ts'),
        );
      }
      buf.write('#EXT-X-ENDLIST\n');

      final result = cleanHlsPlaylist(
        buf.toString(),
        baseUri: Uri.parse('https://cdn.example.com/202611/ep1/index.m3u8'),
      );
      expect(result.report.changed, isTrue);
      expect(result.report.segmentsCut, 3);
      expect(result.playlist, isNot(contains('casino_0.ts')));
      expect(
        result.playlist,
        contains('https://cdn.example.com/202611/ep1/index0000.ts'),
      );
      expect(
        result.playlist,
        contains('https://cdn.example.com/202611/ep1/index0029.ts'),
      );
    },
  );

  test('a short scene with a new filename or rotated key is preserved', () {
    for (final rotate in [false, true]) {
      final vod = [
        _head,
        if (rotate) '#EXT-X-KEY:METHOD=AES-128,URI="one.key"\n',
        for (var i = 0; i < 24; i++) _seg(4, 'main$i.ts'),
        '#EXT-X-DISCONTINUITY\n',
        if (rotate) '#EXT-X-KEY:METHOD=AES-128,URI="two.key"\n',
        for (var i = 0; i < 4; i++) _seg(4, 'scene$i.ts'),
        '#EXT-X-DISCONTINUITY\n',
        if (rotate) '#EXT-X-KEY:METHOD=AES-128,URI="one.key"\n',
        for (var i = 24; i < 48; i++) _seg(4, 'main$i.ts'),
        '#EXT-X-ENDLIST\n',
      ].join();
      final result = cleanHlsPlaylist(vod, baseUri: base);
      expect(result.report.changed, isFalse);
      expect(result.report.segmentsKept, 52);
      expect(result.playlist, contains('scene0.ts'));
    }
  });
  test('cuts unencrypted ad island inside an encrypted feature playlist', () {
    final buf = StringBuffer(_head)
      ..write('#EXT-X-MEDIA-SEQUENCE:100\n')
      ..write('#EXT-X-KEY:METHOD=AES-128,URI="enc.key"\n');
    for (var i = 0; i < 12; i++) {
      buf.write(_seg(6.0, 'seg${i.toString().padLeft(4, '0')}.ts'));
    }
    buf.write('#EXT-X-DISCONTINUITY\n');
    buf.write('#EXT-X-KEY:METHOD=NONE\n');
    for (var i = 9000; i < 9003; i++) {
      buf.write(_seg(5.0, 'seg$i.ts'));
    }
    buf.write('#EXT-X-DISCONTINUITY\n');
    buf.write('#EXT-X-KEY:METHOD=AES-128,URI="enc.key"\n');
    for (var i = 12; i < 24; i++) {
      buf.write(_seg(6.0, 'seg${i.toString().padLeft(4, '0')}.ts'));
    }
    buf.write('#EXT-X-ENDLIST\n');

    final result = cleanHlsPlaylist(
      buf.toString(),
      baseUri: Uri.parse('https://cdn.example.com/v/index.m3u8'),
    );
    expect(result.report.segmentsCut, 3);
    expect(result.playlist, isNot(contains('seg9000.ts')));
    expect(
      result.playlist,
      contains('URI="https://cdn.example.com/v/enc.key"'),
    );
    // The IV of the first segment after the break uses 100 + 12 + 3,
    // not the segment number of the shorter, rewritten playlist.
    expect(
      result.playlist,
      contains(
        'IV=0x00000000000000000000000000000073\n#EXTINF:6.000,\n'
        'https://cdn.example.com/v/seg0012.ts',
      ),
    );
    expect(result.playlist, contains('IV=0x0000000000000000000000000000007e'));
  });

  test(
    'an open live window, byte ranges or a missing cue-in cannot truncate playback',
    () {
      final feature = [
        _head,
        for (var i = 0; i < 8; i++) _seg(6, 'main$i.ts'),
        '#EXT-X-CUE-OUT:12\n',
        _seg(6, 'last0.ts'),
        _seg(6, 'last1.ts'),
      ].join();
      final closed = '$feature#EXT-X-CUE-IN\n';
      for (final text in [
        closed,
        '$feature#EXT-X-ENDLIST\n',
        '$closed#EXTINF:6,\n#EXT-X-BYTERANGE:42\nmain.ts\n#EXT-X-ENDLIST\n',
      ]) {
        final result = cleanHlsPlaylist(text);
        expect(result.report.changed, isFalse);
        expect(result.playlist, contains('last0.ts'));
        expect(
          result.playlist.contains('#EXT-X-ENDLIST'),
          text.contains('#EXT-X-ENDLIST'),
        );
      }
    },
  );

  test(
    'one CDN failover inside a programme block preserves the full scene',
    () {
      final vod = [
        _head,
        for (var i = 0; i < 40; i++) _seg(6, 'main$i.ts'),
        '#EXT-X-DISCONTINUITY\n',
        for (var i = 40; i < 58; i++) _seg(6, 'main$i.ts'),
        _seg(6, 'https://backup.example/show/main58.ts'),
        '#EXT-X-ENDLIST\n',
      ].join();
      final result = cleanHlsPlaylist(vod, baseUri: base);
      expect(result.report.segmentsKept, 59);
      expect(result.report.changed, isFalse);
    },
  );

  test('preserves non-ad DISCONTINUITY between normal feature groups', () {
    final buf = StringBuffer(_head);
    for (var i = 0; i < 10; i++) {
      buf.write(_seg(6.0, 'seg${i.toString().padLeft(4, '0')}.ts'));
    }
    buf.write('#EXT-X-DISCONTINUITY\n');
    for (var i = 10; i < 20; i++) {
      buf.write(_seg(6.0, 'seg${i.toString().padLeft(4, '0')}.ts'));
    }
    buf.write('#EXT-X-ENDLIST\n');

    final result = cleanHlsPlaylist(
      buf.toString(),
      baseUri: Uri.parse('https://cdn.example.com/v/index.m3u8'),
    );
    expect(result.report.changed, isFalse);
    expect(result.playlist, contains('#EXT-X-DISCONTINUITY'));
  });

  test('cuts CUE-OUT/CUE-IN breaks deterministically', () {
    final playlist = [
      _head,
      for (var i = 0; i < 6; i++) _seg(6.0, 'main$i.ts'),
      '#EXT-X-CUE-OUT:12\n',
      _seg(6.0, 'sponsor0.ts'),
      _seg(6.0, 'sponsor1.ts'),
      '#EXT-X-CUE-IN\n',
      for (var i = 6; i < 12; i++) _seg(6.0, 'main$i.ts'),
      '#EXT-X-ENDLIST\n',
    ].join();

    final result = cleanHlsPlaylist(
      playlist,
      baseUri: Uri.parse('https://cdn.example.com/v/index.m3u8'),
    );
    expect(result.report.changed, isTrue);
    expect(result.playlist, isNot(contains('sponsor0.ts')));
    expect(result.playlist, contains('main11.ts'));
  });

  test(
    'does not false-cut normal 2s-3s GOP feature segments while still cutting ad islands',
    () {
      final buf = StringBuffer(
        '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n',
      );
      final normalDurations = [
        2.2,
        1.8,
        1.5,
        2.5,
        1.9,
        1.4,
        2.3,
        2.1,
        1.7,
        1.6,
        2.4,
        2.2,
      ];
      for (var i = 0; i < normalDurations.length; i++) {
        buf.write(
          _seg(
            normalDurations[i],
            '/202611/movie/seg${i.toString().padLeft(4, '0')}.ts',
          ),
        );
      }
      buf.write('#EXT-X-DISCONTINUITY\n');
      for (var i = 0; i < 3; i++) {
        buf.write(_seg(4.0, '/ad/promo_$i.ts'));
      }
      buf.write('#EXT-X-DISCONTINUITY\n');
      for (var i = 0; i < normalDurations.length; i++) {
        buf.write(
          _seg(
            normalDurations[i],
            '/202611/movie/seg${(i + 12).toString().padLeft(4, '0')}.ts',
          ),
        );
      }
      buf.write('#EXT-X-ENDLIST\n');

      final result = cleanHlsPlaylist(
        buf.toString(),
        baseUri: Uri.parse('https://cdn.example.com/202611/movie/index.m3u8'),
      );
      expect(result.report.groupsCut, 1);
      expect(result.report.segmentsCut, 3);
      expect(result.report.microCut, 0);
      expect(result.report.segmentsKept, 24);
      expect(result.playlist, isNot(contains('promo_0.ts')));
      expect(result.playlist, contains('seg0002.ts'));
      expect(result.playlist, contains('seg0023.ts'));
    },
  );
}
