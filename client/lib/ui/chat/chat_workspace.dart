import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureType;

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/chat_models.dart';
import '../../services/chat_service.dart';
import '../../services/group_mention_controller.dart';
import '../../services/group_service.dart';
import '../../services/presence_directory.dart';
import '../../services/profile_service.dart';
import '../display_features.dart';
import 'chat_page.dart';
import 'users_view.dart';

/// Two-pane chat surface for desktop and unfolded foldables.
///
/// It deliberately composes the same widgets the phone flow uses
/// ([UsersListView], [ChatPage] and therefore [MessageBubble] / the shared
/// [MediaViewer]); there is no second chat implementation here. Only the
/// arrangement, the account-keyed selection, and the foldable toggle are new.
class ChatWorkspace extends StatefulWidget {
  const ChatWorkspace({
    super.key,
    required this.chat,
    required this.profile,
    required this.listHeader,
    this.shared,
    this.groups,
    this.alerts,
    this.refreshTrigger,
    this.onGroupsChanged,
    this.onExplicitSelection,
    this.presence,
    this.onlineFilter,
    this.onSessionExpired,
    this.visible = true,
    this.foldController,
    this.displayWidth,
  });

  final ChatService chat;
  final ProfileGateway profile;
  final SharedConversationService? shared;
  final GroupService? groups;
  final MentionRecipientController? alerts;
  final Listenable? refreshTrigger;
  final VoidCallback? onGroupsChanged;

  /// Direct and group choices supersede pending navigation in the host.
  /// Initial directory selection and refreshes must not cancel a notification.
  final VoidCallback? onExplicitSelection;

  /// Brand/「消息」header shown above the conversation list only.
  final Widget listHeader;
  final PresenceDirectory? presence;
  final ValueNotifier<bool>? onlineFilter;
  final VoidCallback? onSessionExpired;

  /// Whether the host section that owns this workspace is the one on screen.
  ///
  /// A host that keeps this workspace mounted behind another section (the
  /// signed-in shell swaps chat and Space with an [IndexedStack]) still polls,
  /// but the reader cannot see the arrivals, so they must not become display
  /// facts. Selection alone answers "which conversation", not "is it shown".
  final bool visible;

  /// Host-owned animation for the full-screen fold transition.
  ///
  /// The host needs the same progress to slide its navigation rail out of the
  /// way while the chat grows over it: at 1024 px the chat has to reach screen
  /// x = 0, not the workspace's own local 0. Null keeps an internal controller
  /// for surfaces without a rail.
  final AnimationController? foldController;

  /// Physical display width when the host hides part of the screen from this
  /// widget (the signed-in shell reserves 92 px for its rail). The unfolded
  /// breakpoint is a device width; without this, an 800 px unfolded device
  /// would be judged at 708 px and lose its second pane.
  final double? displayWidth;

  /// Below this width the phone layout (route-pushed [ChatPage]) is used.
  static const double splitMinWidth = 900;

  /// With a real hinge or fold, the unfolded foldable can split from 720 px up.
  ///
  /// This is a *device* width: an unfolded 800 px foldable has two 400 px
  /// panes even when the host keeps 92 px for its navigation rail. Use
  /// [displayWidth] from the host for this breakpoint and [width] only for the
  /// rail-free desktop threshold.
  static const double foldedSplitMinWidth = 720;

  static const Key listPaneKey = Key('chat-workspace-list-pane');
  static const Key chatPaneKey = Key('chat-workspace-chat-pane');
  static const Key emptyChatKey = Key('chat-workspace-empty');
  static const Key toggleKey = Key('chat-workspace-fold-toggle');

  /// Total width the divider handle takes from the two panes: handle, padding
  /// and horizontal hit area included. The owner capped it at 20 logical
  /// pixels, so the panes keep their content width instead of a wide gutter.
  static const double foldGap = 20;

  /// The visible grip inside [foldGap]; the rest of the band is 2 px padding on
  /// each side. Vertically it keeps a comfortable 56 px target while only
  /// covering 20 px of the divider, so list rows and messages next to it stay
  /// clickable and scrollable.
  static const double foldHandleWidth = 16;
  static const double foldHandleHeight = 56;

  static const Duration foldDuration = AppMotion.layoutMajor;

