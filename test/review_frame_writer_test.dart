import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import '../integration_test/support/review_frame_writer.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('review-'));
  tearDown(() => dir.delete(recursive: true));

  test(
    'padded BGRA snapshots are independent of the caller and screen',
    () async {
      final writer = ReviewFrameWriter();
      final path = '${dir.path}/test.png';
      final b = Uint8List.fromList([
        1,
        2,
        3,
        0,
        5,
        6,
        7,
        0,
        9,
        9,
        9,
        9,
        8,
        7,
        6,
        0,
        4,
        3,
        2,
        0,
        0,
        0,
        0,
        0,
      ]);
      writer.add(path, b, 2, 2, 12);
      b.fillRange(0, b.length, 255);
      await writer.finish();
      final image = img.decodePng(await File(path).readAsBytes())!;
      expect(image.width, 2);
      expect(image.height, 2);
      expect(image.getPixel(0, 0).toList(), [3, 2, 1]);
      expect(image.getPixel(1, 1).toList(), [2, 3, 4]);
    },
  );

  test(
    'long frames are sampled at their original stride without a GPU',
    () async {
      final writer = ReviewFrameWriter();
      final path = '${dir.path}/large.png';
      final b = Uint8List(3136 * 4)..[3136 * 2 + 8] = 71;
      writer.add(path, b, 782, 4, 3136);
      await writer.finish();
      final image = img.decodePng(await File(path).readAsBytes())!;
      expect((image.width, image.height), (391, 2));
      expect(image.getPixel(1, 1).b, 71);
    },
  );

  test(
    'invalid dimensions and output collisions cannot count as a capture',
    () async {
      final writer = ReviewFrameWriter();
      final path = '${dir.path}/test.png';
      final bytes = Uint8List(16);
      expect(() => writer.add(path, bytes, 2, 2, 2), throwsStateError);
      expect(() => writer.add(path, bytes, 2, 3, 8), throwsStateError);
      await File(path).writeAsString('original');
      writer.add(path, bytes, 2, 2, 8);
      await expectLater(writer.finish(), throwsStateError);
      expect(await File(path).readAsString(), 'original');
    },
  );
}
