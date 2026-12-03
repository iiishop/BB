import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app.dart';
import 'app_status.dart';

/// Circular avatar that renders the exact bytes the client fetched.
///
/// The server owns avatar data; this widget never invents a fallback image and
/// shows an explicit placeholder while loading, on error, or before the first
/// fetch, so a missing avatar is visible rather than silently wrong.
class ProfileAvatar extends StatelessWidget {
  const ProfileAvatar({
    super.key,
    required this.bytes,
    this.size = 56,
    this.showBorder = true,
    this.loading = false,
    this.onTap,
    this.semanticLabel,
  });

  final Uint8List? bytes;
  final double size;
  final bool showBorder;
  final bool loading;
  final VoidCallback? onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final Widget image = AvatarFace(bytes: bytes, size: size);

    final Widget bordered = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.surface,
        border: showBorder
            ? Border.all(color: AppColors.surface, width: 3)
            : null,
        boxShadow: showBorder
            ? <BoxShadow>[
                BoxShadow(
                  color: AppColors.ink.withAlpha(26),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ]
            : null,
      ),
      child: image,
    );

    final Widget content = Stack(
      alignment: Alignment.center,
      children: <Widget>[
        bordered,
        if (loading)
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppColors.ink.withAlpha(102),
            ),
            child: Center(
              child: Semantics(
                label: '正在载入头像',
                child: const AppBusyIndicator(color: AppColors.onAccent),
              ),
            ),
          ),
      ],
    );

    if (onTap == null) {
      return semanticLabel == null
          ? content
          : Semantics(label: semanticLabel, child: content);
    }
    return Semantics(
      button: true,
      label: semanticLabel ?? '打开个人资料',
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: content,
      ),
    );
  }
}

/// Shared clipping, rendering and fallback for directory, chat and Space.
class AvatarFace extends StatelessWidget {
  const AvatarFace({
    super.key,
    required this.bytes,
    required this.size,
    this.initials,
    this.outlined = false,
  });

  final Uint8List? bytes;
  final double size;
  final String? initials;
  final bool outlined;

  Widget _placeholder(BuildContext context) => ColoredBox(
    color: AppColors.accentSoft,
    child: initials == null
        ? Icon(
            Icons.person_outline_rounded,
            size: size * 0.46,
            color: AppColors.accentDeep,
          )
        : Center(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.xs),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  initials!,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: AppColors.accentDeep,
                    fontSize: size * 0.36,
                  ),
                ),
              ),
            ),
          ),
  );

  @override
  Widget build(BuildContext context) {
    final Uint8List? data = bytes;
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: outlined ? Border.all(color: AppColors.border) : null,
      ),
      child: data == null || data.isEmpty
          ? _placeholder(context)
          : SizedBox.expand(
              child: Image.memory(
                data,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                errorBuilder: (context, error, stack) => initials != null
                    ? _placeholder(context)
                    : ColoredBox(
                        color: AppColors.dangerSurface,
                        child: Icon(
                          Icons.broken_image_outlined,
                          size: size * 0.4,
                          color: AppColors.danger,
                        ),
                      ),
              ),
            ),
    );
  }
}
