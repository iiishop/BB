import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Keyboard access to the same actions available through a context gesture.
bool isAnchoredMenuKey(KeyEvent event) =>
    event is KeyDownEvent &&
    (event.logicalKey == LogicalKeyboardKey.contextMenu ||
        event.logicalKey == LogicalKeyboardKey.f10 &&
            HardwareKeyboard.instance.isShiftPressed);

class AnchoredMenuAction extends StatelessWidget {
  const AnchoredMenuAction({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.leading,
    this.danger = false,
  }) : assert(icon == null || leading == null);

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final Widget? leading;
  final bool danger;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        alignment: AlignmentDirectional.centerStart,
        visualDensity: VisualDensity.standard,
        minimumSize: const Size(0, AppSpacing.xxl),
        foregroundColor: danger ? AppColors.danger : AppColors.ink,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.compact),
        ),
      ),
      child: Row(
        children: [
          if (leading != null || icon != null) ...[
            leading ?? Icon(icon, size: 18),
            const SizedBox(width: AppSpacing.sm),
          ],
          Expanded(child: Text(label)),
        ],
      ),
    ),
  );
}

class AnchoredMenuConfirmation extends StatelessWidget {
  const AnchoredMenuConfirmation({
    super.key,
    required this.title,
    required this.confirmLabel,
    required this.onBack,
    required this.onConfirm,
    this.message,
    this.danger = false,
  });

  final String title;
  final String confirmLabel;
  final String? message;
  final VoidCallback onBack;
  final VoidCallback? onConfirm;
  final bool danger;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(AppSpacing.smPlus),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: Theme.of(context).textTheme.titleSmall
              ?.copyWith(color: danger ? AppColors.danger : null),
        ),
        if (message != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(message!),
        ],
        const SizedBox(height: AppSpacing.sm),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: onBack,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xs,
                  ),
                ),
                child: const Text('取消'),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: FilledButton(
                onPressed: onConfirm,
                style: FilledButton.styleFrom(
                  backgroundColor: danger ? AppColors.danger : null,
                  foregroundColor: danger ? AppColors.onAccent : null,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xs,
                  ),
                ),
                child: Text(confirmLabel, textAlign: TextAlign.center),
              ),
            ),
          ],
        ),
      ],
    ),
  );
}
