import 'package:flutter/material.dart';

import '../../app.dart';
import 'app_status.dart';

/// A primary action that keeps its label and disables submission while busy.
class AppPrimaryButton extends StatelessWidget {
  const AppPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.busy = false,
    this.minHeight = 48,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool busy;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: busy ? null : onPressed,
      style: FilledButton.styleFrom(minimumSize: Size.fromHeight(minHeight)),
      child: busy
          ? Semantics(
              liveRegion: true,
              label: '$label，处理中',
              excludeSemantics: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const AppBusyIndicator(color: AppColors.accentDeep),
                  const SizedBox(width: AppSpacing.smPlus),
                  Flexible(child: Text(label)),
                ],
              ),
            )
          : Text(label),
    );
  }
}
