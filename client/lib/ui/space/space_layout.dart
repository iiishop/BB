import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureType;

import 'package:flutter/material.dart';

import '../display_features.dart';

bool _isFlatCrease(DisplayFeature feature) =>
    feature.type == DisplayFeatureType.fold && isFlatFoldFeature(feature);

/// Width breakpoints are chosen after rendering the real widget at phone, PC
/// and simulated-fold sizes. They are UI policy, never device names.
abstract final class SpaceBreakpoints {
  /// Below this width the app uses the touch bottom bar and a single pane.
  static const double compact = 720;

  /// At or above this width a selected post gets a second, independent pane.
  static const double masterDetail = 900;

  /// Smallest pane that can still show a feed card or a detail column.
  static const double minPane = 320;

  /// Editor columns become side-by-side at this width.
  static const double composeTwoColumn = 1000;
}

/// Resolved layout for one Space frame.
///
/// A vertical flat crease can split content when both panes fit.
/// A blocking fold or hinge can limit content to a single pane.
class SpaceLayout {
  const SpaceLayout({
    required this.size,
    required this.contentRect,
    required this.compact,
    required this.rail,
    required this.masterDetail,
    required this.verticalHingeX,
    this.verticalHingeWidth = 0,
    this.singleFoldPane = false,
    required this.horizontalHingeY,
    required this.composeTwoColumn,
  });

  final Size size;

  /// The rect content may occupy without crossing an occlusion.
  final Rect contentRect;
  final bool compact;
  final bool rail;
  final bool masterDetail;

  /// Local x of the vertical hinge, after the host rail is accounted for.
  final double? verticalHingeX;
  final double verticalHingeWidth;
  final bool singleFoldPane;

  /// Screen-space y of the horizontal hinge, when one is present.
  final double? horizontalHingeY;
  final bool composeTwoColumn;

  double get contentWidth => contentRect.width;

  /// The feed/detail split, respecting the hinge when it lies inside the
  /// usable content. Both returned paddings keep content off the hinge.
  ({double leftWidth, double rightWidth}) panes() {
    if (!masterDetail) {
      return (leftWidth: contentWidth, rightWidth: 0);
    }
    final double hinge = verticalHingeX ?? contentRect.center.dx;
    final double gap = verticalHingeX == null ? 0 : 8;
    final double left = math.min(
      math.max(hinge - gap - contentRect.left, 0),
      contentWidth,
    );
    final double right = math.min(
      math.max(contentRect.right - hinge - gap, 0),
      contentWidth,
    );
    if (verticalHingeX == null) {
      final double leftWidth = math.min(
        math.max(contentWidth * 0.44, 380),
        math.min(560, contentWidth - SpaceBreakpoints.minPane),
      );
      return (leftWidth: leftWidth, rightWidth: contentWidth - leftWidth);
    }
    return (leftWidth: left, rightWidth: right);
  }

  /// Horizontal padding applied to one pane so content stays clear of a
  /// vertical hinge at its edge.
  EdgeInsets panePadding({required bool left}) {
    if (verticalHingeX == null) {
      return const EdgeInsets.symmetric(horizontal: 8);
    }
    return left
        ? const EdgeInsets.only(left: 8, right: 8)
        : const EdgeInsets.only(left: 8, right: 8);
  }

  static SpaceLayout of(BuildContext context, {double? shellWidth}) {
    final MediaQueryData media = MediaQuery.of(context);
    final Size size = media.size;
    final bool compact = size.width < SpaceBreakpoints.compact;
    final bool compactShell =
        (shellWidth ?? size.width) < SpaceBreakpoints.compact;
    DisplayFeature? vertical;
    DisplayFeature? horizontal;
    for (final DisplayFeature feature in media.displayFeatures) {
      if (!isFoldFeature(feature) || (compactShell && _isFlatCrease(feature))) {
        continue;
      }
      final Rect bounds = feature.bounds;
      if (bounds.height > 1 && bounds.height > bounds.width) {
        vertical = feature;
      } else if (bounds.width > 1 && !_isFlatCrease(feature)) {
        horizontal = feature;
      }
    }

    Rect usable = Rect.fromLTWH(
      media.padding.left,
      media.padding.top,
      math.max(size.width - media.padding.horizontal, 0),
      math.max(size.height - media.padding.vertical, 0),
    );
    double? hingeY;
    if (horizontal != null) {
      final double y = horizontal.bounds.top;
      final Rect top = Rect.fromLTWH(
        usable.left,
        usable.top,
        usable.width,
        math.max(y - usable.top - 8, 0),
      );
      final Rect bottom = Rect.fromLTWH(
        usable.left,
        y + horizontal.bounds.height + 8,
        usable.width,
        math.max(usable.bottom - y - horizontal.bounds.height - 8, 0),
      );
      final bool useBottom = bottom.height >= top.height;
      usable = useBottom ? bottom : top;
      hingeY = y;
    }

    double? hingeX;
    bool singleFoldPane = false;
    if (vertical != null) {
      final double x = vertical.bounds.left;
      final Rect left = Rect.fromLTWH(
        usable.left,
        usable.top,
        math.max(x - usable.left - 8, 0),
        usable.height,
      );
      final Rect right = Rect.fromLTWH(
        x + vertical.bounds.width + 8,
        usable.top,
        math.max(usable.right - x - vertical.bounds.width - 8, 0),
        usable.height,
      );
      final bool bothFit =
          left.width >= SpaceBreakpoints.minPane &&
          right.width >= SpaceBreakpoints.minPane;
      if (bothFit) {
        hingeX = x;
      } else if (!_isFlatCrease(vertical)) {
        usable = left.width >= right.width ? left : right;
        singleFoldPane = true;
      }
    }

    final bool wideEnough = size.width >= SpaceBreakpoints.masterDetail;
    final bool masterDetail = hingeX != null || (wideEnough && !singleFoldPane);
    return SpaceLayout(
      size: size,
      contentRect: usable,
      compact: compact,
      rail: !compact,
      masterDetail: masterDetail,
      verticalHingeX: masterDetail ? hingeX : null,
      verticalHingeWidth: vertical?.bounds.width ?? 0,
      singleFoldPane: singleFoldPane,
      horizontalHingeY: hingeY,
      composeTwoColumn: size.width >= SpaceBreakpoints.composeTwoColumn,
    );
  }
}

/// Constrains Space to the usable band when a display feature leaves only
/// one usable pane. Without an occlusion this is a no-op.
class SpaceOcclusion extends StatelessWidget {
  const SpaceOcclusion({super.key, required this.layout, required this.child});

  final SpaceLayout layout;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final Rect rect = layout.contentRect;
    if (layout.singleFoldPane) {
      return Align(
        alignment: rect.center.dx < layout.size.width / 2
            ? Alignment.centerLeft
            : Alignment.centerRight,
        child: SizedBox(width: rect.width, height: rect.height, child: child),
      );
    }
    final double? horizontal = layout.horizontalHingeY;
    if (horizontal == null) {
      return child;
    }
    return Align(
      alignment: rect.top >= horizontal
          ? Alignment.bottomCenter
          : Alignment.topCenter,
      child: SizedBox(width: rect.width, height: rect.height, child: child),
    );
  }
}
