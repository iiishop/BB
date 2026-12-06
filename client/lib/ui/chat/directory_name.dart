import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app.dart';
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
    _resolution = reference == null
        ? null
        : widget.chat?.directorySources(widget.number, reference.type);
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
      key: ValueKey((widget.chat, widget.reference, widget.number)),
      future: _resolution,
      builder: (context, snapshot) {
        final source = snapshot.data?.labels[widget.reference];
        if (source == null) return place(title, false);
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
              final pill = Tooltip(
                message: source,
                child: Container(
                  constraints: BoxConstraints(
                    maxWidth: math.min(
                      widget.maxPillWidth,
                      stack ? constraints.maxWidth : math.max(0, available),
                    ),
                  ),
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
