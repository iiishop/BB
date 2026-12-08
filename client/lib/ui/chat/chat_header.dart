import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/chat_models.dart';
import '../../models/group_models.dart';
import '../../services/chat_service.dart';
import '../widgets/profile_avatar.dart';
import 'directory_name.dart';

/// Shared conversation header used by both pushed mobile routes and the
/// embedded desktop/foldable split pane.
class ChatHeader extends StatelessWidget implements PreferredSizeWidget {
  const ChatHeader({
    super.key,
    required this.displayName,
    required this.isGroup,
    required this.avatarBytes,
    required this.avatarLoading,
    required this.avatarSemanticLabel,
    required this.onAvatarTap,
    required this.onRefresh,
    this.onAnnouncements,
    this.showVoiceActions = false,
    this.onVoiceCall,
    this.groupNumber,
    this.groupCounts,
    this.groupCountsLoading = false,
    this.peerPresence,
    this.embedded = false,
    this.toolbarHeight = headerHeight,
    this.leading,
    this.chat,
    this.sourceRef,
    this.peerNumber,
  });

  static const double headerHeight = 72;
  static const double headerAvatarSize = 48;

  static const Key headerNameKey = Key('chat-header-name');
  static const Key headerStatusKey = Key('chat-header-status');
  static const Key headerProfileKey = Key('chat-header-profile');
  static const Key headerGroupCountKey = Key('chat-header-group-count');
  static const Key refreshKey = Key('chat-refresh');

  final String displayName;
  final bool isGroup;
  final Uint8List? avatarBytes;
  final bool avatarLoading;
  final String avatarSemanticLabel;
  final VoidCallback onAvatarTap;
  final VoidCallback? onRefresh;
  final VoidCallback? onAnnouncements;
  final bool showVoiceActions;
  final VoidCallback? onVoiceCall;
  final String? groupNumber;
  final GroupMemberCounts? groupCounts;
  final bool groupCountsLoading;
  final Presence? peerPresence;
  final bool embedded;
  final double toolbarHeight;
  final Widget? leading;
  final ChatService? chat;
  final FederationRef? sourceRef;
  final String? peerNumber;

  @override
  Size get preferredSize => Size.fromHeight(toolbarHeight);

  static double heightFor(BuildContext context) {
    final TextScaler scale = MediaQuery.textScalerOf(context);
    final TextTheme text = Theme.of(context).textTheme;
    final TextStyle title = text.headlineSmall!;
    final TextStyle meta = text.labelMedium!;
    return math.max(
      headerHeight,
      scale.scale(title.fontSize!) * (title.height ?? 1.35) +
          scale.scale(meta.fontSize!) * (meta.height ?? 1.4) +
          AppSpacing.micro +
          AppSpacing.md,
    );
  }

