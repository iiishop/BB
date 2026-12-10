import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../../../app.dart';
import '../../../models/profile_models.dart';
import '../../../models/space_models.dart';
import '../../profile/profile_artwork.dart';
import '../space_gateway.dart';
import '../space_widgets.dart';

/// The cover spans the page. The identity stays aligned to the timeline column.
class SpaceProfileHeader extends StatelessWidget {
  const SpaceProfileHeader({
    super.key,
    required this.cover,
    required this.expandedCoverHeight,
    required this.timelineWidth,
    required this.timelineInset,
    required this.collapsed,
    required this.author,
    required this.signature,
    required this.back,
    required this.identityKey,
    this.follow,
    this.gateway,
  });

  final Future<CoverImage>? cover;
  final double expandedCoverHeight;
  final double timelineWidth;
  final double timelineInset;
  final bool collapsed;
  final SpaceAuthor author;
  final String signature;
  final Widget back;
  final Key identityKey;
  final Widget? follow;
  final SpaceGateway? gateway;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool wide = expandedCoverHeight > 164;
    final bool narrow = timelineWidth <= 344;
    final double textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final bool followBelow = narrow || timelineWidth < 300 * textScale;
    final double height = MediaQuery.sizeOf(context).height;
    final double coverBudget = height * 0.32 / math.max(textScale, 1);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: collapsed ? 1 : 0),
      key: ValueKey<bool>(AppMotion.isReduced(context)),
      duration: AppMotion.duration(context, AppMotion.local),
      curve: AppMotion.standard,
      builder: (BuildContext context, double progress, Widget? _) {
        final double coverHeight = lerpDouble(
          math.max(54, math.min(expandedCoverHeight, coverBudget)),
          54,
          progress,
        )!;
        final double fullAvatar = wide ? 92 : (narrow ? 60 : 76);
        final double avatar = lerpDouble(fullAvatar, 40, progress)!;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Stack(
              alignment: Alignment.topCenter,
              children: <Widget>[
                FutureBuilder<CoverImage>(
                  future: cover,
                  builder:
                      (BuildContext context, AsyncSnapshot<CoverImage> snap) =>
                          ProfileSeaCover(
                            height: coverHeight,
                            imageBytes: snap.data?.bytes,
                            imageMimeType: snap.data?.mimeType,
                            bottomScrimMaxAlpha: 0,
                          ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: lerpDouble(wide ? 54 : 46, 18, progress),
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            AppColors.paper.withValues(alpha: 0),
                            AppColors.paper.withValues(alpha: 0.6),
                            AppColors.paper,
                          ],
                          stops: <double>[0, 0.7, 1],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: lerpDouble(8, 3, progress),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1200),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 10),
                          child: back,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: EdgeInsets.only(left: timelineInset),
                child: SizedBox(
                  width: timelineWidth,
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      0,
                      AppSpacing.md,
                      lerpDouble(wide ? 18 : 16, 6, progress)!,
                    ),
                    child: _identity(
                      context,
                      avatar: avatar,
                      overlap: fullAvatar / 2 * (1 - progress),
                      nameSize: lerpDouble(
                        (wide ? text.titleLarge : text.headlineSmall)?.fontSize,
                        text.titleMedium?.fontSize,
                        progress,
                      ),
                      wide: wide,
                      details: !collapsed,
                      followBelow: followBelow,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _identity(
    BuildContext context, {
    required double avatar,
    required double overlap,
    required double? nameSize,
    required bool wide,
    required bool details,
    required bool followBelow,
  }) {
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: details
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.center,
          children: <Widget>[
            SizedBox(
              width: avatar,
              height: avatar - overlap,
              child: OverflowBox(
                alignment: Alignment.bottomCenter,
                minHeight: avatar,
                maxHeight: avatar,
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.fromBorderSide(
                      BorderSide(color: AppColors.paper, width: 2),
                    ),
                  ),
                  child: SpaceAvatar(author: author, size: avatar),
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.smPlus),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(top: details ? AppSpacing.sm : 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SpaceAuthorName(
                      author: author,
                      gateway: gateway,
                      nameKey: identityKey,
                      style: text.titleMedium?.copyWith(
                        fontSize: nameSize,
                        height: 1.25,
                      ),
                      maxLines: details ? 2 : 1,
                    ),
                    if (details) ...<Widget>[
                      const SizedBox(height: AppSpacing.micro),
                      Text(
                        author.account,
                        style: text.labelMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (signature.isNotEmpty)
                        Text(
                          signature,
                          style: text.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ],
                ),
              ),
            ),
            if (follow case final Widget button when !followBelow) ...<Widget>[
              const SizedBox(width: AppSpacing.sm),
              Padding(
                padding: EdgeInsets.only(
                  top: wide && details ? AppSpacing.sm : 0,
                ),
                child: button,
              ),
            ],
          ],
        ),
        if (follow case final Widget button when followBelow)
          Align(alignment: Alignment.centerRight, child: button),
      ],
    );
  }
}