  /// True when the device gives a physical, non-touchable strip.
  ///
  /// Flutter reports that strip as [DisplayFeatureType.hinge] whatever its
  /// logical size: real units range from 0 through a few pixels to ~40, and a
  /// 4 px hinge is just as untouchable as a 40 px one. Width alone must never
  /// decide this — treating a narrow hinge as a crease put the grip (and the
  /// arrow) on the hinge itself. [DisplayFeatureType.fold] is a crease that
  /// stays touchable, so it may be straddled.
  static bool hasHardHinge(DisplayFeature feature) =>
      feature.type == DisplayFeatureType.hinge;

  /// The pane boundary: the conversation list ends and the chat begins here.
  ///
  /// A hinge keeps its own non-touchable strip, so the list stops on its left
  /// edge and the chat starts on its right edge. A fold crease is a single
  /// line: both panes run right up to it, so neither loses width to the grip.
  static double dividerFor(DisplayFeature feature) =>
      hasHardHinge(feature) ? feature.bounds.right : feature.bounds.center.dx;

  /// Left edge of the 20 px grip band, which floats *above* the panes.
  ///
  /// A physical hinge is not touchable, so the grip floats just past its right
  /// edge, clear of the strip even when it is only 4 px wide. A fold crease has
  /// no untouchable strip, so the band is centred on the crease.
  static double bandLeftFor(DisplayFeature feature) => hasHardHinge(feature)
      ? feature.bounds.right
      : feature.bounds.center.dx - foldGap / 2;

  /// Where the conversation list has to stop: before a physical hinge, or on
  /// the fold crease itself (the floating band does not reserve any width).
  static double listStopFor(DisplayFeature feature) =>
      hasHardHinge(feature) ? feature.bounds.left : feature.bounds.center.dx;

  /// The vertical hinge or fold that separates two physical panes.
  ///
  /// A flat, zero-width `fold` is just as much an unfolded split boundary as a
  /// 40 px `hinge`; both are handled here. A horizontal feature (laptop-style
  /// fold) is not a left/right divider and is ignored.
  static DisplayFeature? splitFeatureOf(BuildContext context) {
    for (final DisplayFeature feature in MediaQuery.displayFeaturesOf(
      context,
    )) {
      if (isFoldFeature(feature) && isVerticalFeature(feature)) {
        return feature;
      }
    }
    return null;
  }

  /// True when [width] gets the two-pane arrangement.
  ///
  /// Pass [displayWidth] when the host hides part of the screen from this
  /// widget (the signed-in shell keeps a 92 px rail): the unfolded breakpoint
  /// is a device width, so 800 px of display still means two panes even though
  /// only 708 px reach the workspace.
  static bool usesSplit(
    BuildContext context,
    double width, {
    double? displayWidth,
  }) {
    if (splitFeatureOf(context) == null) {
      return width >= splitMinWidth;
    }
    return (displayWidth ?? width) >= foldedSplitMinWidth;
  }

  @override
  State<ChatWorkspace> createState() => _ChatWorkspaceState();
}

