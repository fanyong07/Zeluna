import 'dart:async';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final status in [302, 403, 416]) {
    test('an unread $status response is cancelled exactly once', () async {
      var cancelled = 0;
      final failures = <int?>[];
      int? cancelledAtRedirect;
      final unread = StreamController<List<int>>(
        onCancel: () async {
          await Future<void>.delayed(Duration.zero);
          cancelled++;
          if (status == 403) throw StateError('Synthetic cancellation error');
        },
      );
      final calls = <String>[];
      final bridge = await NativeMediaBridge.start(
        Uri.https('media.example.test', '/video.mp4'),
        onFailure: (failure) => failures.add(failure.status),
        clientFactory: () => MockClient.streaming((request, _) async {
          calls.add(request.url.path);
          if (request.url.path == '/next') {
            cancelledAtRedirect = cancelled;
            return http.StreamedResponse(
              Stream.value(List.filled(24, 9)),
              200,
              request: request,
              contentLength: 24,
            );
          }
          return http.StreamedResponse(
            unread.stream,
            status,
            request: request,
            headers: {if (status == 302) 'location': '/next'},
          );
        }),
      );
      addTearDown(bridge.dispose);
      expect(bridge.uri.host, '127.0.0.1');
      final response = await http
          .get(bridge.uri)
          .timeout(const Duration(seconds: 3));
      await bridge.dispose();
      await pumpEventQueue();
      expect(cancelled, 1);
      expect(failures, [if (status != 302) status]);
      expect(cancelledAtRedirect, status == 302 ? 1 : null);
      expect(response.statusCode, switch (status) {
        302 => 200,
        416 => 416,
        _ => 502,
      });
      expect(calls, ['/video.mp4', if (status == 302) '/next']);
      if (status == 302) expect(response.bodyBytes, List.filled(24, 9));
      await unread.close();
    });
  }
}
