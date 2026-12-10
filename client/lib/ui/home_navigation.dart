import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter/services.dart';

import '../app.dart';
import 'display_features.dart';
import 'notifications/pending_notice_count.dart';

/// Optional custom icon builder for a shell navigation destination.
typedef HomeNavIconBuilder = Widget Function(
  BuildContext context,
  Color color,
  bool selected,
  double size,
);

/// Descriptor for a top-level shell navigation destination.
class HomeNavItem {
  const HomeNavItem({
    required this.itemKey,
    required this.label,
    required this.icon,
    required this.selectedIcon,
    this.iconBuilder,
    this.badgeCount = 0,
  });

  final Key itemKey;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final HomeNavIconBuilder? iconBuilder;
  final int badgeCount;

  static const Key chatKey = Key('home-nav-chat');
  static const Key spaceKey = Key('home-nav-space');
  static const Key notificationsKey = Key('home-nav-notifications');

  static List<HomeNavItem> primary([int pendingCount = 0]) => <HomeNavItem>[
    const HomeNavItem(
      itemKey: chatKey,
      label: '聊天',
      icon: Icons.chat_bubble_outline_rounded,
      selectedIcon: Icons.chat_bubble_rounded,
    ),
    const HomeNavItem(
      itemKey: spaceKey,
      label: 'BB空间',
      icon: Icons.public_outlined,
      selectedIcon: Icons.public_rounded,
      iconBuilder: _buildSpaceIcon,
    ),
    HomeNavItem(
      itemKey: notificationsKey,
      label: '通知',
      icon: Icons.notifications_none_rounded,
      selectedIcon: Icons.notifications_rounded,
      badgeCount: pendingCount,
    ),
  ];

  static Widget _buildSpaceIcon(
    BuildContext context,
    Color color,
    bool selected,
    double size,
  ) => HomeSpaceNavIcon(color: color, selected: selected, size: size);

  Widget buildIcon(
    BuildContext context, {
    required Color color,
    required bool selected,
    required double size,
  }) {
    if (iconBuilder != null) {
      return iconBuilder!(context, color, selected, size);
    }
    return Icon(selected ? selectedIcon : icon, size: size, color: color);
  }
}

/// Wireframe/solid globe icon matching DEA-508 v4's Space navigation entry.
class HomeSpaceNavIcon extends StatelessWidget {
  const HomeSpaceNavIcon({
    super.key,
    required this.color,
    required this.selected,
    required this.size,
  });

  final Color color;
  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _HomeSpaceNavIconPainter(color: color, selected: selected),
    );
  }
}

class _HomeSpaceNavIconPainter extends CustomPainter {
  const _HomeSpaceNavIconPainter({required this.color, required this.selected});

  final Color color;
  final bool selected;

  @override
  void paint(Canvas canvas, Size size) {
    final double s = size.width / 24.0;
    final Offset center = Offset(12 * s, 12 * s);
    if (!selected) {
      final Paint stroke = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6 * s
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawCircle(center, 8.5 * s, stroke);
      canvas.drawOval(
        Rect.fromCenter(center: center, width: 7.6 * s, height: 17.0 * s),
        stroke,
      );
      canvas.drawLine(
        Offset(3.8 * s, 12 * s),
        Offset(20.2 * s, 12 * s),
        stroke,
      );
      return;
    }

    canvas.saveLayer(Offset.zero & size, Paint());
    final Paint fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 8.6 * s, fill);
    final Paint cutout = Paint()
      ..blendMode = BlendMode.clear
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4 * s;
    canvas.drawOval(
      Rect.fromCenter(center: center, width: 7.6 * s, height: 17.2 * s),
      cutout,
    );
    canvas.drawLine(Offset(3.6 * s, 12 * s), Offset(20.4 * s, 12 * s), cutout);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_HomeSpaceNavIconPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.selected != selected;
}

List<FocusNode> _buildRovingFocusNodes(
  int count,
  int selectedIndex,
  String debugPrefix,
) => List<FocusNode>.generate(
  count,
  (int index) => FocusNode(
    debugLabel: '$debugPrefix-$index',
    skipTraversal: index != selectedIndex,
  ),
);

