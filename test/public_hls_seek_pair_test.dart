import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final parent = Uri.https('media.example.test', '/master.m3u8');
  if (!Platform.isWindows) {
    test('public HLS read-ahead is rejected outside Windows', () async {
      await expectLater(
        NativeMediaBridge.start(
          parent,
          manifestOnly: true,
          readAheadPublicHls: true,
        ),
        throwsA(isA<NetworkSecurityException>()),
      );
    });
    return;
  }

  for (final shape in [
    'long',
    'second jump',
    'ordinary',
    'small',
    'fast',
    'late headers',
    'short',
    'discontinuous',
    'multi',
    'audio',
  ]) {
    test('cold HLS jump protects the current pair ($shape)', () async {
      final urls = <String>[];
      final pending = StreamController<List<int>>();
      final client = http.Client();
      final size = shape == 'small' ? 96 * 1024 : 768 * 1024;
      final paired = shape == 'long' || shape == 'second jump';
      final master = [
        '#EXTM3U',
        if (shape == 'audio')
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="alt",NAME="Original",URI="a.m3u8"',
        '#EXT-X-STREAM-INF:BANDWIDTH=800000',
        'v.m3u8',
        if (shape == 'multi') ...[
          '#EXT-X-STREAM-INF:BANDWIDTH=280000',
          'l.m3u8',
        ],
      ].join('\n');
      final media = [
        '#EXTM3U',
        '#EXT-X-TARGETDURATION:8',
        '#EXT-X-KEY:METHOD=NONE',
        for (var i = 0; i < 13; i++) ...[
          if (i == 4 && shape == 'discontinuous') '#EXT-X-DISCONTINUITY',
          '#EXTINF:${i == 6 && shape == "short" || i == 12 ? 2 : 8},',
          'seg$i.ts',
        ],
        '#EXT-X-ENDLIST',
      ].join('\n');
      final failures = <String>[];
      final bridge = await NativeMediaBridge.start(
        parent,
        manifestOnly: true,
        readAheadPublicHls: true,
        onFailure: (e) => failures.add(e.kind.name),
        clientFactory: () => MockClient.streaming((request, _) async {
          final path = request.url.path;
          if (path.endsWith('.m3u8')) {
            final text = path == '/master.m3u8' ? master : media;
            return http.StreamedResponse(Stream.value(utf8.encode(text)), 200);
          }
          urls.add(path);
          if (path == '/seg0.ts' && shape == 'late headers') {
            await Future<void>.delayed(const Duration(milliseconds: 400));
          }
          Stream<List<int>> bytes() async* {
            yield Uint8List(size ~/ 2);
            if (path == '/seg0.ts' && shape != 'fast') {
              await Future<void>.delayed(const Duration(milliseconds: 600));
            }
            yield Uint8List(size ~/ 2);
          }

          return http.StreamedResponse(
            path == '/seg6.ts' ? pending.stream : bytes(),
            200,
            request: request,
            headers: const {
              'content-type': 'video/mp2t',
              'cache-control': 'no-store',
            },
            contentLength: size,
          );
        }),
      );
      addTearDown(() async {
        client.close();
        unawaited(pending.close());
        await bridge.dispose();
      });
      Future<List<Uri>> links(Uri uri) async {
        final result = await client.get(uri);
        expect(result.statusCode, 200);
        return const LineSplitter()
            .convert(result.body)
            .where((l) => l.startsWith('http:'))
            .map(Uri.parse)
            .toList();
      }

      final segments = await links((await links(bridge.uri)).first);
      expect(segments, hasLength(13));
      Future<void> read(int index) async {
        expect((await client.get(segments[index])).bodyBytes.length, size);
        await pumpEventQueue();
      }

      if (shape != 'ordinary') bridge.reportHlsCorrection();
      await read(0);
      await read(1);
      expect(urls, contains('/seg3.ts'));
      await read(5);
      expect(urls, contains('/seg6.ts'));
      expect(urls.contains('/seg7.ts'), !paired);
      final bytes = Completer<void>();
      final request = client.send(http.Request('GET', segments[6]));
      await pumpEventQueue();
      pending.add(Uint8List(size ~/ 2));
      final response = await request.timeout(const Duration(seconds: 2));
      final body = response.stream
          .map((chunk) {
            if (!bytes.isCompleted) bytes.complete();
            return chunk.length;
          })
          .fold<int>(0, (a, b) => a + b);
      await bytes.future.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(urls, contains('/seg7.ts'));
      expect(urls.contains('/seg8.ts'), !paired);
      if (shape == 'second jump') await read(9);
      pending.add(Uint8List(size ~/ 2));
      await pending.close();
      expect(await body, size);
      await pumpEventQueue();
      if (shape == 'second jump') {
        expect(urls, contains('/seg10.ts'));
        expect(urls, isNot(contains('/seg8.ts')));
      } else {
        await read(7);
        expect(urls, contains('/seg8.ts'));
        expect(urls, contains('/seg9.ts'));
      }
      expect(urls.where((v) => v == '/seg6.ts'), hasLength(1));
      expect(failures, isEmpty);
    });
  }
}
