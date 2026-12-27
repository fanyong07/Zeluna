import 'dart:convert';
import 'dart:io';

import 'package:anime/src/core/network/network_http_client.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _master =
    '#EXTM3U\n#EXTINF:4,\nhttps://edge.example.invalid/piece.ts\n#EXT-X-ENDLIST\n';
const _head = [0x47, 1, 2, 3, 4];
const _tail = [5, 6, 7, 8, 9];
final _hidden = utf8.encode('\ufeff \r\n#EXTM3U\n#EXTINF:4,\npart.ts\n');

void main() {
  for (final hls in [false, true]) {
    for (final scenario in [
      '200Manifest',
      '200Tagged',
      '200LongPrefix',
      '200Short',
      '200SplitNetwork',
      '200Valid',
      '200Zero',
      '200Network',
      '200Pause',
      '200Cancel',
      '206Split',
      '206Inside',
      '206Valid',
      '416Bad',
      '416Valid',
    ]) {
      test('resume $scenario HLS=$hls', () => _trial(scenario, hls));
    }

    // Split the signature inside the BOM, whitespace or actual marker. Keep
    // both the last committed video and the resumable work on rejection.
    for (final gap in [0, 122]) {
      final split = utf8.encode(
        '\ufeff \n${' ' * gap}#EXTM3U\n#EXTINF:4,\npart.ts\n',
      );
      for (final offset in [
        for (int i = 1; i <= (gap == 0 ? 12 : 4); i++) i,
        if (gap != 0)
          for (int i = 119; i <= 134; i++) i,
      ]) {
        test(
          'split manifest HLS=$hls padding=$gap at $offset',
          () => _trial('206Split', hls, split: split, offset: offset),
        );
      }
    }
  }
}

