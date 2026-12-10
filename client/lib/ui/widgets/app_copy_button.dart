import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Clipboard confirmation owned by the surface that survives menu closure.
class AppCopyFeedback extends ValueNotifier<bool> {
  AppCopyFeedback() : super(false);

  Timer? _reset;
  int _request = 0;

  Future<bool> copy(String text) async {
    final request = ++_request;
    _reset?.cancel();
    final deadline = _reset = Timer(
      const Duration(milliseconds: 1500),
      () => value = false,
    );
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } on PlatformException {
      return false;
    }
    if (request != _request) return false;
    if (deadline.isActive) value = true;
    return true;
  }

  void reset() {
    _request++;
    _reset?.cancel();
    value = false;
  }

  @override
  void dispose() {
    _request++;
    _reset?.cancel();
    super.dispose();
  }
}

/// The same reversible icon transition for standalone and menu copy actions.
class AppCopyIcon extends StatelessWidget {
  const AppCopyIcon({super.key, required this.copied, this.size = 18});

  final bool copied;
  final double size;

  @override
  Widget build(BuildContext context) {
    final copy = Icon(Icons.copy_rounded, size: size);
    final check = Icon(Icons.check_rounded, size: size);
    return ExcludeSemantics(
      child: AppMotion.isReduced(context)
          ? (copied ? check : copy)
          : TweenAnimationBuilder<double>(
              tween: Tween<double>(end: copied ? 1 : 0),
              duration: AppMotion.micro,
              curve: AppMotion.standard,
              builder: (context, value, _) => Stack(
                alignment: Alignment.center,
                children: [
                  if (value < 1) Opacity(opacity: 1 - value, child: copy),
                  if (value > 0) Opacity(opacity: value, child: check),
                ],
              ),
            ),
    );
  }
}

/// A clipboard action with immediate, reversible confirmation.
class AppCopyButton extends StatefulWidget {
  const AppCopyButton({
    super.key,
    required this.text,
    required this.tooltip,
    this.copiedTooltip = '已复制',
    this.onCopied,
    this.builder,
    this.iconSize = 18,
    this.style,
  });

  final String text;
  final String tooltip;
  final String copiedTooltip;
  final VoidCallback? onCopied;
  final Widget Function(BuildContext context, VoidCallback copy, Widget icon)?
  builder;
  final double iconSize;
  final ButtonStyle? style;

  @override
  State<AppCopyButton> createState() => _AppCopyButtonState();
}

class _AppCopyButtonState extends State<AppCopyButton> {
  final _feedback = AppCopyFeedback();

  @override
  void didUpdateWidget(AppCopyButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _feedback.reset();
  }

  Future<void> _copy() async {
    if (await _feedback.copy(widget.text) && mounted) widget.onCopied?.call();
  }

  @override
  void dispose() {
    _feedback.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: _feedback,
    builder: (context, copied, _) {
      final icon = AppCopyIcon(copied: copied, size: widget.iconSize);
      final content =
          widget.builder?.call(context, _copy, icon) ??
          IconButton(onPressed: _copy, icon: icon, style: widget.style);
      final tooltip = copied ? widget.copiedTooltip : widget.tooltip;
      return Semantics(
        liveRegion: copied,
        label: tooltip,
        child: Tooltip(
          message: tooltip,
          excludeFromSemantics: true,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          child: content,
        ),
      );
    },
  );
}
