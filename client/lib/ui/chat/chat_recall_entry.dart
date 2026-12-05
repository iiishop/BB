import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/widget_previews.dart';

import '../../app.dart';

@Preview(name: '撤回提示', group: 'BB Wave 1', size: Size(390, 80))
Widget chatRecallEntryPreview() =>
    const Material(child: ChatRecallEntry(label: '你撤回了一条消息'));

class ChatRecallEntry extends StatefulWidget {
  const ChatRecallEntry({
    super.key,
    required this.label,
    this.deadline,
    this.onReedit,
  });

  final String label;
  final DateTime? deadline;
  final VoidCallback? onReedit;

  @override
  State<ChatRecallEntry> createState() => _ChatRecallEntryState();
}

class _ChatRecallEntryState extends State<ChatRecallEntry> {
  Timer? _tick;

  int get _seconds {
    final remaining =
        widget.deadline?.difference(DateTime.now()).inMilliseconds ?? 0;
    return ((remaining + 999) ~/ 1000).clamp(0, 60);
  }

  void _start() {
    _tick?.cancel();
    if (_seconds == 0 || widget.onReedit == null) return;
    _tick = Timer.periodic(const Duration(milliseconds: 250), (timer) {
      if (_seconds == 0) timer.cancel();
      setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(covariant ChatRecallEntry oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.deadline != oldWidget.deadline) _start();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelMedium
        ?.copyWith(color: AppColors.chatTime);
    final seconds = _seconds;
    final editable = seconds > 0 && widget.onReedit != null;
    return Center(
      child: Stack(
        alignment: Alignment.center,
        children: [
          const Positioned.fill(
            top: 8,
            bottom: 8,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: AppColors.surface,
                border: Border.fromBorderSide(
                  BorderSide(color: AppColors.border),
                ),
                borderRadius: BorderRadius.all(Radius.circular(20)),
              ),
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.smPlus,
                  ),
                  child: Text(
                    widget.label,
                    textAlign: TextAlign.center,
                    style: style,
                  ),
                ),
              ),
              TweenAnimationBuilder<double>(
                duration: AppMotion.duration(context, AppMotion.state),
                curve: AppMotion.standard,
                tween: Tween<double>(
                  begin: editable ? 1 : 0,
                  end: editable ? 1 : 0,
                ),
                builder: (context, value, child) => ClipRect(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    widthFactor: value,
                    child: Opacity(opacity: value, child: child),
                  ),
                ),
                child: ExcludeSemantics(
                  excluding: !editable,
                  child: TextButton(
                    onPressed: editable ? widget.onReedit : null,
                    style: TextButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      padding: const EdgeInsets.only(right: AppSpacing.smPlus),
                    ),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '·　重新编辑 ',
                            style: style?.copyWith(
                              color: AppColors.accentDeep,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          TextSpan(
                            text: '${seconds.toString().padLeft(2, '0')}s',
                            style: style?.copyWith(
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                      style: style,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
