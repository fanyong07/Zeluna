import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

/// Only the central word repaints. There is no video decode, timer or cached
/// animation frame sequence, and all graphics resources belong to this launch.
class ZelunaWordmark extends StatefulWidget {
  const ZelunaWordmark({
    super.key,
    required this.progress,
    required this.onPrepared,
  });

  static const intro = Duration(milliseconds: 1665);
  final ValueListenable<double> progress;
  final ValueChanged<bool> onPrepared;

  @override
  State<ZelunaWordmark> createState() => _ZelunaWordmarkState();
}

class _ZelunaWordmarkState extends State<ZelunaWordmark> {
  ui.Image? _contours;
  ui.FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    ui.Image? image;
    ui.FragmentShader? shader;
    try {
      final buffer = await ui.ImmutableBuffer.fromAsset(
        'assets/brand/zeluna_contours.png',
      );
      final codec = await ui.instantiateImageCodecFromBuffer(buffer);
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      if (!mounted) {
        image.dispose();
        return;
      }
      final program = await ui.FragmentProgram.fromAsset(
        'assets/shaders/zeluna_launch.frag',
      );
      if (mounted) {
        shader = program.fragmentShader();
        shader.setImageSampler(0, image, filterQuality: ui.FilterQuality.low);
      }
    } catch (error) {
      // A missing graphics feature must not stop the app from starting.
      shader?.dispose();
      shader = null;
      debugPrint('Launch artwork unavailable: ${error.runtimeType}');
    }
    if (!mounted) {
      image?.dispose();
      return;
    }
    // Publish both resources together. A runtime rebuild between the two
    // awaits must not briefly paint the solid fallback before the first Z.
    setState(() {
      _contours = image;
      _shader = shader;
    });
    // Start the clock after the first draw, not while the logo is decoding
    // or the renderer is compiling its first pipeline on a cold device.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onPrepared(_shader != null);
    });
  }

  @override
  void dispose() {
    _shader?.dispose();
    _contours?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, bounds) {
        final size = bounds.biggest;
        if (size.isEmpty) return const SizedBox.shrink();
        // The visible glyphs occupy 80% of the texture, with room for the
        // halo. Blend between 1/3 of a desktop and 5/9 of a portrait screen.
        final portrait = ((1.6 - size.aspectRatio) / 1.05).clamp(0.0, 1.0);
        final width =
            math.min(
              size.width * (1 / 3 + portrait * 2 / 9),
              size.height * 0.9,
            ) /
            0.8;
        return Center(
          child: RepaintBoundary(
            child: CustomPaint(
              key: const ValueKey('zeluna-wordmark'),
              size: Size(width, width * 384 / 1200),
              painter: _WordmarkPainter(
                widget.progress,
                ratio,
                _contours,
                _shader,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WordmarkPainter extends CustomPainter {
  _WordmarkPainter(this.progress, this.ratio, this.image, this.shader)
    : super(repaint: progress);

  final ValueListenable<double> progress;
  final double ratio;
  final ui.Image? image;
  final ui.FragmentShader? shader;

  @override
  void paint(Canvas canvas, Size size) {
    final texture = image;
    if (texture == null || size.isEmpty) return;
    final bounds = Offset.zero & size;
    final effect = shader;
    if (effect == null) {
      // The red channel encodes the signed distance with the outline at 128.
      // Map the narrow band from 120 to 136 to a static white silhouette.
      const row = [15.0, 0.0, 0.0, 0.0, -1800.0];
      canvas.drawImageRect(
        texture,
        Rect.fromLTWH(
          0,
          0,
          texture.width.toDouble(),
          texture.height.toDouble(),
        ),
        bounds,
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = const ColorFilter.matrix([
            ...row,
            ...row,
            ...row,
            0,
            0,
            0,
            0,
            255,
          ]),
      );
      return;
    }
    effect
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, progress.value * ZelunaWordmark.intro.inMilliseconds / 1000)
      ..setFloat(3, texture.width / (size.width * ratio));
    canvas.drawRect(bounds, Paint()..shader = effect);
  }

  @override
  bool shouldRepaint(_WordmarkPainter oldDelegate) =>
      progress != oldDelegate.progress ||
      ratio != oldDelegate.ratio ||
      image != oldDelegate.image ||
      shader != oldDelegate.shader;
}
