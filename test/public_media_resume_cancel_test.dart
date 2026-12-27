import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  if (!Platform.isWindows) return;

  for (final cancelled in [true, false]) {
    test(
      cancelled
          ? 'closing a player absorbs the delayed failure of its outstanding range'
          : 'a failed range on a live player still reports a connection error',
      () async {
        final resuming = Completer<void>();
        final pending = Completer<http.StreamedResponse>();
        final failures = <String>[];
        final ranges = <String?>[];
        final source = Uri.parse('https://media.example.test/movie.mp4');
        final bridge = await NativeMediaBridge.start(
          source,
          recoverPublicMp4: true,
          onFailure: (e) => failures.add(e.kind.name),
          clientFactory: () => MockClient.streaming((request, _) async {
            ranges.add(request.headers['range']);
            if (ranges.length == 1) {
              return http.StreamedResponse(
                Stream.value(Uint8List(65536)),
                206,
                request: request,
                contentLength: 524288,
                headers: const {
                  'content-type': 'video/mp4',
                  'content-range': 'bytes 0-524287/524288',
                  'etag': '"v1"',
                },
              );
            }
            resuming.complete();
            return pending.future;
          }),
        );
        final client = http.Client();
        addTearDown(client.close);
        addTearDown(bridge.dispose);

        Future<void> read() async {
          try {
            final body = await client.send(
              http.Request('GET', bridge.uri)..headers['Range'] = 'bytes=0-',
            );
            await body.stream.drain<void>();
          } on http.ClientException {
            // The loopback client is intentionally closed or truncated.
          } on IOException {
            // Socket implementations can also report the truncated stream.
          }
        }

        final done = read();
        await resuming.future.timeout(const Duration(seconds: 2));
        if (cancelled) {
          client.close();
          await bridge.dispose();
        }
        pending.completeError(http.ClientException('late close'));
        await done.timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(ranges, ['bytes=0-', 'bytes=65536-524287']);
        expect(failures, cancelled ? isEmpty : ['connection']);
      },
    );
  }
}
