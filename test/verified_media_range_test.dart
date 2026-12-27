import 'dart:typed_data';

import 'package:anime/src/player/video/verified_media_range.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  test('a slow movie segment can advance while comparing matching bytes', () {
    final window = MediaReadWindow(segment: true);
    // Windows movie, from 60,778 to 61,434 KiB in 9.509 s. Four MiB
    // remaining at this rate would drain a 38-second reserve.
    expect(
      window.record(
        elapsed: const Duration(milliseconds: 9509),
        bytes: 656 * 1024,
        remaining: 4 * 1024 * 1024,
      ),
      isTrue,
    );
    final burst = Uint8List(320 * 1024);
    final playing = Uint8List(160 * 1024);
    expect(FileReadComparison.remainder(playing, burst), hasLength(160 * 1024));
    playing.last = 1;
    expect(FileReadComparison.remainder(playing, burst), isNull);
  });

  test(
    'sustained trickle in a large segment gets one recovery opportunity',
    () {
      final window = MediaReadWindow(segment: true);
      // Timings and delivered bytes from a Windows public VOD read. Reception
      // never stopped for eight seconds, but 147 s of video ran out.
      expect(
        window.record(
          elapsed: const Duration(milliseconds: 9701),
          bytes: 192 * 1024,
          remaining: 1024 * 1024,
        ),
        isTrue,
      );
      expect(
        window.record(
          elapsed: const Duration(milliseconds: 9699),
          bytes: 192 * 1024,
          remaining: 832 * 1024,
        ),
        isFalse,
      );
    },
  );

  test('short waits, fast reads and almost finished tails stay put', () {
    final window = MediaReadWindow(segment: true);
    bool need(int ms, int kib, int left) => window.record(
      elapsed: Duration(milliseconds: ms),
      bytes: kib * 1024,
      remaining: left * 1024,
    );
    expect(need(3200, 64, 2048), isFalse);
    expect(need(3000, 500, 1548), isFalse);
    expect(need(3500, 64, 1484), isFalse);
    expect(need(3000, 64, 1420), isTrue);
    expect(
      MediaReadWindow(segment: true).record(
        elapsed: const Duration(seconds: 9),
        bytes: 64 * 1024,
        remaining: 8192,
      ),
      isFalse,
    );
  });

  test('slow file delivery can seek a faster reader once per response', () {
    final window = MediaReadWindow(segment: false);
    bool add(int ms, int kib, {int mibLeft = 200}) => window.record(
      elapsed: Duration(milliseconds: ms),
      bytes: kib * 1024,
      remaining: mibLeft * 1024 * 1024,
    );
    expect(add(8000, 64, mibLeft: 4), isFalse);
    expect(add(4032, 1438), isFalse);
    expect(add(1009, 132), isFalse);
    expect(add(1018, 116), isFalse);
    expect(add(1019, 128), isFalse);
    expect(add(1017, 328), isTrue);
    expect(add(8000, 8), isFalse);
  });

  test('adopt only a matching file tail that is materially ahead', () {
    final candidate = Uint8List(FileReadComparison.burstBytes);
    for (var i = 0; i < candidate.length; i++) {
      candidate[i] = i & 255;
    }
    const n = FileReadComparison.burstBytes - FileReadComparison.minimumLead;
    final played = candidate.sublist(0, n);
    final tail = FileReadComparison.remainder(played, candidate)!;
    expect(tail.length, FileReadComparison.minimumLead);
    expect(tail.first, candidate[n]);
    expect(tail.last, candidate.last);
    expect(FileReadComparison.remainder(Uint8List(0), candidate), isNull);
    expect(
      FileReadComparison.remainder(candidate.sublist(0, n + 1), candidate),
      isNull,
    );
    for (final index in [0, 16383, n - 1]) {
      played[index] ^= 1;
      expect(FileReadComparison.remainder(played, candidate), isNull);
      played[index] ^= 1;
    }
  });

  test('progress replenishes a file budget but never a segment budget', () {
    const advance = 8 * 1024 * 1024;
    final file = MediaResumeBudget(segment: false);
    expect(file.claim(0), isFalse);
    expect(file.claim(8), isTrue);
    expect(file.claim(8), isFalse);
    expect(file.claim(9), isTrue);
    expect(file.claim(100), isFalse);
    for (var i = 1; i <= 14; i++) {
      expect(file.claim(9 + i * advance), isTrue);
    }
    expect(file.claim(9 + 15 * advance), isFalse);
    final segment = MediaResumeBudget(segment: true);
    expect(segment.claim(8), isTrue);
    expect(segment.claim(8 + advance), isFalse);
  });

  // Response metadata only. The bytes are never opened by a player.
  http.BaseResponse response({
    int status = 206,
    int? length = 1024,
    String? range = 'bytes 4096-5119/65536',
    String? tag = '"revision-1"',
    String? encoding,
    bool acceptsRanges = true,
  }) => http.StreamedResponse(
    const Stream.empty(),
    status,
    contentLength: length,
    headers: {
      'content-range': ?range,
      'etag': ?tag,
      'content-encoding': ?encoding,
      if (acceptsRanges) 'accept-ranges': 'bytes',
    },
  );

  test('only an exact MP4 index tail can inform startup timing', () {
    final prefix = [0, 0, 4, 0, ...'moov'.codeUnits];
    final tail = VerifiedMediaRange.parse(
      response(range: 'bytes 4096-5119/5120'),
    )!;
    expect(tail.isIndexTail('bytes=4096-', prefix), isTrue);
    expect(tail.isIndexTail('bytes=4096-5119', prefix), isTrue);
    for (final request in [null, 'bytes=4095-', 'bytes=4096-5118']) {
      expect(tail.isIndexTail(request, prefix), isFalse);
    }
    for (final header in [
      prefix.sublist(0, 7),
      [0, 0, 4, 1, ...'moov'.codeUnits],
      [0, 0, 4, 0, ...'mdat'.codeUnits],
    ]) {
      expect(tail.isIndexTail('bytes=4096-', header), isFalse);
    }
    final middle = VerifiedMediaRange.parse(response())!;
    expect(middle.isIndexTail('bytes=4096-', prefix), isFalse);
    final head = VerifiedMediaRange.parse(
      response(range: 'bytes 0-1023/1024'),
    )!;
    expect(head.isIndexTail('bytes=0-', prefix), isFalse);
  });

  test(
    'an interrupted partial transfer must resume at its absolute offset',
    () {
      final interval = VerifiedMediaRange.parse(response())!;
      expect(interval.continuationHeaders(250), {
        'Range': 'bytes=4346-5119',
        'If-Range': '"revision-1"',
        'Accept-Encoding': 'identity',
      });
      expect(interval.continuationHeaders(0), isNull);
      expect(interval.continuationHeaders(1024), isNull);
      expect(interval.continuationHeaders(-1), isNull);
      expect(
        interval.accepts(
          response(length: 774, range: 'bytes 4346-5119/65536'),
          250,
        ),
        isTrue,
      );
    },
  );

  test('only exact continuations of the same representation are accepted', () {
    final full = response(status: 200, range: null, length: 5120);
    final interval = VerifiedMediaRange.parse(full)!;
    expect(
      interval.accepts(response(range: 'bytes 4096-5119/5120'), 4096),
      isTrue,
    );
    for (final changed in [
      full,
      response(),
      response(range: 'bytes 4096-5119/5120', tag: '"revision-2"'),
      response(range: 'bytes 4095-5119/5120', length: 1025),
      response(range: 'bytes 4097-5119/5120', length: 1023),
      response(range: 'bytes 4096-5118/5120', length: 1023),
      response(range: 'bytes 4096-5119/5120', encoding: 'gzip'),
      response(range: 'bytes 4096-5119/5120', status: 416),
    ]) {
      expect(interval.accepts(changed, 4096), isFalse);
    }
  });

  test('refuses incomplete identity or ambiguous byte ranges', () {
    for (final unsafe in [
      response(length: null),
      response(length: 1000),
      response(range: null),
      response(range: 'bytes 4096-5119/*'),
      response(range: 'bytes 4096-5119/5119'),
      response(status: 200, range: null, acceptsRanges: false),
      response(status: 200),
      response(status: 302),
      response(encoding: 'br'),
      response(tag: null),
      response(tag: 'W/"old"'),
      response(tag: '"a","b"'),
      response(tag: '"a b"'),
      response(tag: '"a\nb"'),
    ]) {
      expect(VerifiedMediaRange.parse(unsafe), isNull);
    }
  });
}
