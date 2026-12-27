import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  if (!Platform.isWindows) return;
  for (final kind in [
    'stalled',
    'stalls twice',
    'brief return',
    'resumed',
    'healthy reserve',
    'private source',
    'no-store trial',
    'fast prefix only',
    'different bytes',
    'changed entity',
  ]) {
    test(
      'a full but slow MP4 comparison rescues only a silent, matching reader ($kind)',
      () async {
        const first = 48;
        const size = 216 * 1024 * 1024;
        const prefix = 64 * 1024;
        const overlap = 16 * 1024;
        const compared = 768 * 1024;
        // Match a 206 read starting just inside mdat. Only the first 16 KiB
        // of a comparison overlap bytes already handed to the decoder.
        final twice = kind == 'stalls twice';
        final recover = twice || kind == 'stalled' || kind == 'brief return';
        final expected =
            prefix +
            compared +
            (kind == 'resumed' ? 32768 : 0) -
            (recover ? overlap : 0);
        const tail = first + prefix - overlap;
        final source = Uri.parse('https://media.example.test/clip.mp4');
        final old = StreamController<List<int>>();
        final newer = StreamController<List<int>>();
        final continuation = StreamController<List<int>>();
        final continued = Completer<void>();
        final trial = Completer<void>();
        final moving = Completer<void>();
        final result = Completer<void>();
        final ranges = <String?>[];
        final failures = <String>[];
        final bridge = await NativeMediaBridge.start(
          source,
          recoverPublicMp4: true,
          publicHttpOnly: true,
          onFailure: (e) => failures.add(e.kind.name),
          clientFactory: () => MockClient.streaming((r, _) async {
            ranges.add(r.headers['range']);
            final replacement = ranges.length == 2;
            if (replacement) {
              expect(r.headers['if-range'], '"clip"');
              trial.complete();
            }
            final followup = ranges.length == 3;
            if (followup) {
              expect(r.headers['if-range'], '"clip"');
              continuation.add(Uint8List(32768)..last = 73);
            }
            final offset = followup
                ? first + expected
                : replacement
                ? tail
                : first;
            return http.StreamedResponse(
              followup
                  ? continuation.stream
                  : replacement
                  ? newer.stream
                  : old.stream,
              206,
              request: r,
              contentLength: size - offset,
              headers: {
                'content-type': 'video/mp4',
                'content-range': 'bytes $offset-${size - 1}/$size',
                'cache-control': !replacement && kind == 'private source'
                    ? 'private'
                    : replacement && kind == 'no-store trial'
                    ? 'no-store'
                    : 'public, max-age=12',
                'age': '10',
                'etag': replacement && kind == 'changed entity'
                    ? '"another"'
                    : '"clip"',
              },
            );
          }),
        );
        final client = http.Client();
        addTearDown(() async {
          client.close();
          await bridge.dispose();
          unawaited(old.close());
          unawaited(newer.close());
          unawaited(continuation.close());
        });
        old.add(Uint8List(prefix));
        final response = await client.send(
          http.Request('GET', bridge.uri)..headers['Range'] = 'bytes=$first-',
        );
        final body = BytesBuilder();
        final sub = response.stream.listen((chunk) {
          body.add(chunk);
          if (body.length >= expected + 32768 && !continued.isCompleted) {
            continued.complete();
          }
          if (body.length >= prefix + 32768 && !moving.isCompleted) {
            moving.complete();
          }
          if (body.length >= expected && !result.isCompleted) {
            result.complete();
          }
        }, onError: (Object _) => failures.add('body'));
        addTearDown(sub.cancel);
        await trial.future.timeout(const Duration(seconds: 4));
        if (kind == 'healthy reserve') {
          bridge.updateBufferedAhead(const Duration(seconds: 50));
        }

        Future<void> advance() async {
          old.add(Uint8List(32768));
          await moving.future.timeout(const Duration(seconds: 1));
        }

        if (kind == 'brief return') await advance();
        final payload = Uint8List(compared);
        payload[0] = kind == 'different bytes' ? 7 : 0;
        payload.last = 42;
        if (recover ||
            kind == 'resumed' ||
            kind == 'healthy reserve' ||
            kind == 'private source' ||
            kind == 'no-store trial') {
          // Complete the verified comparison inside its 4 s budget but after
          // the 2.4 s accepted for a competing, still productive file reader.
          newer.add(Uint8List.sublistView(payload, 0, 256 * 1024));
          await Future<void>.delayed(const Duration(milliseconds: 1300));
          if (kind == 'resumed') await advance();
          newer.add(Uint8List.sublistView(payload, 256 * 1024, 512 * 1024));
          await Future<void>.delayed(const Duration(milliseconds: 1300));
          newer.add(Uint8List.sublistView(payload, 512 * 1024));
        } else if (kind == 'fast prefix only') {
          newer.add(Uint8List.sublistView(payload, 0, 256 * 1024));
        } else {
          newer.add(payload);
        }
        if (!recover) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          old.add(Uint8List(compared)..last = 73);
        }
        await result.future.timeout(const Duration(milliseconds: 1800));
        expect(body.length, expected);
        expect(body.toBytes().last, recover ? 42 : 73);
        if (twice) {
          await continued.future.timeout(const Duration(seconds: 4));
          expect(body.length, expected + 32768);
          expect(body.toBytes().last, 73);
        }
        expect(ranges, [
          'bytes=$first-',
          'bytes=$tail-${size - 1}',
          if (twice) 'bytes=${first + expected}-${size - 1}',
        ]);
        expect(failures, isEmpty);
      },
    );
  }
}