class _ChatWorkspaceState extends State<ChatWorkspace>
    with SingleTickerProviderStateMixin {
  String? _selected;
  final List<String> _opened = <String>[];
  final Map<String, ChatUser> _peers = <String, ChatUser>{};
  final Map<String, GroupConversationItem> _groups =
      <String, GroupConversationItem>{};
  final ValueNotifier<int> _groupsRefresh = ValueNotifier<int>(0);
  bool _autoSelected = false;
  String? _explicitDirectSelection;
  bool _resetScheduled = false;

  late bool _expanded = _fold.status.isForwardOrCompleted;
  double _foldLegStart = 0;
  double _paneLegStart = 0;

  AnimationController? _ownedFoldController;
  MentionRecipientController? _ownedAlerts;

  MentionRecipientController? get _effectiveAlerts =>
      widget.alerts ?? _ownedAlerts;

  /// The host controller when one is shared, so the rail and the pane travel
  /// on the same ticker instead of two animations that drift apart.
  AnimationController get _fold =>
      widget.foldController ??
      (_ownedFoldController ??= AnimationController(
        vsync: this,
        duration: ChatWorkspace.foldDuration,
      ));

  @override
  void initState() {
    super.initState();
    widget.refreshTrigger?.addListener(_bumpLocalGroupsRefresh);
    _syncAlertsOwnership();
  }

  void _syncAlertsOwnership() {
    if (widget.alerts != null || widget.shared == null) {
      _ownedAlerts?.dispose();
      _ownedAlerts = null;
      return;
    }
    _ownedAlerts ??= MentionRecipientController(shared: widget.shared!);
    unawaited(_ownedAlerts!.refreshSummary().catchError((Object _) {}));
  }

  @override
  void didUpdateWidget(covariant ChatWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshTrigger != widget.refreshTrigger) {
      oldWidget.refreshTrigger?.removeListener(_bumpLocalGroupsRefresh);
      widget.refreshTrigger?.addListener(_bumpLocalGroupsRefresh);
    }
    if (oldWidget.alerts != widget.alerts ||
        oldWidget.shared != widget.shared) {
      if (oldWidget.shared != widget.shared) {
        _ownedAlerts?.dispose();
        _ownedAlerts = null;
      }
      _syncAlertsOwnership();
    }
  }

  void _bumpLocalGroupsRefresh() {
    _groupsRefresh.value += 1;
  }

  void _notifyGroupsChanged() {
    if (widget.onGroupsChanged != null) {
      widget.onGroupsChanged!.call();
    } else {
      _bumpLocalGroupsRefresh();
    }
  }

  @override
  void dispose() {
    widget.refreshTrigger?.removeListener(_bumpLocalGroupsRefresh);
    _ownedAlerts?.dispose();
    _groupsRefresh.dispose();
    _ownedFoldController?.dispose();
    super.dispose();
  }

  void _select(ChatUser user) {
    widget.onExplicitSelection?.call();
    _showPeer(user, markViewed: true);
  }

  void _showPeer(ChatUser user, {required bool markViewed}) {
    final String id = user.conversation?.id ?? user.account;
    if (!_opened.contains(id)) {
      _opened.add(id);
    }
    _peers[id] = user;
    if (_selected == id && (!markViewed || _explicitDirectSelection == id)) {
      return;
    }
    setState(() {
      _selected = id;
      _explicitDirectSelection = markViewed ? id : null;
    });
    if (markViewed && user.conversation == null) {
      // Same view fact the phone entry records; display bookkeeping only.
      unawaited(
        widget.chat
            .markConversationViewed(
              user.account,
              throughPosition: widget.chat.observedConversationPosition(
                user.account,
              ),
            )
            .then<void>((int _) {})
            .catchError((Object _) {}),
      );
    }
  }

  void _selectGroup(GroupConversationItem group) {
    widget.onExplicitSelection?.call();
    final String id = group.conversation.id;
    if (!_opened.contains(id)) {
      _opened.add(id);
    }
    _groups[id] = group;
    if (_selected == id) {
      return;
    }
    setState(() {
      _selected = id;
    });
  }

  void _onGroupsLoaded(List<GroupConversationItem> groups) {
    if (!mounted) {
      return;
    }
    bool openedGroupChanged = false;
    for (final GroupConversationItem group in groups) {
      final GroupConversationItem? previous = _groups[group.conversation.id];
      _groups[group.conversation.id] = group;
      if (previous != null &&
          _opened.contains(group.conversation.id) &&
          (previous.displayName != group.displayName ||
              previous.avatarUrl != group.avatarUrl ||
              previous.avatarVersion != group.avatarVersion ||
              previous.historyThrough != group.historyThrough ||
              previous.membershipRevision != group.membershipRevision ||
              previous.latestPosition != group.latestPosition)) {
        openedGroupChanged = true;
      }
    }
    final Set<String> activeGroupIds = <String>{
      for (final GroupConversationItem group in groups) group.conversation.id,
    };
    final List<String> revokedOpened = _opened
        .where(
          (String id) =>
              id.startsWith('group:') && !activeGroupIds.contains(id),
        )
        .toList();
    if (openedGroupChanged || revokedOpened.isNotEmpty) {
      setState(() {
        for (final String id in revokedOpened) {
          _opened.remove(id);
          _groups.remove(id);
          if (_selected == id) {
            _selected = null;
          }
        }
      });
    }
  }

  void _onGroupRevoked(ConversationRef conversation) {
    if (!mounted) {
      return;
    }
    setState(() {
      _opened.remove(conversation.id);
      _groups.remove(conversation.id);
      if (_selected == conversation.id) {
        _selected = null;
      }
    });
  }

  void _onDirectoryLoaded(List<ChatUser> users) {
    if (!mounted || users.isEmpty) return;
    bool changed = false;
    for (final ChatUser user in users) {
      final String id = user.conversation?.id ?? user.account;
      final ChatUser? previous = _peers[id];
      if (previous != null &&
          (previous.presence != user.presence ||
              previous.username != user.username ||
              previous.avatarVersion != user.avatarVersion ||
              previous.avatarUrl != user.avatarUrl ||
              previous.missedCallPosition != user.missedCallPosition)) {
        _peers[id] = user;
        changed = true;
      }
    }
    if (changed) setState(() {});
    if (_autoSelected) return;
    _autoSelected = true;
    _showPeer(users.first, markViewed: false);
  }

  double get _paneProgress {
    final double target = _expanded ? 1 : 0;
    final double remaining = target - _foldLegStart;
    if (remaining == 0 || _fold.value == target) return target;
    final double fraction = ((_fold.value - _foldLegStart) / remaining).clamp(
      0.0,
      1.0,
    );
    final Curve curve = _expanded ? Curves.easeOutBack : Curves.easeInOutCubic;
    return _paneLegStart + (target - _paneLegStart) * curve.transform(fraction);
  }

  void _toggleExpanded() {
    final double paneStart = _paneProgress;
    setState(() {
      _foldLegStart = _fold.value;
      _paneLegStart = paneStart;
      _expanded = !_expanded;
    });
    if (AppMotion.isReduced(context)) {
      _fold.value = _expanded ? 1 : 0;
    } else if (_expanded) {
      _fold.forward();
    } else {
      _fold.reverse();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.isReduced(context) && _fold.isAnimating) {
      // The host owns the shared controller. Settle after its build, so the
      // rail and pane can already lay out at the same endpoint this frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && AppMotion.isReduced(context) && _fold.isAnimating) {
          _fold.value = _expanded ? 1 : 0;
        }
      });
    }
  }

  void _scheduleFoldReset() {
    if (_resetScheduled) {
      return;
    }
    _resetScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resetScheduled = false;
      if (mounted && _fold.value != 0) {
        _fold.value = 0;
      }
    });
  }

  double _listWidth(
    double total,
    DisplayFeature? splitFeature,
    bool desktopLayout,
  ) {
    if (splitFeature != null) {
      // Stop where the band starts. The 420 px chat floor must not apply here:
      // the divider is fixed by the device, so a floor would only open dead
      // space between the list edge and the fold (measured as a 40 px band at
      // 800 px).
      return ChatWorkspace.listStopFor(splitFeature)
          .clamp(0.0, math.max(0.0, total - ChatWorkspace.foldGap - 120));
    }
    final double width = desktopLayout
        ? (total * 0.27).clamp(300.0, 360.0)
        : (total * 0.34).clamp(300.0, 380.0);
    return width.clamp(0.0, total - 420);
  }

  @override
  Widget build(BuildContext context) {
    final DisplayFeature? splitFeature = ChatWorkspace.splitFeatureOf(context);
    final bool desktopLayout =
        splitFeature == null &&
        switch (Theme.of(context).platform) {
          TargetPlatform.linux ||
          TargetPlatform.macOS ||
          TargetPlatform.windows => true,
          _ => false,
        };
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double total = constraints.maxWidth;
        final double height = constraints.maxHeight;
        final bool canExpand =
            splitFeature != null &&
            (widget.displayWidth ?? total) >= ChatWorkspace.foldedSplitMinWidth;
        if (!canExpand && (_expanded || _fold.value != 0)) {
          // The fold disappeared (window resize / device rotation) while the
          // chat was full screen. Give the rail back on the next frame instead
          // of leaving the host covering it with progress 1.
          _expanded = false;
          _foldLegStart = 0;
          _paneLegStart = 0;
          _scheduleFoldReset();
        }
        // The chat starts exactly at the pane boundary: the grip band floats
        // above both panes instead of reserving a gutter, so the whole strip on
        // either side of the crease belongs to a pane.
        final double listWidth = _listWidth(total, splitFeature, desktopLayout);
        final double dualLeft = splitFeature != null
            ? ChatWorkspace.dividerFor(splitFeature).clamp(0.0, total)
            : listWidth;
        final bool reducedMotion = AppMotion.isReduced(context);

        Widget buildPanes(BuildContext context, Widget? child) {
          final double progress = canExpand
              ? (reducedMotion ? (_expanded ? 1.0 : 0.0) : _paneProgress)
              : 0.0;
          // easeOutBack overshoots past 1: the chat's left edge travels a few
          // pixels beyond the screen edge, then settles back — a short jelly
          // bounce that never scales the message text or avatars.
          final double chatLeft = dualLeft * (1 - progress);
          final double chatWidth = math.max(0.0, total - chatLeft);
          // The grip band floats above the panes; it takes no layout width.
          final double bandLeft = splitFeature != null
              ? ChatWorkspace.bandLeftFor(splitFeature)
              : 0.0;
          final double bandTop = math.max(
            8.0,
            math.min(
              height - ChatWorkspace.foldHandleHeight - 8,
              height / 2 - 28,
            ),
          );

          final bool edgeGrip = progress >= 0.5;
          final double dockOpacity = edgeGrip
              ? ((ChatWorkspace.foldGap + 40 - chatLeft) / 40).clamp(0.0, 1.0)
              : (1 - 2 * progress).clamp(0.0, 1.0);
          // M-41: Keep the same reversal control visible through the handoff
          // between the divider and the left edge.
          const double minGripOpacity = 0.55;
          final double gripOpacity = math.max(minGripOpacity, dockOpacity);

          return Stack(
            clipBehavior: Clip.hardEdge,
            // Child order stays fixed for a given split feature (line, chat,
            // grip). Reordering it would recreate the ChatPage mid-transition
            // and throw away the reading position. The grip is painted above
            // the chat pane, so it is the only child whose position changes.
            children: <Widget>[
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: listWidth,
                child: _listPane(divider: splitFeature == null),
              ),
              // A fold crease gets one hairline seam; on a hinge the physical
              // strip already separates the panes, so no extra line is drawn
              // over the chat.
              if (splitFeature != null &&
                  !ChatWorkspace.hasHardHinge(splitFeature))
                Positioned(
                  left: ChatWorkspace.dividerFor(splitFeature) - 0.5,
                  top: 0,
                  bottom: 0,
                  width: 1,
                  child: const ColoredBox(color: AppColors.border),
                ),
              Positioned(
                left: chatLeft,
                top: 0,
                bottom: 0,
                width: chatWidth,
                child: _chatPane(desktopLayout: desktopLayout),
              ),
              // One grip, two homes: on the divider in the split state, hugging
              // the left screen edge once the chat is full screen. The fade
              // keeps the grip actionable while it changes docks.
              if (canExpand)
                Positioned(
                  left: edgeGrip ? 0 : bandLeft,
                  top: bandTop,
                  width: ChatWorkspace.foldGap,
                  height: ChatWorkspace.foldHandleHeight,
                  child: Opacity(
                    opacity: gripOpacity,
                    child: _FoldHandle(
                      expanded: _expanded,
                      onTap: _toggleExpanded,
                    ),
                  ),
                ),
            ],
          );
        }

        return AnimatedBuilder(animation: _fold, builder: buildPanes);
      },
    );
  }

  Widget _listPane({bool divider = true}) {
    return Container(
      key: ChatWorkspace.listPaneKey,
      decoration: BoxDecoration(
        color: AppColors.paper,
        // The band's own hairline is the divider in a folded layout, so the
        // list edge does not add a second line next to it.
        border: divider
            ? const Border(right: BorderSide(color: AppColors.border))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          widget.listHeader,
          Expanded(
            child: UsersListView(
              chat: widget.chat,
              active: widget.visible,
              profile: widget.profile,
              shared: widget.shared,
              groups: widget.groups,
              alerts: _effectiveAlerts,
              refreshTrigger: _groupsRefresh,
              presence: widget.presence,
              onlineFilter: widget.onlineFilter,
              selectedAccount: _peers[_selected]?.identityKey,
              selectedConversationId:
                  _selected != null && _selected!.startsWith('group:')
                  ? _selected
                  : null,
              onSelect: _select,
              onSelectGroup: _selectGroup,
              onDirectoryLoaded: _onDirectoryLoaded,
              onGroupsLoaded: _onGroupsLoaded,
              // The split surface never pushes a route; this keeps the
              // required callback a no-op for the shared list widget.
              onOpenChat: (ChatUser user) async => _select(user),
              onOpenGroup: (GroupConversationItem group) async =>
                  _selectGroup(group),
              onSessionExpired: widget.onSessionExpired,
            ),
          ),
        ],
      ),
    );
  }

  Widget _chatPane({required bool desktopLayout}) {
    if (_selected == null) {
      return Container(
        color: AppColors.paper,
        alignment: Alignment.center,
        child: const Text(
          '选择一个会话开始聊天',
          key: ChatWorkspace.emptyChatKey,
          style: TextStyle(color: AppColors.inkMuted),
        ),
      );
    }
    final int index = _opened.indexOf(_selected!);
    return IndexedStack(
      key: ChatWorkspace.chatPaneKey,
      index: index < 0 ? 0 : index,
      children: <Widget>[
        for (final String keyId in _opened)
          if (keyId.startsWith('group:') && _groups.containsKey(keyId))
            ChatPage(
              key: ValueKey<String>('chat-workspace-page-$keyId'),
              group: _groups[keyId]!,
              chat: widget.chat,
              profile: widget.profile,
              shared: widget.shared,
              groups: widget.groups,
              alerts: _effectiveAlerts,
              embedded: true,
              desktopLayout: desktopLayout,
              active: widget.visible && keyId == _selected,
              onOpenDirectChat: (ChatUser user) async {
                final ChatUser? contact = await widget.chat
                    .resolveDirectoryContact(user);
                if (mounted && contact != null) _select(contact);
              },
              onGroupsChanged: _notifyGroupsChanged,
              onGroupRevoked: _onGroupRevoked,
            )
          else
            ChatPage(
              key: ValueKey<String>('chat-workspace-page-$keyId'),
              peer: _peers[keyId]!,
              chat: widget.chat,
              onGroupsChanged: _notifyGroupsChanged,
              profile: widget.profile,
              shared: widget.shared,
              alerts: _effectiveAlerts,
              presence: widget.presence,
              embedded: true,
              desktopLayout: desktopLayout,
              // Only the visible conversation may confirm display facts; the
              // hidden pages keep polling data but stage their receipts. A pane
              // that the host section has covered counts as hidden too.
              active: widget.visible && keyId == _selected,
              confirmMissedCalls: _explicitDirectSelection == keyId,
            ),
      ],
    );
  }
}