Future<void> _trial(
  String scenario,
  bool hls, {
  List<int>? split,
  int offset = 5,
}) async {
  final root = await Directory.systemTemp.createTemp('resume-matrix-');
  addTearDown(() => root.delete(recursive: true));
  final task = hls
      ? 'https://origin.example.invalid/master.m3u8'
      : 'https://origin.example.invalid/movie.mp4';
  final old = File('${root.path}/title_demo.${hls ? "hls/old.ts" : "mp4"}');
  await old.create(recursive: true);
  await old.writeAsBytes([9, 9]);
  final output = hls
      ? File('${root.path}/title_demo.hls/video/segments/segment_000000.ts')
      : old;

  late final MediaDownloadService service;
  final requests = <(String?, String?)>[];
  int forwarded = 0;
  final saved = switch (scenario) {
    '206Split' => split?.take(offset).toList() ?? ascii.encode('#EXTM'),
    '416Bad' => _hidden,
    _ => _head,
  };
  final body = switch (scenario) {
    '200Manifest' || '200Tagged' => _hidden,
    '200LongPrefix' => utf8.encode(
      '${' ' * 127}#EXTM3U\n#EXTINF:1,\nnext.ts\n',
    ),
    '200Short' => ascii.encode('#EXTM'),
    '200Zero' || '416Bad' || '416Valid' => <int>[],
    '206Split' =>
      split?.skip(offset).toList() ?? utf8.encode('3U\n#EXTINF:3,\npart.ts\n'),
    '206Inside' => utf8.encode('#EXTM3U\ninside'),
    _ => _tail,
  };
  Stream<List<int>> interrupt() async* {
    yield _head;
    service.pause('demo');
    yield _tail;
  }

  Stream<List<int>> pieces() async* {
    if (scenario == '200SplitNetwork') yield ascii.encode('#EXTM');
    if (scenario.endsWith('Network')) {
      throw const HttpException('synthetic disconnect');
    }
    if (scenario == '200Pause' || scenario == '200Cancel') {
      yield [35];
      if (scenario == '200Pause') {
        service.pause('demo');
      } else {
        service.cancel('demo');
      }
      yield [120];
      return;
    }
    for (final byte in body) {
      yield [byte];
    }
  }

  http.Client factory() => createMediaDownloadHttpClient(
    inner: MockClient.streaming((request, _) async {
      if (hls && request.url.toString() == task) {
        return http.StreamedResponse(
          Stream.value(utf8.encode(_master)),
          200,
          headers: {
            'etag': '"manifest"',
            'content-type': 'application/vnd.apple.mpegurl',
          },
          request: request,
        );
      }
      if (hls && request.headers.containsKey('Authorization')) forwarded++;
      requests.add((request.headers['range'], request.headers['if-range']));
      if (requests.length == 1) {
        return http.StreamedResponse(
          interrupt(),
          200,
          headers: {
            'etag': '"revision"',
            'content-type': hls ? 'video/mp2t' : 'video/mp4',
          },
          request: request,
        );
      }
      final retry = requests.length > 2;
      final status = retry ? 206 : int.parse(scenario.substring(0, 3));
      final start = saved.length;
      final count = retry ? _tail.length : body.length;
      return http.StreamedResponse(
        retry ? Stream.value(_tail) : pieces(),
        status,
        contentLength: retry
            ? count
            : switch (scenario) {
                '200Short' => 100,
                '200Pause' || '200Cancel' || '200Network' => null,
                _ => count,
              },
        headers: {
          'content-type': !retry && scenario == '200Tagged'
              ? 'application/vnd.apple.mpegurl'
              : 'application/octet-stream',
          'etag': status == 200 ? '"new"' : '"revision"',
          if (status == 416) 'content-range': 'bytes */$start',
          if (status == 206)
            'content-range':
                'bytes $start-${start + count - 1}/${start + count}',
        },
        request: request,
      );
    }),
  );
  service = MediaDownloadService(
    backend: IoMediaDownloadBackend(
      clientFactory: factory,
      directoryProvider: () async => root,
      availableBytesProvider: (_) async => 1 << 28,
    ),
  );
  Future<MediaDownloadResult> run([MediaDownloadResult? last]) =>
      service.download(
        taskId: 'demo',
        url: task,
        title: 'title',
        headers: {'Authorization': 'fixture'},
        format: hls ? 'HLS' : 'MP4',
        temporaryPath: last?.temporaryPath,
        targetPath: last?.path,
        etag: last?.etag,
        lastModified: last?.lastModified,
      );

  final pause = await run();
  expect(pause.paused, isTrue);
  final partial = File(
    hls
        ? '${pause.temporaryPath}/video/segments/segment_000000.ts.part'
        : pause.temporaryPath!,
  );
  expect(await partial.readAsBytes(), _head);
  if (!identical(saved, _head)) await partial.writeAsBytes(saved);

  final result = await run(pause);
  expect(requests, [(null, null), ('bytes=${saved.length}-', '"revision"')]);
  final expected = switch (scenario) {
    '200Valid' ||
    '206Valid' ||
    '206Inside' ||
    '416Valid' => MediaDownloadOutcome.completed,
    '200Manifest' ||
    '200LongPrefix' ||
    '206Split' ||
    '416Bad' => MediaDownloadOutcome.unsupported,
    '200Tagged' when !hls => MediaDownloadOutcome.unsupported,
    '200Pause' => MediaDownloadOutcome.paused,
    '200Cancel' => MediaDownloadOutcome.cancelled,
    _ => MediaDownloadOutcome.failed,
  };
  expect(result.outcome, expected, reason: result.message);
  if (result.success) {
    expect(await output.readAsBytes(), [
      if (scenario != '200Valid') ..._head,
      ...body,
    ]);
  } else {
    expect(await old.readAsBytes(), [9, 9]);
    if (result.cancelled) {
      expect(await partial.exists(), isFalse);
    } else {
      expect(await partial.readAsBytes(), saved);
      if (hls) {
        final checkpoint = jsonDecode(
          await File('${pause.temporaryPath}/download.json').readAsString(),
        );
        expect(checkpoint['validators'], isNotEmpty);
      } else {
        expect(result.etag, '"revision"');
      }
      if (scenario.startsWith('200')) {
        final restored = await run(result);
        expect(restored.success, isTrue, reason: restored.message);
        expect(requests, [
          (null, null),
          ('bytes=5-', '"revision"'),
          ('bytes=5-', '"revision"'),
        ]);
        expect(await output.readAsBytes(), [..._head, ..._tail]);
      }
    }
  }
  expect(forwarded, 0);
}
