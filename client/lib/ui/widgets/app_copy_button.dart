import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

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
  Timer? _reset;
  bool _copied = false;
  int _request = 0;

  @override
  void didUpdateWidget(AppCopyButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _reset?.cancel();
      _request++;
      _copied = false;
    }
  }

  void _expire() {
    _reset?.cancel();
    _reset = Timer(const Duration(milliseconds: 1500), () {
      setState(() => _copied = false);
    });
  }

  Future<void> _copy() async {
    final int request = ++_request;
    if (_copied) _expire();
    try {
      await Clipboard.setData(ClipboardData(text: widget.text));
    } on PlatformException {
      return;
    }
    if (!mounted || request != _request) return;
    if (!_copied) setState(() => _copied = true);
    _expire();
    widget.onCopied?.call();
  }

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool reduced = AppMotion.isReduced(context);
    final copy = Icon(Icons.copy_rounded, size: widget.iconSize);
    final check = Icon(Icons.check_rounded, size: widget.iconSize);
    final Widget icon = ExcludeSemantics(
      child: reduced
          ? (_copied ? check : copy)
          : TweenAnimationBuilder<double>(
              tween: Tween<double>(end: _copied ? 1 : 0),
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
    final content =
        widget.builder?.call(context, _copy, icon) ??
        IconButton(onPressed: _copy, icon: icon, style: widget.style);
    return Semantics(
      liveRegion: _copied,
      label: _copied ? widget.copiedTooltip : widget.tooltip,
      child: Tooltip(
        message: _copied ? widget.copiedTooltip : widget.tooltip,
        excludeFromSemantics: true,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: content,
      ),
    );
  }
}
