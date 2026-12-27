import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Optional QA evidence. PNG encoding must not stall the playback clock
/// or depend on the desktop renderer meeting a screenshot deadline.
final class ReviewFrameWriter {
  Future<void> _tail = Future.value();
  var _queued = 0;
  var _failed = false;

  void add(String path, Uint8List bytes, int width, int height, int stride) {
    if (width < 2 ||
        height < 2 ||
        stride < width * 4 ||
        (height - 1) * stride + width * 4 > bytes.length) {
      throw StateError('Invalid native snapshot shape');
    }
    if (_queued >= 3 || _failed) {
      throw StateError('Review frame writer unavailable');
    }
    final data = TransferableTypedData.fromList([bytes]);
    _queued++;
    _tail = _tail.then((_) async {
      try {
        await _write(path, data, width, height, stride);
      } catch (_) {
        _failed = true;
      } finally {
        _queued--;
      }
    });
  }

  Future<void> finish() async {
    await _tail;
    if (_failed) throw StateError('Review frame was not saved');
  }

  // Capture only the plain arguments. A State or media handle cannot be
  // transferred to a Dart isolate.
  static Future<void> _write(
    String path,
    TransferableTypedData data,
    int width,
    int height,
    int stride,
  ) => Isolate.run(() async {
    final bytes = data.materialize().asUint8List();
    final step = (width / 780).ceil();
    final w = width ~/ step;
    final h = height ~/ step;
    if (h == 0) throw StateError('Invalid review height');
    final pixels = Uint8List(w * h * 3);
    for (int y = 0, out = 0; y < h; ++y) {
      for (var x = 0; x < w; ++x, out += 3) {
        final i = (y * stride + x * 4) * step;
        pixels[out] = bytes[i + 2];
        pixels[out + 1] = bytes[i + 1];
        pixels[out + 2] = bytes[i];
      }
    }
    final frame = img.Image.fromBytes(
      width: w,
      height: h,
      bytes: pixels.buffer,
      numChannels: 3,
    );
    final encoded = img.encodePng(frame, level: 1, filter: img.PngFilter.none);
    final file = await File(path).create(exclusive: true);
    await file.writeAsBytes(encoded);
  });
}