  double get _titleInset {
    if (leading != null) {
      return AppSpacing.sm;
    }
    return embedded ? AppSpacing.md : AppSpacing.sm;
  }

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return AppBar(
      toolbarHeight: toolbarHeight,
      backgroundColor: AppColors.surface,
      surfaceTintColor: AppColors.surface,
      elevation: 0,
      scrolledUnderElevation: 1,
      shape: isGroup
          ? const Border(bottom: BorderSide(color: AppColors.border))
          : null,
      automaticallyImplyLeading: !embedded && leading == null,
      leading: leading,
      leadingWidth: leading != null ? 56 : (embedded ? null : 48),
      titleSpacing: _titleInset,
      title: Row(
        children: <Widget>[
          ProfileAvatar(
            key: headerProfileKey,
            bytes: avatarBytes,
            size: headerAvatarSize,
            showBorder: true,
            loading: avatarLoading,
            semanticLabel: avatarSemanticLabel,
            onTap: onAvatarTap,
          ),
          const SizedBox(width: AppSpacing.smPlus),
          Expanded(
            child: DirectoryName(
              name: displayName,
              number: groupNumber ?? peerNumber ?? '',
              reference: sourceRef,
              chat: chat,
              maxPillWidth: 88,
              nameKey: headerNameKey,
              style: text.headlineSmall,
              layout: (title, collision) => Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      Flexible(child: title),
                      if (isGroup && !collision) ...<Widget>[
                        const SizedBox(width: AppSpacing.sm),
                        Flexible(
                          child: GroupCountBadge(
                            key: headerGroupCountKey,
                            counts: groupCounts,
                            loading: groupCountsLoading,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: AppSpacing.micro),
                  if (isGroup)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            '群号 ${groupNumber ?? ''}',
                            key: headerStatusKey,
                            style: text.labelMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (collision) ...[
                          const SizedBox(width: AppSpacing.sm),
                          Flexible(
                            child: GroupCountBadge(
                              key: headerGroupCountKey,
                              counts: groupCounts,
                              loading: groupCountsLoading,
                            ),
                          ),
                        ],
                      ],
                    )
                  else
                    Text(
                      [
                        if (collision && peerNumber != null) 'BB 号 $peerNumber',
                        switch (peerPresence) {
                          Presence.online => '在线',
                          Presence.offline => '离线',
                          _ => '待确认',
                        },
                      ].join(' · '),
                      key: headerStatusKey,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.labelMedium?.copyWith(
                        color: peerPresence == Presence.online
                            ? AppColors.accent
                            : AppColors.inkMuted,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
      actions: <Widget>[
        if (onAnnouncements != null)
          IconButton(
            tooltip: '群公告',
            onPressed: onAnnouncements,
            icon: const Icon(Icons.campaign_outlined),
          ),
        _HeaderRefreshButton(
          buttonKey: refreshKey,
          loading: isGroup && groupCountsLoading,
          onPressed: onRefresh,
        ),
        if (showVoiceActions) ...[
          Tooltip(
            message: '视频通话 · 待上线',
            child: ExcludeSemantics(
              child: IconButton(
                onPressed: null,
                icon: const Icon(Icons.videocam_outlined),
              ),
            ),
          ),
          IconButton.filledTonal(
            tooltip: '语音通话',
            onPressed: onVoiceCall,
            icon: const Icon(Icons.call_outlined),
          ),
          const SizedBox(width: 6),
        ],
      ],
    );
  }
}

/// Non-interactive group online/total badge (DEA-512 selected variant A).
class GroupCountBadge extends StatelessWidget {
  const GroupCountBadge({
    super.key,
    required this.counts,
    this.loading = false,
  });

  final GroupMemberCounts? counts;
  final bool loading;

  String _semanticLabel(GroupMemberCounts? counts) {
    if (counts == null) {
      return '在线人数暂时未知';
    }
    if (counts.online == 0) {
      return '当前无人在线，共 ${counts.total} 人';
    }
    return '在线 ${counts.online} 人，共 ${counts.total} 人';
  }

  @override
  Widget build(BuildContext context) {
    final GroupMemberCounts? counts = this.counts;
    final bool isUnknown = counts == null;
    final bool isZero = counts != null && counts.online == 0;
    final Color foreground = isUnknown || isZero
        ? AppColors.inkMutedOnTint
        : AppColors.accentDeep;
    final Color background = isUnknown
        ? Colors.transparent
        : (isZero ? AppColors.paper : AppColors.accentSoft);
    final String onlineText = isUnknown ? '—' : '${counts.online}';
    final String totalText = isUnknown ? '—' : '${counts.total}';

    final Widget content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 20),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: Text.rich(
            TextSpan(
              style: TextStyle(
                fontSize: AppFontSize.meta,
                fontWeight: FontWeight.w600,
                height: 1.0,
                letterSpacing: 0.2,
                color: foreground,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
              children: <InlineSpan>[
                TextSpan(text: onlineText),
                TextSpan(
                  text: '/',
                  style: TextStyle(
                    fontWeight: FontWeight.w500,
                    color: foreground,
                  ),
                ),
                TextSpan(text: totalText),
              ],
            ),
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );

    final Widget framed = isUnknown
        ? CustomPaint(
            painter: const _DashedRRectPainter(
              color: AppColors.controlOutline,
              radius: 7,
              strokeWidth: 1,
              dashWidth: 3.5,
              dashGap: 2.5,
            ),
          )
        : DecoratedBox(
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(7),
            ),
          );

    return Semantics(
      container: true,
      label: _semanticLabel(counts),
      value: loading ? '正在刷新' : null,
      excludeSemantics: true,
      child: Stack(
        children: [
          Positioned.fill(
            child: AnimatedOpacity(
              opacity: loading ? 0.45 : 1,
              duration: AppMotion.duration(context, AppMotion.frequentState),
              child: framed,
            ),
          ),
          content,
        ],
      ),
    );
  }
}

class _HeaderRefreshButton extends StatefulWidget {
  const _HeaderRefreshButton({
    required this.buttonKey,
    required this.loading,
    required this.onPressed,
  });

  final Key buttonKey;
  final bool loading;
  final VoidCallback? onPressed;

  @override
  State<_HeaderRefreshButton> createState() => _HeaderRefreshButtonState();
}

class _HeaderRefreshButtonState extends State<_HeaderRefreshButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spinController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _HeaderRefreshButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading != widget.loading) {
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    final bool animate =
        !AppMotion.isReduced(context) &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    if (widget.loading && animate) {
      if (!_spinController.isAnimating) {
        _spinController.repeat();
      }
    } else {
      _spinController
        ..stop()
        ..reset();
    }
  }

  @override
  void dispose() {
    _spinController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget icon = const Icon(Icons.refresh_rounded);
    if (widget.loading && AppMotion.isReduced(context)) {
      icon = const Opacity(
        opacity: 0.5,
        child: Icon(Icons.pending_outlined, color: AppColors.ink),
      );
    } else if (widget.loading) {
      icon = RotationTransition(turns: _spinController, child: icon);
    }
    return IconButton(
      key: widget.buttonKey,
      tooltip: widget.loading ? '正在刷新消息' : '刷新消息',
      onPressed: widget.onPressed,
      icon: icon,
    );
  }
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({
    required this.color,
    required this.radius,
    required this.strokeWidth,
    required this.dashWidth,
    required this.dashGap,
  });

  final Color color;
  final double radius;
  final double strokeWidth;
  final double dashWidth;
  final double dashGap;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = (Offset.zero & size).deflate(strokeWidth / 2);
    if (rect.width <= 0 || rect.height <= 0) {
      return;
    }
    final RRect rrect = RRect.fromRectAndRadius(
      rect,
      Radius.circular(math.max(0, radius - strokeWidth / 2)),
    );
    final Path outline = Path()..addRRect(rrect);
    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    for (final ui.PathMetric metric in outline.computeMetrics()) {
      double distance = 0;
      while (distance < metric.length) {
        final double next = math.min(distance + dashWidth, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance += dashWidth + dashGap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRRectPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.radius != radius ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.dashWidth != dashWidth ||
        oldDelegate.dashGap != dashGap;
  }
}
