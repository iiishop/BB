import 'package:flutter/material.dart';

import '../../app.dart';
import 'app_list_row.dart';

/// Inline feedback. The caller owns whether old content remains visible.
class AppStatusBanner extends StatelessWidget {
  const AppStatusBanner.error({super.key, required this.message, this.action})
    : offline = false;

  const AppStatusBanner.offline({super.key, required this.message, this.action})
    : offline = true;

  final String message;
  final Widget? action;
  final bool offline;

  @override
  Widget build(BuildContext context) {
    final Color ink = offline ? AppColors.warning : AppColors.danger;
    final String announcement = '${offline ? '提示' : '错误'}：$message';
    final Widget banner = DecoratedBox(
      decoration: BoxDecoration(
        color: offline ? AppColors.warningSurface : AppColors.dangerSurface,
        border: Border.all(
          color: offline ? AppColors.warningBorder : AppColors.dangerBorder,
        ),
        borderRadius: BorderRadius.circular(AppRadius.field),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final Widget text = Text(
            message,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: ink),
          );
          final Widget label = action == null
              ? text
              : Semantics(
                  container: true,
                  liveRegion: true,
                  label: announcement,
                  excludeSemantics: true,
                  child: text,
                );
          final bool stack =
              action != null &&
              constraints.maxWidth <
                  300 * (MediaQuery.textScalerOf(context).scale(14) / 14);
          return AppListRow(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.smPlus,
            ),
            gap: AppSpacing.sm,
            leading: Icon(
              offline ? Icons.cloud_off_rounded : Icons.error_outline_rounded,
              size: AppSpacing.lgPlus,
              color: ink,
            ),
            main: stack
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      label,
                      const SizedBox(height: AppSpacing.xs),
                      action!,
                    ],
                  )
                : label,
            trailing: stack ? null : action,
          );
        },
      ),
    );
    return action == null
        ? Semantics(
            container: true,
            liveRegion: true,
            label: announcement,
            excludeSemantics: true,
            child: banner,
          )
        : banner;
  }
}

/// Feedback for an empty or blocked region, with an optional recovery action.
class AppStatusView extends StatelessWidget {
  const AppStatusView({
    super.key,
    required this.message,
    this.action,
    this.loading = false,
  });

  final String message;
  final Widget? action;
  final bool loading;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (loading) ...[
              const AppBusyIndicator(),
              const SizedBox(height: AppSpacing.sm),
            ],
            Semantics(
              liveRegion: true,
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            if (action != null) ...[
              const SizedBox(height: AppSpacing.xs),
              action!,
            ],
          ],
        ),
      ),
    ),
  );
}

/// A static loading glyph under reduced motion. The caller supplies the label.
class AppBusyIndicator extends StatelessWidget {
  const AppBusyIndicator({
    super.key,
    this.color,
    this.size = 20,
    this.strokeWidth,
    this.semanticLabel,
  });

  final Color? color;
  final double? size;
  final double? strokeWidth;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final Widget glyph = SizedBox.square(
      dimension: size,
      child: AppMotion.isReduced(context)
          ? Icon(Icons.hourglass_top_rounded, color: color, size: size)
          : CircularProgressIndicator(
              color: color,
              strokeWidth: strokeWidth ?? (size == null ? null : 2),
            ),
    );
    return Semantics(
      excludeSemantics: true,
      label: semanticLabel,
      liveRegion: semanticLabel != null,
      child: glyph,
    );
  }
}

/// Quiet empty state for a pane or a scrollable section.
class AppEmptyState extends StatelessWidget {
  const AppEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.titleKey,
    this.message,
    this.action,
    this.tone = AppColors.inkMuted,
  });

  final IconData icon;
  final String title;
  final Key? titleKey;
  final String? message;
  final Widget? action;
  final Color tone;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DecoratedBox(
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.accentSoft,
              ),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.smPlus),
                child: Icon(icon, size: 24, color: tone),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              title,
              key: titleKey,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (message != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: AppSpacing.sm),
              action!,
            ],
          ],
        ),
      ),
    ),
  );
}
