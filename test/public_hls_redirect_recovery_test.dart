import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _page = {
  'Origin': 'https://site.example.test',
  'Referer': 'https://site.example.test/detail/24',
};
const _tag = '"same-file"';
const _prefix = 48 * 1024;
const _size = 640 * 1024;
final _bytes = Uint8List.fromList(
  List.generate(_size, (i) => i * 3 + i ~/ 255),
);

void main() {
  if (!Platform.isWindows) return;
  test(
    'a slow redirected public HLS read compares the exact final GET',
    () async {
      await _read('valid');
    },
  );

  test(
    'only the refusing endpoint cools down, even after a redirect',
    () => _read('limit'),
  );
  test(
    'an altered page context cannot replace an active transfer',
    () => _read('changed-page'),
  );
  test(
    'a previous network reset does not prevent a proved demand recovery',
    () async {
      await Future.wait([_read('after-reset'), _read('after-http')]);
    },
  );

  test(
    'a winning read that ends early cannot count as a full segment',
    () => _read('short-winner'),
  );

  test(
    'three sustained samples can win without lowering the required lead',
    () async {
      await Future.wait([
        for (final name in [
          'paced',
          'paced-first-late',
          'paced-second-late',
          'paced-third-late',
          'paced-revival',
          'paced-spike',
          'paced-conflict',
          'paced-catch-up',
        ])
          _read(name),
      ]);
    },
  );

  test(
    'slow headers may precede sustained bytes but not a single late burst',
    () async {
      await Future.wait([_read('paced-setup'), _read('paced-setup-pulse')]);
    },
  );

  test('uncertain hops or representations cannot start a second GET', () async {
    for (final batch in [
      ['query', 'private', 'vary', 'weak', 'middle-query'],
      ['first-query', 'denied', 'hop-cookie', 'short', 'late-policy'],
    ]) {
      await Future.wait(batch.map(_read));
    }
  });

  test(
    'redirect, changed range, tag, bytes or restrictions keep the original stream',
    () async {
      await Future.wait([
        for (final error in [
          'redirect',
          'range',
          'tag',
          'mismatch',
          'restricted',
          'wrong-end',
        ])
          _read(error),
      ]);
    },
  );
}

