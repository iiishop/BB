import 'package:flutter/material.dart';

import '../../app.dart';

/// A single selection capsule shared by adjacent, equally sized options.
class AppSegmentedPicker<T> extends StatelessWidget {
  const AppSegmentedPicker({
    super.key,
    required this.values,
    required this.selected,
    required this.labelFor,
    required this.onSelected,
    this.keyFor,
  });

  static const indicatorKey = Key('app-segmented-indicator');

  final List<T> values;
  final T selected;
  final String Function(T) labelFor;
  final ValueChanged<T> onSelected;
  final Key Function(T)? keyFor;

  @override
  Widget build(BuildContext context) {
    final int index = values.indexOf(selected);
    final radius = BorderRadius.circular(AppRadius.button);
    return Material(
      color: AppColors.accentSoft,
      borderRadius: radius,
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xs),
        child: Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedAlign(
                  key: ValueKey(AppMotion.isReduced(context)),
                  duration: AppMotion.duration(context, AppMotion.micro),
                  curve: AppMotion.out,
                  alignment: AlignmentDirectional(
                    values.length == 1
                        ? 0
                        : 2 * index / (values.length - 1) - 1,
                    0,
                  ),
                  child: FractionallySizedBox(
                    widthFactor: 1 / values.length,
                    heightFactor: 1,
                    child: DecoratedBox(
                      key: indicatorKey,
                      decoration: BoxDecoration(
                        color: AppColors.surface,
                        borderRadius: radius,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Row(
              children: [
                for (final value in values)
                  Expanded(
                    child: Semantics(
                      selected: value == selected,
                      inMutuallyExclusiveGroup: true,
                      child: TextButton(
                        key: keyFor?.call(value),
                        onPressed: () => onSelected(value),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 48),
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                            vertical: AppSpacing.xs,
                          ),
                          foregroundColor: value == selected
                              ? AppColors.accentDeep
                              : AppColors.inkMutedOnTint,
                        ),
                        child: Text(
                          labelFor(value),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
