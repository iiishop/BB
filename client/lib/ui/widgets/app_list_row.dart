import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Keeps the leading and trailing slots fixed while the text takes the rest.
class AppListRow extends StatefulWidget {
  const AppListRow({
    super.key,
    this.leading,
    required this.main,
    this.trailing,
    this.gap = AppSpacing.md,
    this.padding = EdgeInsets.zero,
    this.onTap,
    this.onDoubleTap,
    this.semanticTap,
    this.onKeyboardActivate,
  });

  final Widget? leading;
  final Widget main;
  final Widget? trailing;
  final double gap;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final VoidCallback? onDoubleTap;
  final VoidCallback? semanticTap;
  final VoidCallback? onKeyboardActivate;

  @override
  State<AppListRow> createState() => _AppListRowState();
}

class _AppListRowState extends State<AppListRow> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final Widget body = Padding(
      padding: widget.padding,
      child: Row(
        children: [
          if (widget.leading != null) ...[
            widget.leading!,
            SizedBox(width: widget.gap),
          ],
          Expanded(child: widget.main),
        ],
      ),
    );
    Widget target = widget.onTap == null && widget.onDoubleTap == null
        ? body
        : InkWell(
            onTap: widget.onTap,
            onDoubleTap: widget.onDoubleTap,
            overlayColor: AppControlState.overlay(AppColors.ink),
            onFocusChange: (value) => setState(() => _focused = value),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                border: _focused
                    ? Border.all(color: AppColors.accent, width: 2)
                    : null,
              ),
              child: body,
            ),
          );
    if (widget.onKeyboardActivate != null) {
      target = Focus(
        canRequestFocus: false,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.enter ||
                  event.logicalKey == LogicalKeyboardKey.space)) {
            widget.onKeyboardActivate!();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: target,
      );
    }
    if (widget.semanticTap != null) {
      target = Semantics(onTap: widget.semanticTap, child: target);
    }
    if (widget.trailing == null) return target;
    return Row(
      children: [
        Expanded(child: target),
        widget.trailing!,
      ],
    );
  }
}
