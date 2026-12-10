import 'package:flutter/material.dart';

import '../../app.dart';

/// Adjacent options with one sliding selection indicator.
class AppSegmentedPicker<T> extends StatelessWidget {
  const AppSegmentedPicker({
    super.key,
    required this.values,
    required this.selected,
    required this.labelFor,
    required this.onSelected,
    this.keyFor,
    this.underlined = false,
  });

  static const indicatorKey = Key('app-segmented-indicator');

  final List<T> values;
  final T selected;
  final String Function(T) labelFor;
  final ValueChanged<T> onSelected;
  final Key Function(T)? keyFor;
  final bool underlined;

  @override
  Widget build(BuildContext context) {
    final int index = values.indexOf(selected);
    final radius = BorderRadius.circular(AppRadius.button);
    return Stack(
      children: [
        // Leave a 36 dp visual band inside the 48 dp minimum hit area.
        // The band grows with the buttons when the labels need more height.
        Positioned.fill(
          top: 6,
          bottom: 6,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: underlined ? Colors.transparent : AppColors.accentSoft,
                borderRadius: radius,
              ),
              child: AnimatedAlign(
                key: ValueKey(AppMotion.isReduced(context)),
                duration: AppMotion.duration(context, AppMotion.micro),
                curve: AppMotion.out,
                alignment: AlignmentDirectional(
                  values.length == 1 ? 0 : 2 * index / (values.length - 1) - 1,
                  0,
                ),
                child: FractionallySizedBox(
                  widthFactor: 1 / values.length,
                  heightFactor: 1,
                  child: underlined
                      ? const Align(
                          alignment: Alignment.bottomCenter,
                          child: SizedBox(
                            width: AppSpacing.lg,
                            height: AppSpacing.micro,
                            child: ColoredBox(
                              key: indicatorKey,
                              color: AppColors.accent,
                            ),
                          ),
                        )
                      : Padding(
                          padding: const EdgeInsets.all(AppSpacing.xs),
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
          ),
        ),
        Material(
          type: MaterialType.transparency,
          child: Row(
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
                        minimumSize: const Size(0, AppSpacing.xl),
                        tapTargetSize: MaterialTapTargetSize.padded,
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.sm,
                          vertical: AppSpacing.sm + AppSpacing.micro,
                        ),
                        foregroundColor: value == selected
                            ? AppColors.accentDeep
                            : underlined
                            ? AppColors.inkMuted
                            : AppColors.inkMutedOnTint,
                      ),
                      child: Text(labelFor(value), textAlign: TextAlign.center),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