void _syncRovingFocusNodes(List<FocusNode> nodes, int selectedIndex) {
  for (int i = 0; i < nodes.length; i++) {
    final bool shouldSkip = i != selectedIndex;
    if (nodes[i].skipTraversal != shouldSkip) {
      nodes[i].skipTraversal = shouldSkip;
    }
  }
}

/// Mobile edge-anchored bottom navigation bar (DEA-508 v4).
///
/// Uses warm paper shelf material, a sliding paper-white thumb card with an
/// ink page-edge mark, subtle hover/press tints, a 3px keyboard focus ring,
/// arrow-key traversal, and bottom system safe-area padding.
class HomeBottomNavBar extends StatefulWidget {
  const HomeBottomNavBar({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<HomeNavItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  static const Key thumbKey = Key('home-bottom-nav-thumb');
  static const Key thumbMarkKey = Key('home-bottom-nav-thumb-mark');
  static const Key pendingBadgeKey = Key('home-nav-pending-badge');

  @override
  State<HomeBottomNavBar> createState() => _HomeBottomNavBarState();
}

class _HomeBottomNavBarState extends State<HomeBottomNavBar> {
  late List<FocusNode> _focusNodes = _buildRovingFocusNodes(
    widget.items.length,
    widget.selectedIndex,
    'home-bottom-nav',
  );

  int? _keyboardTarget;

  void _select(int index, {bool keyboard = false}) {
    _keyboardTarget = keyboard ? index : null;
    widget.onSelected(index);
  }

  @override
  void didUpdateWidget(HomeBottomNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedIndex != _keyboardTarget) _keyboardTarget = null;
    if (oldWidget.items.length != widget.items.length) {
      for (final FocusNode node in _focusNodes) {
        node.dispose();
      }
      _focusNodes = _buildRovingFocusNodes(
        widget.items.length,
        widget.selectedIndex,
        'home-bottom-nav',
      );
    } else {
      _syncRovingFocusNodes(_focusNodes, widget.selectedIndex);
    }
  }

  @override
  void dispose() {
    for (final FocusNode node in _focusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final EdgeInsets safe = MediaQuery.paddingOf(context);
    final bool reduceMotion = AppMotion.isReduced(context);
    final int count = widget.items.length;
    const double gap = 2;

    return DecoratedBox(
      decoration: const BoxDecoration(
        color: AppColors.navShelf,
        border: Border(
          top: BorderSide(color: AppColors.navShelfBorder, width: 1),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          safe.left + 6,
          1,
          safe.right + 6,
          4 + safe.bottom,
        ),
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SizedBox(
              height: 50,
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  final double totalWidth = constraints.maxWidth;
                  final double slotWidth = count > 0
                      ? math.max(0.0, (totalWidth - gap * (count - 1)) / count)
                      : 0.0;
                  final double thumbLeft =
                      widget.selectedIndex * (slotWidth + gap) + 3;
                  final double thumbWidth = math.max(0.0, slotWidth - 6);

                  return Stack(
                    children: <Widget>[
                      if (count > 0)
                        AnimatedPositioned(
                          key: ValueKey(reduceMotion),
                          duration: _keyboardTarget == widget.selectedIndex
                              ? AppMotion.instant
                              : AppMotion.duration(
                                  context,
                                  AppMotion.navigationIndicator,
                                ),
                          curve: AppMotion.navOut,
                          left: thumbLeft,
                          top: 3,
                          width: thumbWidth,
                          height: 44,
                          child: IgnorePointer(
                            child: Container(
                              key: HomeBottomNavBar.thumbKey,
                              decoration: BoxDecoration(
                                color: AppColors.surface,
                                borderRadius: BorderRadius.circular(
                                  AppRadius.brand,
                                ),
                                border: Border.all(
                                  color: AppColors.border,
                                  width: 1,
                                ),
                                boxShadow: <BoxShadow>[
                                  BoxShadow(
                                    color: AppColors.ink.withAlpha(18),
                                    blurRadius: 3,
                                    offset: Offset(0, 1),
                                  ),
                                ],
                              ),
                              alignment: Alignment.topCenter,
                              padding: const EdgeInsets.only(top: 5),
                              child: Container(
                                key: HomeBottomNavBar.thumbMarkKey,
                                width: 24,
                                height: 3,
                                decoration: BoxDecoration(
                                  color: AppColors.ink,
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                          ),
                        ),
                      Row(
                        children: <Widget>[
                          for (int i = 0; i < count; i++) ...<Widget>[
                            if (i > 0) const SizedBox(width: gap),
                            Expanded(
                              child: _NavInteractionTarget(
                                key: widget.items[i].itemKey,
                                index: i,
                                count: count,
                                axis: Axis.horizontal,
                                label: widget.items[i].label,
                                selected: i == widget.selectedIndex,
                                reduceMotion: reduceMotion,
                                focusNode: _focusNodes[i],
                                hoverColor: AppColors.ink.withAlpha(9),
                                pressColor: AppColors.ink.withAlpha(15),
                                pillInset: const EdgeInsets.all(3),
                                onTap: () => _select(i),
                                onMoveAndSelect: (int target) {
                                  _focusNodes[target].requestFocus();
                                  _select(target, keyboard: true);
                                },
                                builder:
                                    (BuildContext context, Color inkColor) {
                                      final bool selected =
                                          i == widget.selectedIndex;
                                      final HomeNavItem item = widget.items[i];
                                      return SizedBox(
                                        height: 50,
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                          ),
                                          child: Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            children: <Widget>[
                                              item.buildIcon(
                                                context,
                                                color: inkColor,
                                                selected: selected,
                                                size: 20,
                                              ),
                                              const SizedBox(width: 7),
                                              Flexible(
                                                child: FittedBox(
                                                  fit: BoxFit.scaleDown,
                                                  child: _BottomNavLabel(
                                                    label: item.label,
                                                    count: item.badgeCount,
                                                    reserveBadge:
                                                        item.itemKey ==
                                                        HomeNavItem
                                                            .notificationsKey,
                                                    color: inkColor,
                                                    selected: selected,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BottomNavLabel extends StatelessWidget {
  const _BottomNavLabel({
    required this.label,
    required this.count,
    required this.reserveBadge,
    required this.color,
    required this.selected,
  });

  final String label;
  final int count;
  final bool reserveBadge;
  final Color color;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          semanticsLabel: count > 0 ? '$label，待处理 $count 条' : null,
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            color: color,
            fontSize: AppFontSize.meta,
            letterSpacing: 0.125,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        if (reserveBadge || count > 0) ...[
          const SizedBox(width: 7),
          ExcludeSemantics(
            child: Opacity(
              opacity: count > 0 ? 1 : 0,
              child: Container(
                key: count > 0 ? HomeBottomNavBar.pendingBadgeKey : null,
                constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 5),
                decoration: BoxDecoration(
                  color: AppColors.accentDeep,
                  borderRadius: BorderRadius.circular(99),
                ),
                child: PendingNoticeDigits(
                  count: count,
                  style: const TextStyle(
                    color: AppColors.onAccent,
                    fontSize: AppFontSize.badge,
                    fontWeight: FontWeight.w700,
                    height: 1,
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Main-shell actions reused by a Space detail pushed within the Navigator.
typedef HomeNavigationActions = ({
  ValueChanged<int> select,
  Widget Function() footer,
});

/// Gives the rail, page and fold geometry a single origin.
class HomeRailFrame extends StatefulWidget {
  const HomeRailFrame({
    super.key,
    required this.width,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
    required this.child,
    this.cover = 0,
    this.expansion,
    this.onToggle,
    this.collapsed = false,
    this.media,
    this.footer = const SizedBox.shrink(),
  });

  static const double spaceDetailWidth = 72;
  static const double expandedWidth = 240;
  static const double collapsedWidth = 68;
  static const Key toggleKey = Key('home-rail-toggle');

  final double? expansion;
  final VoidCallback? onToggle;
  final bool collapsed;

  final double width;
  final double cover;
  final MediaQueryData? media;
  final List<HomeNavItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final Widget footer;
  final Widget child;

  @override
  State<HomeRailFrame> createState() => _HomeRailFrameState();
}

class _HomeRailFrameState extends State<HomeRailFrame> {
  final LayerLink _navLink = LayerLink();

  int? _keyboardTarget;

  @override
  void didUpdateWidget(covariant HomeRailFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedIndex != _keyboardTarget) _keyboardTarget = null;
  }

  void _select(int index, {bool keyboard = false}) {
    _keyboardTarget = keyboard ? index : null;
    widget.onSelected(index);
  }

  @override
  Widget build(BuildContext context) {
    final double width = widget.width;
    final double cover = widget.cover;
    final double offset = width * (1 - cover);
    final MediaQueryData media = widget.media ?? MediaQuery.of(context);
    return Stack(
      children: <Widget>[
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: width,
          child: width == 0
              ? const SizedBox.shrink()
              : HomeDesktopNavRail(
                  width: width,
                  items: widget.items,
                  selectedIndex: widget.selectedIndex,
                  onSelected: _select,
                  onKeyboardSelected: (index) => _select(index, keyboard: true),
                  navLink: _navLink,
                  footer: widget.footer,
                  expansion: widget.expansion,
                  onToggle: widget.onToggle,
                  collapsed: widget.collapsed,
                ),
        ),
        Positioned(
          left: offset,
          top: 0,
          right: 0,
          bottom: 0,
          child: MediaQuery(
            data: media.copyWith(
              size: Size(
                math.max(media.size.width - offset, 0),
                media.size.height,
              ),
              displayFeatures: translateDisplayFeatures(
                media.displayFeatures,
                Offset(-offset, 0),
              ),
            ),
            child: widget.child,
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          child: width == 0 || cover >= 0.5
              ? const SizedBox.shrink()
              : IgnorePointer(
                  child: Opacity(
                    opacity: (1 - cover * 2).clamp(0.0, 1.0),
                    child: CompositedTransformFollower(
                      link: _navLink,
                      showWhenUnlinked: false,
                      followerAnchor: Alignment.topCenter,
                      offset: Offset(
                        width - HomeDesktopNavRail._borderWidth / 2,
                        0,
                      ),
                      child: HomeRailSpineMark(
                        itemCount: widget.items.length,
                        selectedIndex: widget.selectedIndex,
                        immediate: _keyboardTarget == widget.selectedIndex,
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// Desktop narrow navigation rail (DEA-508 v4).
///
/// Renders on warm paper with a 1px right border; the active ink spine mark is
/// drawn separately via [HomeRailSpineMark] so it straddles the divider line
/// cleanly above the page stack and slides out with the fold transition.
class HomeDesktopNavRail extends StatefulWidget {
  const HomeDesktopNavRail({
    super.key,
    required this.width,
    required this.items,
    required this.selectedIndex,
    required this.onSelected,
    required this.navLink,
    required this.footer,
    this.onKeyboardSelected,
    this.expansion,
    this.onToggle,
    this.collapsed = false,
  });

  final double width;
  final List<HomeNavItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final ValueChanged<int>? onKeyboardSelected;
  final LayerLink navLink;
  final Widget footer;

  final double? expansion;
  final VoidCallback? onToggle;
  final bool collapsed;

  static const double itemHeight = 60;
  static const double itemGap = 6;
  static const double _borderWidth = 1;

  @override
  State<HomeDesktopNavRail> createState() => _HomeDesktopNavRailState();
}

class _HomeDesktopNavRailState extends State<HomeDesktopNavRail> {
  late List<FocusNode> _focusNodes = _buildRovingFocusNodes(
    widget.items.length,
    widget.selectedIndex,
    'home-desktop-rail',
  );

  @override
  void didUpdateWidget(HomeDesktopNavRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.items.length != widget.items.length) {
      for (final FocusNode node in _focusNodes) {
        node.dispose();
      }
      _focusNodes = _buildRovingFocusNodes(
        widget.items.length,
        widget.selectedIndex,
        'home-desktop-rail',
      );
    } else {
      _syncRovingFocusNodes(_focusNodes, widget.selectedIndex);
    }
  }

  @override
  void dispose() {
    for (final FocusNode node in _focusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final bool reduceMotion = AppMotion.isReduced(context);
    final int count = widget.items.length;
    final double safeWidth =
        widget.width -
        HomeDesktopNavRail._borderWidth -
        MediaQuery.paddingOf(context).left;
    // Give the touch target the available width before reserving gutters.
    final double itemGutter = ((safeWidth - 48) / 2).clamp(0.0, 6.0);

    Widget insetContent(Widget child) =>
        SafeArea(top: false, right: false, bottom: false, child: child);

    final double? expansion = widget.expansion;
    final Widget brand = Text(
      'BB',
      style: (text.labelLarge ?? const TextStyle()).copyWith(
        color: AppColors.accentDeep,
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: 3.6,
      ),
    );
    final String toggleLabel = widget.collapsed ? '展开侧栏' : '收起侧栏';

    return Container(
      width: widget.width,
      decoration: BoxDecoration(
        color: expansion == null ? AppColors.paper : AppColors.navShelf,
        border: Border(
          right: BorderSide(
            color: expansion == null
                ? AppColors.border
                : AppColors.navShelfBorder,
            width: HomeDesktopNavRail._borderWidth,
          ),
        ),
      ),
      child: SafeArea(
        left: false,
        right: false,
        child: Column(
          children: <Widget>[
            insetContent(
              expansion == null
                  ? Padding(
                      padding: const EdgeInsets.only(top: 22, bottom: 16),
                      child: brand,
                    )
                  : Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.xs,
                        vertical: AppSpacing.sm,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _RailLabel(
                              expansion: expansion,
                              child: brand,
                            ),
                          ),
                          Semantics(
                            expanded: !widget.collapsed,
                            child: IconButton(
                              key: HomeRailFrame.toggleKey,
                              tooltip: toggleLabel,
                              onPressed: widget.onToggle,
                              icon: const Icon(Icons.view_sidebar_outlined),
                            ),
                          ),
                          SizedBox(width: AppSpacing.xs * expansion),
                        ],
                      ),
                    ),
            ),
            // Keep the overlay anchor at the rail's x origin. Only the
            // interactive content moves inside the left safe area.
            CompositedTransformTarget(
              link: widget.navLink,
              child: insetContent(
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: itemGutter),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (int i = 0; i < count; i++) ...<Widget>[
                        if (i > 0)
                          const SizedBox(height: HomeDesktopNavRail.itemGap),
                        _NavInteractionTarget(
                          key: widget.items[i].itemKey,
                          index: i,
                          count: count,
                          axis: Axis.vertical,
                          label:
                              expansion != null &&
                                  widget.items[i].badgeCount > 0
                              ? '${widget.items[i].label}，待处理 ${widget.items[i].badgeCount} 条'
                              : widget.items[i].label,
                          railItem: expansion != null,
                          selected: i == widget.selectedIndex,
                          reduceMotion: reduceMotion,
                          focusNode: _focusNodes[i],
                          hoverColor: AppColors.ink.withAlpha(10),
                          pressColor: AppColors.ink.withAlpha(15),
                          pillInset: EdgeInsets.zero,
                          onTap: () => widget.onSelected(i),
                          onMoveAndSelect: (int target) {
                            _focusNodes[target].requestFocus();
                            (widget.onKeyboardSelected ?? widget.onSelected)(
                              target,
                            );
                          },
                          builder: (BuildContext context, Color inkColor) {
                            final bool selected = i == widget.selectedIndex;
                            final HomeNavItem item = widget.items[i];
                            if (expansion != null) {
                              return ExcludeSemantics(
                                child: _sidebarItem(
                                  context,
                                  item,
                                  inkColor,
                                  selected,
                                  expansion,
                                ),
                              );
                            }
                            return SizedBox(
                              height: HomeDesktopNavRail.itemHeight,
                              width: double.infinity,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: <Widget>[
                                    item.buildIcon(
                                      context,
                                      color: inkColor,
                                      selected: selected,
                                      size: 22,
                                    ),
                                    const SizedBox(height: 3),
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        item.label,
                                        maxLines: 1,
                                        softWrap: false,
                                        style: TextStyle(
                                          color: inkColor,
                                          fontSize: AppFontSize.meta,
                                          height: 1.4,
                                          fontWeight: selected
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const Spacer(),
            insetContent(
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 14),
                decoration: const BoxDecoration(
                  border: Border(
                    top: BorderSide(color: AppColors.border, width: 1),
                  ),
                ),
                child: Center(child: widget.footer),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sidebarItem(
    BuildContext context,
    HomeNavItem item,
    Color color,
    bool selected,
    double expansion,
  ) {
    final Widget label = Text(
      item.label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: color,
        fontSize: AppFontSize.body,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
      ),
    );
    return Tooltip(
      message: item.badgeCount > 0
          ? '${item.label}，待处理 ${item.badgeCount} 条'
          : item.label,
      excludeFromSemantics: true,
      child: SizedBox(
        height: HomeDesktopNavRail.itemHeight,
        child: Align(
          alignment: Alignment.centerLeft,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final double width = math.min(
                constraints.maxWidth,
                48 +
                    (constraints.maxWidth - 48).clamp(0.0, double.infinity) *
                        expansion,
              );
              return Container(
                width: width,
                height: 48,
                decoration: BoxDecoration(
                  color: selected
                      ? Color.lerp(
                          AppColors.accentSoft,
                          AppColors.surface,
                          expansion,
                        )
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(AppRadius.brand),
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: math.min(width, 48),
                      child: Center(
                        child: Badge(
                          isLabelVisible: item.badgeCount > 0,
                          backgroundColor: AppColors.accentDeep,
                          label: Text(
                            item.badgeCount > 99 ? '99+' : '${item.badgeCount}',
                          ),
                          child: item.buildIcon(
                            context,
                            color: color,
                            selected: selected,
                            size: 22,
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: _RailLabel(expansion: expansion, child: label),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _RailLabel extends StatelessWidget {
  const _RailLabel({required this.expansion, required this.child});

  final double expansion;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: OverflowBox(
      fit: OverflowBoxFit.deferToChild,
      alignment: Alignment.centerLeft,
      maxWidth: 144,
      minWidth: 144,
      child: Opacity(
        opacity: ((expansion - 0.22) / 0.78).clamp(0.0, 1.0),
        child: child,
      ),
    ),
  );
}

/// Sliding ink spine mark straddling the desktop rail's right border.
class HomeRailSpineMark extends StatelessWidget {
  const HomeRailSpineMark({
    super.key,
    required this.itemCount,
    required this.selectedIndex,
    this.immediate = false,
  });

  final int itemCount;
  final int selectedIndex;
  final bool immediate;

  static const Key markKey = Key('home-rail-mark');

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = AppMotion.isReduced(context);
    final double totalHeight = itemCount > 0
        ? itemCount * HomeDesktopNavRail.itemHeight +
              (itemCount - 1) * HomeDesktopNavRail.itemGap
        : 0.0;
    final double step =
        HomeDesktopNavRail.itemHeight + HomeDesktopNavRail.itemGap;
    final double markTop =
        selectedIndex * step + (HomeDesktopNavRail.itemHeight / 2) - 5.5;

    return SizedBox(
      width: 23,
      height: totalHeight,
      child: Stack(
        children: <Widget>[
          AnimatedPositioned(
            key: ValueKey(reduceMotion),
            duration: immediate
                ? AppMotion.instant
                : AppMotion.duration(context, AppMotion.navigationIndicator),
            curve: AppMotion.navOut,
            left: 0,
            top: markTop,
            width: 23,
            height: 11,
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: AppColors.paper,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Container(
                key: markKey,
                width: 15,
                height: 3,
                decoration: BoxDecoration(
                  color: AppColors.ink,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _NavMoveDirection { next, prev, first, last }

class _NavMoveIntent extends Intent {
  const _NavMoveIntent(this.direction);

  const _NavMoveIntent.next() : direction = _NavMoveDirection.next;
  const _NavMoveIntent.prev() : direction = _NavMoveDirection.prev;
  const _NavMoveIntent.first() : direction = _NavMoveDirection.first;
  const _NavMoveIntent.last() : direction = _NavMoveDirection.last;

  final _NavMoveDirection direction;
}

class _NavInteractionTarget extends StatefulWidget {
  const _NavInteractionTarget({
    super.key,
    required this.index,
    required this.count,
    required this.axis,
    required this.label,
    required this.selected,
    required this.reduceMotion,
    required this.focusNode,
    required this.hoverColor,
    required this.pressColor,
    required this.pillInset,
    required this.onTap,
    required this.onMoveAndSelect,
    required this.builder,
    this.railItem = false,
  });

  final int index;
  final int count;
  final Axis axis;
  final String label;
  final bool selected;
  final bool railItem;
  final bool reduceMotion;
  final FocusNode focusNode;
  final Color hoverColor;
  final Color pressColor;
  final EdgeInsets pillInset;
  final VoidCallback onTap;
  final ValueChanged<int> onMoveAndSelect;
  final Widget Function(BuildContext context, Color inkColor) builder;

  @override
  State<_NavInteractionTarget> createState() => _NavInteractionTargetState();
}

class _NavInteractionTargetState extends State<_NavInteractionTarget> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final Color backgroundColor = _pressed
        ? widget.pressColor
        : _hovered && !widget.selected
        ? widget.hoverColor
        : Colors.transparent;
    final Duration stateDuration = _pressed
        ? AppMotion.instant
        : AppMotion.duration(context, AppMotion.micro);
    final Color targetInkColor = (widget.selected || _hovered || _pressed)
        ? AppColors.ink
        : AppColors.inkMuted;

    final Map<ShortcutActivator, Intent> shortcuts =
        widget.axis == Axis.horizontal
        ? const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.arrowRight):
                _NavMoveIntent.next(),
            SingleActivator(LogicalKeyboardKey.arrowLeft):
                _NavMoveIntent.prev(),
            SingleActivator(LogicalKeyboardKey.home): _NavMoveIntent.first(),
            SingleActivator(LogicalKeyboardKey.end): _NavMoveIntent.last(),
          }
        : const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.arrowDown):
                _NavMoveIntent.next(),
            SingleActivator(LogicalKeyboardKey.arrowUp): _NavMoveIntent.prev(),
            SingleActivator(LogicalKeyboardKey.home): _NavMoveIntent.first(),
            SingleActivator(LogicalKeyboardKey.end): _NavMoveIntent.last(),
          };

    final Map<Type, Action<Intent>> actions = <Type, Action<Intent>>{
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onTap();
          return null;
        },
      ),
      _NavMoveIntent: CallbackAction<_NavMoveIntent>(
        onInvoke: (_NavMoveIntent intent) {
          if (widget.count <= 0) {
            return null;
          }
          final int target = switch (intent.direction) {
            _NavMoveDirection.next => (widget.index + 1) % widget.count,
            _NavMoveDirection.prev =>
              (widget.index - 1 + widget.count) % widget.count,
            _NavMoveDirection.first => 0,
            _NavMoveDirection.last => widget.count - 1,
          };
          widget.onMoveAndSelect(target);
          return null;
        },
      ),
    };

    return Semantics(
      button: true,
      label: widget.railItem ? widget.label : null,
      selected: widget.selected,
      inMutuallyExclusiveGroup: true,
      onTap: widget.onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hovered) {
            setState(() => _hovered = true);
          }
        },
        onExit: (_) {
          if (_hovered) {
            setState(() => _hovered = false);
          }
        },
        child: FocusableActionDetector(
          focusNode: widget.focusNode,
          shortcuts: shortcuts,
          actions: actions,
          onShowFocusHighlight: (bool value) {
            if (_focused != value) {
              setState(() => _focused = value);
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            onTap: () {
              if (!widget.focusNode.hasFocus) {
                widget.focusNode.requestFocus();
              }
              widget.onTap();
            },
            child: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: Padding(
                    padding: widget.pillInset,
                    child: AnimatedContainer(
                      key: ValueKey(widget.reduceMotion),
                      duration: stateDuration,
                      curve: AppMotion.out,
                      decoration: BoxDecoration(
                        color: backgroundColor,
                        borderRadius: BorderRadius.circular(AppRadius.brand),
                      ),
                    ),
                  ),
                ),
                TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: targetInkColor),
                  key: ValueKey(widget.reduceMotion),
                  duration: AppMotion.duration(
                    context,
                    AppMotion.frequentState,
                  ),
                  curve: AppMotion.out,
                  builder: (BuildContext context, Color? color, Widget? _) {
                    return widget.builder(context, color ?? targetInkColor);
                  },
                ),
                if (_focused)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(AppRadius.brand),
                          border: Border.all(color: AppColors.ink, width: 3),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