Future<void> _read(String kind) async {
  final source = Uri.parse('https://media.example.test/film.m3u8');
  final destination = Uri.parse(
    'https://video.example.test/chunk.ts${kind == 'query' ? '?a=b' : ''}',
  );
  final middle = Uri.parse('https://edge.example.test/route?a=b');
  final first = '0.ts${kind == 'first-query' ? '?a=b' : ''}';
  var failures = 0;
  final requests = <http.BaseRequest>[];
  final afterError = kind.startsWith('after-');
  final paced = kind.startsWith('paced');
  final setup = kind.startsWith('paced-setup');
  final recover =
      kind == 'valid' ||
      kind == 'after-reset' ||
      kind == 'paced' ||
      kind == 'paced-setup';
  final length = kind == 'short' ? _prefix + 1024 : _size;
  // A real consumer holds pressure for two seconds. On an invalid trial
  // deliver the original slowly so a mistaken handoff cannot hide a bug.
  var originalFinished = false;
  Stream<List<int>> slow() async* {
    yield Uint8List.sublistView(_bytes, 0, _prefix);
    var offset = _prefix;
    if (setup) {
      // Keep the old demand alive without catching the three samples.
      await Future<void>.delayed(const Duration(milliseconds: 3500));
      offset += 32 * 1024;
      yield Uint8List.sublistView(_bytes, _prefix, offset);
    }
    if (kind == 'paced-catch-up') {
      await Future<void>.delayed(const Duration(milliseconds: 3400));
      offset += 320 * 1024;
      yield Uint8List.sublistView(_bytes, _prefix, offset);
    }
    await Future<void>.delayed(
      Duration(
        milliseconds: switch (kind) {
          'paced-revival' => 5700,
          'paced-catch-up' => 3100,
          _ =>
            setup
                ? 5000
                : paced
                ? 7200
                : 3200,
        },
      ),
    );
    originalFinished = true;
    yield Uint8List.sublistView(_bytes, offset, length);
  }

  final bridge = await NativeMediaBridge.start(
    source,
    headers: _page,
    manifestOnly: true,
    readAheadPublicHls: true,
    onFailure: (_) => failures++,
    clientFactory: () => MockClient.streaming((request, _) async {
      requests.add(request);
      final url = request.url;
      http.StreamedResponse hop(Uri next) => http.StreamedResponse(
        const Stream.empty(),
        302,
        request: request,
        headers: {
          'location': next.toString(),
          if (kind == 'hop-cookie') 'set-cookie': 'fixture=1',
        },
      );
      if (url == source) {
        final manifest =
            '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\n$first\n#EXTINF:10,\nnext.ts\n'
            '${afterError ? "#EXTINF:10,\nold.ts\n" : ""}#EXT-X-ENDLIST\n';
        return http.StreamedResponse(
          Stream.value(utf8.encode(manifest)),
          200,
          request: request,
        );
      }
      if (url == source.resolve('old.ts')) {
        if (kind == 'after-reset') throw const SocketException('stream closed');
        return http.StreamedResponse(
          const Stream.empty(),
          404,
          request: request,
        );
      }
      if (url == source.resolve('next.ts')) {
        return http.StreamedResponse(
          Stream.value(Uint8List(188)),
          200,
          request: request,
          contentLength: 188,
        );
      }
      if (url == source.resolve(first)) {
        return hop(kind == 'middle-query' ? middle : destination);
      }
      if (url == middle) return hop(destination);
      if (url != destination) {
        return http.StreamedResponse(
          const Stream.empty(),
          404,
          request: request,
        );
      }
      final range = request.headers['if-range'];
      if (range == null) {
        return http.StreamedResponse(
          slow(),
          206,
          request: request,
          contentLength: length,
          headers: {
            'content-type': 'application/octet-stream',
            'content-range': 'bytes 0-${length - 1}/$length',
            'cache-control': kind == 'private'
                ? 'private'
                : 'public,max-age=300',
            'etag': kind == 'weak' ? 'W/$_tag' : _tag,
            if (kind == 'vary') 'vary': 'Origin',
            if (kind == 'denied') 'retry-after': '90',
            if (kind == 'late-policy') 'pragma': 'no-cache',
          },
        );
      }
      if (kind == 'redirect') return hop(destination.resolve('/other'));
      if (kind == 'limit') {
        return http.StreamedResponse(
          const Stream.empty(),
          429,
          request: request,
          headers: {'retry-after': '60'},
        );
      }
      const start = _prefix - 16384;
      final tail = _bytes.sublist(start);
      if (kind == 'mismatch' || kind == 'paced-conflict') tail[10] ^= 255;
      if (paced) {
        await Future<void>.delayed(Duration(milliseconds: setup ? 1990 : 1050));
      }
      Stream<List<int>> steady() async* {
        await Future<void>.delayed(
          Duration(milliseconds: kind == 'paced-first-late' ? 1800 : 1100),
        );
        if (kind == 'paced-setup-pulse') {
          yield tail;
          return;
        }
        final mid = (kind == 'paced-spike' ? 300 : 160) * 1024;
        yield Uint8List.sublistView(tail, 0, mid);
        await Future<void>.delayed(
          Duration(milliseconds: kind == 'paced-second-late' ? 1800 : 1100),
        );
        yield Uint8List.sublistView(tail, mid, 320 * 1024);
        await Future<void>.delayed(
          Duration(milliseconds: kind == 'paced-third-late' ? 1800 : 1100),
        );
        yield Uint8List.sublistView(tail, 320 * 1024, 480 * 1024);
        yield Uint8List.sublistView(tail, 480 * 1024);
      }

      // All rejected trials also differ *after* the overlap.
      if (!recover && kind != 'short-winner') {
        tail[setup ? 65536 : 24576] ^= 255;
      }
      return http.StreamedResponse(
        paced
            ? steady()
            : Stream.value(
                kind == 'short-winner' ? tail.sublist(0, 320 * 1024) : tail,
              ),
        206,
        request: kind == 'wrong-end'
            ? http.Request('GET', destination.resolve('/other'))
            : kind == 'changed-page'
            ? (http.Request('GET', destination)
                ..headers.addAll(request.headers)
                ..headers['Origin'] = 'https://other.example.test')
            : request,
        contentLength: tail.length,
        headers: {
          'content-type': 'application/octet-stream',
          'content-range':
              'bytes ${kind == 'range' ? start + 1 : start}-${length - 1}/$length',
          'etag': kind == 'tag' ? '"other"' : _tag,
          if (kind == 'restricted') 'cache-control': 'no-store',
        },
      );
    }),
  );
  try {
    final playlist = (await http.get(bridge.uri)).body;
    final parts = playlist
        .split('\n')
        .where((s) => s.startsWith('http'))
        .map(Uri.parse)
        .toList();
    final segment = parts.first;
    if (afterError) {
      final failed = await http.get(parts.last, headers: {'Range': 'bytes=0-'});
      expect(failed.statusCode, greaterThanOrEqualTo(400));
    }
    if (kind == 'short-winner') {
      try {
        final truncated = await http
            .get(segment, headers: {'Range': 'bytes=0-'})
            .timeout(const Duration(seconds: 7));
        expect(truncated.statusCode, greaterThanOrEqualTo(400));
      } on http.ClientException {
        // The reader had already emitted the validated initial bytes.
      }
      expect(failures, 1);
      expect(
        requests.where((r) => r.headers.containsKey('if-range')),
        hasLength(1),
      );
      return;
    }
    final result = await http
        .get(segment, headers: {'Range': 'bytes=0-'})
        .timeout(Duration(seconds: setup ? 11 : 8));
    expect(result.statusCode, 206, reason: kind);
    expect(
      sha256.convert(result.bodyBytes),
      sha256.convert(_bytes.sublist(0, length)),
      reason: kind,
    );
    final trials = requests.where((r) => r.headers.containsKey('if-range'));
    const attempted = {
      'valid',
      'redirect',
      'range',
      'tag',
      'mismatch',
      'restricted',
      'wrong-end',
      'limit',
      'after-reset',
      'changed-page',
    };
    expect(
      trials.length,
      paced || attempted.contains(kind) ? 1 : 0,
      reason: kind,
    );
    expect(
      requests.length,
      4 +
          trials.length +
          (kind == 'middle-query' || kind == 'after-reset' ? 1 : 0),
      reason: kind,
    );
    if (trials.isNotEmpty) {
      final trial = trials.single;
      expect(trial.url, destination);
      expect(trial.headers['if-range'], _tag);
      expect(trial.headers['range'], 'bytes=${_prefix - 16384}-${length - 1}');
      expect(trial.headers['accept-encoding'], 'identity');
      for (final entry in _page.entries) {
        expect(trial.headers[entry.key], entry.value);
      }
    }
    expect(originalFinished, !recover, reason: kind);
    if (afterError) {
      expect(requests.any((r) => r.url.path.endsWith('/next.ts')), isFalse);
    }
    if (kind == 'limit') {
      final buffered = await http.get(parts[1], headers: {'Range': 'bytes=0-'});
      expect(buffered.statusCode, 200);
      expect(buffered.bodyBytes.length, 188);
      expect(
        requests.where((r) => r.url.path.endsWith('/next.ts')),
        hasLength(1),
      );
      final seen = requests.where((r) => r.url == destination).length;
      final blocked = await http.get(parts[0], headers: {'Range': 'bytes=0-'});
      expect(blocked.statusCode, greaterThanOrEqualTo(400));
      expect(requests.where((r) => r.url == destination), hasLength(seen));
    }
  } finally {
    await bridge.dispose();
  }
}
