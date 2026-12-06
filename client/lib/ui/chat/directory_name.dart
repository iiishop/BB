import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/conversation_models.dart';
import '../../models/federation_refs.dart';
import '../../services/chat_service.dart';

/// Displays a source only when exact-number resolution found a collision.
class DirectoryName extends StatefulWidget {
  const DirectoryName({
    super.key,
    required this.name,
    required this.number,
    required this.style,
    this.chat,
    this.reference,
    this.senderId,
    this.intrinsic = false,
    this.maxLines = 1,
    this.maxPillWidth = 110,
    this.nameKey,
    this.layout,
    this.textContent,
  });

  final String name;
  final String number;
  final TextStyle? style;
  final ChatService? chat;
  final FederationRef? reference;
  final String? senderId;
  final bool intrinsic;
  final int? maxLines;
  final double maxPillWidth;
  final Key? nameKey;
  final Widget Function(Widget title, bool hasCollision)? layout;
  final Widget? textContent;

  @override
  State<DirectoryName> createState() => _DirectoryNameState();
}

class _DirectoryNameState extends State<DirectoryName> {
  Future<DirectoryResolution>? _resolution;

  void _load() {
    final reference = widget.reference;
    _resolution = reference == null && widget.senderId == null
        ? null
        : widget.chat?.directorySources(
            widget.number,
            reference?.type ?? ConversationType.direct,
          );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(DirectoryName oldWidget) {
    super.didUpdateWidget(oldWidget);
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final title =
        widget.textContent ??
        Text(
          widget.name,
          key: widget.nameKey,
          maxLines: widget.maxLines,
          overflow: widget.maxLines == null ? null : TextOverflow.ellipsis,
          style: widget.style,
        );
    Widget place(Widget title, bool hasCollision) =>
        widget.layout?.call(title, hasCollision) ?? title;
    if (_resolution == null) return place(title, false);
    return FutureBuilder<DirectoryResolution>(
      key: ValueKey((
        widget.chat,
        widget.reference,
        widget.senderId,
        widget.number,
      )),
      future: _resolution,
      builder: (context, snapshot) {
        final senderId = widget.senderId;
        final source = senderId == null
            ? snapshot.data?.labels[widget.reference]
            : snapshot.data?.sourceForSender(senderId);
        if (source == null) return place(title, false);
        Widget sourcePill(double maxWidth) => Tooltip(
          message: source,
          child: Container(
            constraints: BoxConstraints(maxWidth: maxWidth),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.micro,
            ),
            decoration: BoxDecoration(
              color: AppColors.accentSoft,
              borderRadius: BorderRadius.circular(AppRadius.micro),
            ),
            child: Text(
              source,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: AppColors.inkMutedOnTint),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
        // Quote rows are measured by the bubble's intrinsic layout.
        if (widget.intrinsic) {
          return place(
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: title),
                const SizedBox(width: AppSpacing.xs),
                Flexible(child: sourcePill(widget.maxPillWidth)),
              ],
            ),
            true,
          );
        }
        return place(
          LayoutBuilder(
            builder: (context, constraints) {
              final scaler = MediaQuery.textScalerOf(context);
              final nameReserve =
                  scaler.scale(widget.style?.fontSize ?? AppFontSize.body) *
                  4.2;
              final available =
                  constraints.maxWidth - nameReserve - AppSpacing.xs;
              final stack =
                  widget.layout == null &&
                  available < scaler.scale(AppFontSize.badge) * 2;
              final pill = sourcePill(
                math.min(
                  widget.maxPillWidth,
                  stack ? constraints.maxWidth : math.max(0, available),
                ),
              );
              if (stack) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [title, pill],
                );
              }
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (constraints.hasBoundedWidth)
                    Flexible(child: title)
                  else
                    title,
                  const SizedBox(width: AppSpacing.xs),
                  pill,
                ],
              );
            },
          ),
          true,
        );
      },
    );
  }
}
