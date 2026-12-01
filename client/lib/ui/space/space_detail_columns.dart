import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/widget_previews.dart';

import '../../app.dart';
import 'space_layout.dart';

/// Two independent reading panes. A fold sets the boundary in local
/// coordinates, which already exclude the shell rail.
class SpaceDetailColumns extends StatelessWidget {
  const SpaceDetailColumns({
    super.key,
    required this.layout,
    required this.article,
    required this.discussion,
  });

  final SpaceLayout layout;
  final Widget article;
  final Widget discussion;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double? hinge = layout.verticalHingeX;
        if (hinge != null) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SizedBox(width: hinge - layout.contentRect.left, child: article),
              SizedBox(width: layout.verticalHingeWidth),
              Expanded(child: discussion),
            ],
          );
        }
        final double width = math.min(constraints.maxWidth, 1040);
        final double right = (width - 640).clamp(320.0, 400.0);
        return Center(
          child: SizedBox(
            width: width,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(child: article),
                SizedBox(width: right, child: discussion),
              ],
            ),
          ),
        );
      },
    );
  }
}

@Preview(name: '说说详情 · 双列阅读', group: 'BB 空间', size: Size(1100, 440))
Widget spaceDetailColumnsPreview() => Material(
  color: AppColors.surface,
  child: Builder(
    builder: (BuildContext context) => SpaceDetailColumns(
      layout: SpaceLayout.of(context),
      article: const Padding(
        padding: EdgeInsets.all(AppSpacing.xl),
        child: SingleChildScrollView(child: Text('正文与图片')),
      ),
      discussion: const ColoredBox(
        color: AppColors.paper,
        child: Padding(
          padding: EdgeInsets.all(AppSpacing.lg),
          child: SingleChildScrollView(child: Text('评论与回复')),
        ),
      ),
    ),
  ),
);