/// The narrow divider grip that replaces the old 44 px switch.
///
/// Owner cap: handle, padding and horizontal hit area together must stay
/// inside [ChatWorkspace.foldGap] (20 lp). Only the outline is emphasised —
/// pressed or keyboard-focused — so the control reads as part of the divider
/// instead of a floating button.
class _FoldHandle extends StatefulWidget {
  const _FoldHandle({required this.expanded, required this.onTap});

  final bool expanded;
  final VoidCallback onTap;

  @override
  State<_FoldHandle> createState() => _FoldHandleState();
}

class _FoldHandleState extends State<_FoldHandle> {
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final bool emphasised = _pressed || _focused;
    final BorderRadius radius = BorderRadius.circular(8);
    return Tooltip(
      message: widget.expanded ? '恢复双栏' : '全屏聊天',
      child: SizedBox(
        // The full band is the tap target, so the horizontal hit area is the
        // same 20 px the panes give up — it never reaches into a list row or a
        // message bubble.
        width: ChatWorkspace.foldGap,
        height: ChatWorkspace.foldHandleHeight,
        child: Center(
          child: Focus(
            onFocusChange: (bool hasFocus) =>
                setState(() => _focused = hasFocus),
            child: Material(
              color: AppColors.surface,
              borderRadius: radius,
              child: InkWell(
                key: ChatWorkspace.toggleKey,
                borderRadius: radius,
                onTap: widget.onTap,
                onHighlightChanged: (bool pressed) =>
                    setState(() => _pressed = pressed),
                child: Container(
                  width: ChatWorkspace.foldHandleWidth,
                  height: ChatWorkspace.foldHandleHeight,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: radius,
                    border: Border.all(
                      color: emphasised
                          ? AppColors.accentDeep
                          : AppColors.border,
                    ),
                  ),
                  child: Icon(
                    widget.expanded
                        ? Icons.keyboard_double_arrow_right_rounded
                        : Icons.keyboard_double_arrow_left_rounded,
                    size: 12,
                    color: AppColors.accentDeep,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
