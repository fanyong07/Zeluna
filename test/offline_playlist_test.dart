import 'dart:io';

import 'package:anime/src/player/video/native_media_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late NativeMediaTransport transport;
  late File master;
  late File track;
  late File chunk;
  final bytes = List.generate(188 * 6, (i) => i % 188 == 0 ? 0x47 : 0);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zeluna-legacy-');
    transport = NativeMediaTransport();
    master = File.fromUri(root.uri.resolve('第 1 集.hls/index.m3u8'));
    track = File.fromUri(master.uri.resolve('video/index.m3u8'));
    chunk = File.fromUri(track.uri.resolve('segments/segment_000000.png'));
    await chunk.parent.create(recursive: true);
    await master.writeAsString(
      '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nvideo/index.m3u8\n',
    );
    await track.writeAsString(
      '#EXTM3U\n#EXTINF:4,\nsegments/segment_000000.png\n#EXT-X-ENDLIST\n',
    );
    await chunk.writeAsBytes(bytes);
  });

  tearDown(() async {
    await transport.dispose();
    await root.delete(recursive: true);
  });

  Future<Uri> open() async => Uri.parse(
    (await transport.prepare(master.uri.toString(), headers: const {})).uri,
  );

  test(
    'legacy HLS stays local and requires no redownload or rewrite',
    () async {
      final media = await transport.prepare(
        master.uri.toString(),
        headers: const {},
      );
      expect(
        media.uri.replaceAll('\\', '/'),
        master.path.replaceAll('\\', '/'),
      );
      expect(await track.readAsString(), contains('.png'));
      expect(await chunk.readAsBytes(), bytes);
      await transport.stopForSwitch(() async {});
    },
  );

  test('missing child files are reported before native open', () async {
    await chunk.rename('${chunk.path}.missing');
    await expectLater(open(), throwsFormatException);
  });

  test('normal offline HLS stays on disk without a relay', () async {
    await track.writeAsString(
      (await track.readAsString()).replaceAll('.png', '.ts'),
    );
    await chunk.rename(chunk.path.replaceAll('.png', '.ts'));
    final media = await transport.prepare(
      master.uri.toString(),
      headers: const {},
    );
    expect(media.uri.replaceAll('\\', '/'), master.path.replaceAll('\\', '/'));
  });

  test('reject external references in a managed offline package', () async {
    await track.writeAsString(
      '#EXTM3U\n#EXTINF:4,\nhttps://example.invalid/segment.ts\n#EXT-X-ENDLIST\n',
    );
    await expectLater(open(), throwsFormatException);
  });

  test('an image alone never qualifies as a video', () async {
    await chunk.writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
    await expectLater(open(), throwsFormatException);
  });
}
