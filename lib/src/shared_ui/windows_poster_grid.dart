import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// The sliver's width already excludes the navigation, page gutters and any
/// secondary panel. Use it for both home previews and full catalog grids.
class WindowsPosterGrid extends SliverGridDelegate {
  WindowsPosterGrid(BuildContext context)
    : captionHeight = captionHeightOf(context);

  static const gap = 12.0;
  static const titleSize = 14.0;
  static const subtitleSize = 12.0;
  static const lineHeight = 1.25;
  static const aspectRatio = 2 / 3;

  final double captionHeight;

  static int columns(double availableWidth) {
    // Grow the target size gradually on wider screens. Rounding to the nearest
    // count avoids adding a column as soon as a card crosses its target width.
    final target = (144 + availableWidth / 56).clamp(150.0, 186.0);
    final count = math.max(
      1,
      ((availableWidth + gap) / (target + gap)).round(),
    );
    // Leave room for the compact rail to appear without dropping a column
    // as the window grows past 620 logical pixels.
    return availableWidth < 600 ? math.min(3, count) : count;
  }

  static double titleHeightOf(BuildContext context) => math.max(
    26.0,
    (MediaQuery.textScalerOf(context).scale(titleSize) * lineHeight)
        .ceilToDouble(),
  );

  static double captionHeightOf(BuildContext context) {
    final subtitle = MediaQuery.textScalerOf(context).scale(subtitleSize);
    return 4 +
        titleHeightOf(context) +
        (subtitle * lineHeight).ceilToDouble() +
        3;
  }

  ({int count, double width, double height}) metrics(double availableWidth) {
    final count = columns(availableWidth);
    final width = (availableWidth - gap * (count - 1)) / count;
    final height = width / aspectRatio + captionHeight;
    return (count: count, width: width, height: height);
  }

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final (:count, :width, :height) = metrics(constraints.crossAxisExtent);
    return SliverGridRegularTileLayout(
      crossAxisCount: count,
      mainAxisStride: height + gap,
      crossAxisStride: width + gap,
      childMainAxisExtent: height,
      childCrossAxisExtent: width,
      reverseCrossAxis: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  @override
  bool shouldRelayout(WindowsPosterGrid oldDelegate) =>
      captionHeight != oldDelegate.captionHeight;
}
