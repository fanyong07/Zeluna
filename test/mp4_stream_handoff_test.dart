import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  if (!Platform.isWindows) return;
  const payload = 48;
  const moov = 1024 * 1024;
  const cut = 640 * 1024;
  final file = Uint8List(moov + 256 * 1024);
  final view = ByteData.sublistView(file);
  void box(int off, int size, String name) {
    view.setUint32(off, size);
    file.setRange(off + 4, off + 8, name.codeUnits);
  }

  box(0, 32, 'ftyp');
  box(32, 8, 'free');
  box(40, moov - 40, 'mdat');
  for (int i = payload; i < moov; ++i) {
    file[i] = i % 251;
  }
  box(moov, file.length - moov, 'moov');
  box(moov + 8, 108, 'mvhd');

  Future<List<int>> opens({
    String path = 'movie.mp4',
    Map<String, String> headers = const {},
    Duration resume = Duration.zero,
    String? control,
    String? tailControl,
    bool changed = false,
    bool conditional = false,
    bool partial = false,
    bool weak = false,
    bool repeat = false,
    int media = payload,
    int? drop,
    bool silent = false,
    bool closing = false,
    bool oversized = false,
    bool damaged = false,
    Map<String, String> tailHeaders = const {},
  }) async {
    final source = Uri.parse('https://media.example.test/$path');
    final reads = <int>[];
    final errors = <int?>[];
    final release = Completer<void>();
    final checking = Completer<void>();
    Future<http.StreamedResponse> serve(http.BaseRequest r, _) async {
      final first = int.parse(r.headers['range']!.split('=')[1].split('-')[0]);
      reads.add(first);
      final end = partial && first == moov ? file.length - 1 : file.length;
      if (first == cut) {
        expect(r.headers['If-Range'], '"v1"');
        expect(r.headers['Range'], 'bytes=$cut-${file.length - 1}');
      }
      Stream<List<int>> bytes() async* {
        var i = first;
        if (first == 0) {
          // Do not race the decoder. Only release the rest of the first
          // stream after the exact trailer has arrived and the peer is gone.
          i = oversized ? 416 * 1024 : 65536;
          yield Uint8List.sublistView(file, 0, i);
          await release.future;
        }
        while (i < end) {
          if (first == 0 && i == drop) return;
          if (first == 0 && i < 192 * 1024) {
            await Future<void>.delayed(const Duration(milliseconds: 8));
          }
          if (first == 0 && (silent || closing) && i == 320 * 1024) {
            checking.complete();
            await Future<void>.delayed(const Duration(milliseconds: 240));
          }
          final next = (i + 32768).clamp(0, end);
          if (first == moov && i == moov && damaged) {
            yield Uint8List.fromList(file.sublist(i, next))..[4] = 0;
          } else {
            yield Uint8List.sublistView(file, i, next);
          }
          i = next;
        }
      }

      return http.StreamedResponse(
        bytes(),
        206,
        request: r,
        contentLength: end - first,
        headers: {
          'content-type': 'video/mp4',
          'content-range': 'bytes $first-${end - 1}/${file.length}',
          'etag': weak
              ? 'W/"v1"'
              : changed && first == moov
              ? '"v2"'
              : '"v1"',
          'date': HttpDate.format(DateTime.now()),
          'cache-control':
              (first == moov ? tailControl : control) ?? 'public, max-age=90',
          if (first == moov) ...tailHeaders,
        },
      );
    }

    final b = await NativeMediaBridge.start(
      source,
      headers: headers,
      resumePosition: resume,
      recoverPublicMp4: true,
      onFailure: (e) => errors.add(e.status),
      clientFactory: () => MockClient.streaming(serve),
    );
    final active = http.Client();
    try {
      final head = await active.send(
        http.Request('GET', b.uri)..headers['Range'] = 'bytes=0-',
      );
      final reader = StreamIterator(head.stream);
      expect(await reader.moveNext(), isTrue);
      expect(
        reader.current,
        Uint8List.sublistView(file, 0, reader.current.length),
      );
      final tail = await http.get(b.uri, headers: {'Range': 'bytes=$moov-'});
      expect(tail.statusCode, 206);
      await reader.cancel();
      active.close();
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 70));
      if (closing) {
        final pending = http
            .get(b.uri, headers: {'Range': 'bytes=$media-'})
            .then<void>((_) {}, onError: (Object _) {});
        await checking.future.timeout(const Duration(seconds: 2));
        await b.dispose();
        await pending;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(errors, isEmpty);
        return reads;
      }
      for (int i = 0; i < (repeat ? 2 : 1); i++) {
        final body = await http.get(
          b.uri,
          headers: {
            'Range': 'bytes=$media-',
            if (conditional) 'If-Range': '"v1"',
          },
        );
        expect(body.statusCode, 206);
        expect(
          body.headers['content-range'],
          'bytes $media-${file.length - 1}/${file.length}',
        );
        expect(body.headers['cache-control'], 'no-store');
        expect(body.contentLength, file.length - media);
        expect(
          listEquals(body.bodyBytes, Uint8List.sublistView(file, media)),
          isTrue,
        );
      }
      expect(errors, isEmpty);
      return reads;
    } finally {
      if (!release.isCompleted) release.complete();
      active.close();
      await b.dispose();
    }
  }

  test(
    'one fresh MP4 stream survives its exact trailer round trip only once',
    () async {
      expect(await opens(repeat: true), [0, moov, payload]);
    },
  );

  test('disposal during handoff cannot launch another request', () async {
    expect(await opens(closing: true), [0, moov]);
  });

  test('a broken held stream resumes at the exact absolute byte', () async {
    expect(await opens(drop: cut), [0, moov, cut]);
  });

  test('a silent or short prefix falls back to the original request', () async {
    const normal = [0, moov, payload];
    expect(await opens(silent: true), normal);
    expect(await opens(drop: 320 * 1024), normal);
    expect(await opens(oversized: true), normal);
  });

  test(
    'untrusted requests and restricted responses cannot share first bytes',
    () async {
      const normal = [0, moov, payload];
      expect(await opens(path: 'movie.mp4?k=test'), normal);
      expect(await opens(headers: {'X-Test': 'yes'}), normal);
      expect(await opens(resume: const Duration(seconds: 10)), normal);
      expect(await opens(control: 'no-store'), normal);
      expect(await opens(tailControl: 'private'), normal);
      expect(await opens(tailControl: 'max-age=0'), normal);
      expect(await opens(control: 'no-cache'), normal);
      expect(await opens(tailHeaders: {'vary': 'Origin'}), normal);
      expect(await opens(tailHeaders: {'age': '89'}), normal);
      expect(await opens(damaged: true), normal);
      expect(await opens(weak: true), normal);
      expect(await opens(partial: true), normal);
      expect(await opens(conditional: true), normal);
      expect(await opens(changed: true), normal);
      expect(await opens(media: payload + 1), [0, moov, payload + 1]);
    },
  );
}
