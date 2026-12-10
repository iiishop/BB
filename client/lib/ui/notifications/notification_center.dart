import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show DisplayFeature;

import 'package:flutter/material.dart';

import '../../app.dart';
import '../display_features.dart';
import '../widgets/app_list_row.dart';
import '../widgets/anchored_focus_menu.dart';
import '../widgets/anchored_menu_actions.dart';
import '../widgets/app_menu_button.dart';
import '../widgets/app_status.dart';
import '../widgets/app_tooltip.dart';

/// Presentation values only. The integration maps the shared server contract
/// here; this widget never stores read/handled facts or invents action results.
class NotificationEntry {
  const NotificationEntry({
    required this.id,
    this.type,
    required this.title,
    required this.body,
    required this.timeLabel,
    this.read = false,
    this.statusLabel,
    this.invalidated = false,
    this.actions = const <NotificationEntryAction>[],
    this.onOpenDetails,
    this.onMarkRead,
  });

  final String id;
  final String? type;
  final String title;
  final String body;
  final String timeLabel;
  final bool read;
  final String? statusLabel;
  final bool invalidated;
  final List<NotificationEntryAction> actions;
  final VoidCallback? onOpenDetails;
  final VoidCallback? onMarkRead;

  bool get pending => !invalidated && actions.any((a) => a.available);
}

class NotificationEntryAction {
  const NotificationEntryAction({
    required this.id,
    required this.label,
    this.available = true,
    this.onPressed,
  });

  final String id;
  final String label;
  final bool available;
  final VoidCallback? onPressed;
}

/// General BB notifications, separate from the Space subtree and its badges.
class NotificationCenter extends StatefulWidget {
  const NotificationCenter({
    super.key,
    this.entries = const <NotificationEntry>[],
    this.available = true,
    this.loading = false,
    this.error,
    this.onRetry,
    this.hasMore = false,
    this.loadingMore = false,
    this.loadMoreError,
    this.onLoadMore,
    this.pendingCount,
    this.unreadCount,
    this.topBanner,
    this.extraSection,
  });

  final List<NotificationEntry> entries;
  final bool available;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;
  final bool hasMore;
  final bool loadingMore;
  final String? loadMoreError;
  final VoidCallback? onLoadMore;
  final int? pendingCount;
  final int? unreadCount;
  final Widget? topBanner;
  final Widget? extraSection;

  static const Key loadMoreKey = Key('notifications-load-more');
  static Key entryKey(String id) => ValueKey('notification-$id');
  static Key confirmActionKey(String id, String action) =>
      ValueKey('notification-$id-confirm-$action');

  static Key actionKey(String id, String action) =>
      ValueKey('notification-$id-action-$action');
  static Key moreKey(String id) => ValueKey('notification-$id-more');

  @override
  State<NotificationCenter> createState() => _NotificationCenterState();
}

enum _TileTone { accent, success, neutral }

class _TypeVisual {
  const _TypeVisual({required this.icon, required this.tone});

  final IconData icon;
  final _TileTone tone;
}

class _SecondaryAction {
  const _SecondaryAction({
    required this.label,
    required this.icon,
    required this.onPressed,
  });

  final String label;
  final IconData icon;
  final VoidCallback onPressed;
}

class _NotificationCenterState extends State<NotificationCenter> {
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _viewportKey = GlobalKey();
  final GlobalKey _scrollContentKey = GlobalKey();
  final GlobalKey _splitKey = GlobalKey();
  final GlobalKey _leftColumnKey = GlobalKey();
  final GlobalKey _rightColumnKey = GlobalKey();

  final _finishing = <String>{};
  Timer? _finishTransition;

  @override
  void didUpdateWidget(covariant NotificationCenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    final formerlyPending = {
      for (final entry in oldWidget.entries)
        if (entry.pending) entry.id,
    };
    final justProcessed = {
      for (final entry in widget.entries)
        if (formerlyPending.contains(entry.id) &&
            entry.statusLabel == '已处理' &&
            !entry.pending &&
            !entry.invalidated)
          entry.id,
    };
    if (justProcessed.isEmpty) return;
    _finishing.addAll(justProcessed);
    _finishTransition?.cancel();
    _finishTransition = Timer(
      AppMotion.duration(context, AppMotion.state, allowReducedFade: true),
      () => setState(_finishing.clear),
    );
  }

  bool _showInPending(NotificationEntry entry) =>
      entry.pending ||
      (_finishing.contains(entry.id) &&
          !entry.invalidated &&
          entry.statusLabel == '已处理');

  @override
  void dispose() {
    _finishTransition?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  _TypeVisual _typeVisual(NotificationEntry entry) {
    final _TypeVisual base = switch (entry.type) {
      'group_invitation' || 'group_invite' => const _TypeVisual(
        icon: Icons.mark_email_unread_outlined,
        tone: _TileTone.accent,
      ),
      'group_application' => const _TypeVisual(
        icon: Icons.person_add_alt_1_outlined,
        tone: _TileTone.accent,
      ),
      'group_join_result' || 'group_member_joined' => const _TypeVisual(
        icon: Icons.check_circle_outline_rounded,
        tone: _TileTone.success,
      ),
      'group_member_left' => const _TypeVisual(
        icon: Icons.arrow_back_rounded,
        tone: _TileTone.neutral,
      ),
      'group_member_removed' => const _TypeVisual(
        icon: Icons.person_remove_outlined,
        tone: _TileTone.neutral,
      ),
      'group_dissolved' => const _TypeVisual(
        icon: Icons.link_off_rounded,
        tone: _TileTone.neutral,
      ),
      _ => _TypeVisual(
        icon: entry.pending
            ? Icons.mark_email_unread_outlined
            : Icons.notifications_none_rounded,
        tone: entry.pending ? _TileTone.accent : _TileTone.neutral,
      ),
    };
    if (!entry.pending && !entry.invalidated && entry.statusLabel == '已处理') {
      return _TypeVisual(icon: base.icon, tone: _TileTone.success);
    }
    return base;
  }

  List<_SecondaryAction> _secondaryActions(NotificationEntry entry) {
    final List<_SecondaryAction> items = <_SecondaryAction>[];
    if (entry.onOpenDetails != null) {
      items.add(
        _SecondaryAction(
          label: '查看资料',
          icon: Icons.arrow_forward_rounded,
          onPressed: entry.onOpenDetails!,
        ),
      );
    }
    if (!entry.read && !entry.invalidated && entry.onMarkRead != null) {
      items.add(
        _SecondaryAction(
          label: '标为已读',
          icon: Icons.check_rounded,
          onPressed: entry.onMarkRead!,
        ),
      );
    }
    return items;
  }

  double _computeStickyShift() {
    if (!_scrollController.hasClients) {
      return 0;
    }
    final BuildContext? viewportCtx = _viewportKey.currentContext;
    final BuildContext? contentCtx = _scrollContentKey.currentContext;
    final BuildContext? splitCtx = _splitKey.currentContext;
    final BuildContext? leftCtx = _leftColumnKey.currentContext;
    final BuildContext? rightCtx = _rightColumnKey.currentContext;
    if (viewportCtx == null ||
        contentCtx == null ||
        splitCtx == null ||
        leftCtx == null ||
        rightCtx == null) {
      return 0;
    }
    final RenderBox? viewportBox = viewportCtx.findRenderObject() as RenderBox?;
    final RenderBox? contentBox = contentCtx.findRenderObject() as RenderBox?;
    final RenderBox? splitBox = splitCtx.findRenderObject() as RenderBox?;
    final RenderBox? leftBox = leftCtx.findRenderObject() as RenderBox?;
    final RenderBox? rightBox = rightCtx.findRenderObject() as RenderBox?;
    if (viewportBox == null ||
        contentBox == null ||
        splitBox == null ||
        leftBox == null ||
        rightBox == null ||
        !viewportBox.hasSize ||
        !contentBox.hasSize ||
        !splitBox.hasSize ||
        !leftBox.hasSize ||
        !rightBox.hasSize) {
      return 0;
    }
    final double leftHeight = leftBox.size.height;
    final double rightHeight = rightBox.size.height;
    final double viewportHeight = viewportBox.size.height;
    if (leftHeight > viewportHeight - 48 || rightHeight <= leftHeight) {
      return 0;
    }
    final double splitTop = splitBox
        .localToGlobal(Offset.zero, ancestor: contentBox)
        .dy;
    final double maxShift = rightHeight - leftHeight;
    return (_scrollController.offset - (splitTop - 24)).clamp(0.0, maxShift);
  }

  @override
  Widget build(BuildContext context) {
    final List<NotificationEntry> entries = widget.entries;
    final List<NotificationEntry> pendingEntries = entries
        .where(_showInPending)
        .toList(growable: false);
    final List<NotificationEntry> historyEntries = entries
        .where((e) => !_showInPending(e))
        .toList(growable: false);

    final int pendingCount =
        widget.pendingCount ?? entries.where((e) => e.pending).length;
    final int unreadCount =
        widget.unreadCount ??
        widget.entries.where((NotificationEntry e) => !e.read).length;
    final MediaQueryData media = MediaQuery.of(context);
    double? foldedWidth;
    for (final DisplayFeature feature in media.displayFeatures) {
      if (isFlatFoldFeature(feature) &&
          isVerticalFeature(feature) &&
          feature.bounds.left > media.padding.left) {
        foldedWidth = (feature.bounds.left - media.padding.left).clamp(
          0,
          media.size.width,
        );
        break;
      }
    }

    return Scaffold(
      backgroundColor: AppColors.paper,
      body: SafeArea(
        child: Align(
          alignment: foldedWidth == null
              ? Alignment.topCenter
              : Alignment.topLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: foldedWidth ?? 1120),
            child: LayoutBuilder(
              key: _viewportKey,
              builder: (BuildContext context, BoxConstraints constraints) {
                final double width = constraints.maxWidth;
                final bool isNarrow = width <= 560;
                final bool isMobile = width <= 720;
                final bool isStacked = width <= 960;
                final double textScale = media.textScaler.scale(1.0);

                final EdgeInsets pagePadding = isNarrow
                    ? const EdgeInsets.fromLTRB(
                        AppSpacing.md,
                        AppSpacing.lg,
                        AppSpacing.md,
                        AppSpacing.xl,
                      )
                    : isStacked
                    ? const EdgeInsets.fromLTRB(
                        AppSpacing.lgPlus,
                        AppSpacing.xl,
                        AppSpacing.lgPlus,
                        AppSpacing.xxl,
                      )
                    : const EdgeInsets.fromLTRB(
                        AppSpacing.xl,
                        AppSpacing.xl,
                        AppSpacing.xl,
                        AppSpacing.xxl,
                      );

                final bool hasContent =
                    entries.isNotEmpty || widget.extraSection != null;
                final bool showSummary =
                    widget.available &&
                    (hasContent || (!widget.loading && widget.error == null));

                return SingleChildScrollView(
                  controller: _scrollController,
                  padding: pagePadding,
                  child: Column(
                    key: _scrollContentKey,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _buildPageHead(
                        isNarrow: isNarrow,
                        showSummary:
                            showSummary &&
                            (entries.isNotEmpty ||
                                pendingCount > 0 ||
                                widget.hasMore),
                        pendingCount: pendingCount,
                        unreadCount: unreadCount,
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      if (showSummary && widget.topBanner != null) ...<Widget>[
                        widget.topBanner!,
                        const SizedBox(height: AppSpacing.md),
                      ],
                      _buildBody(
                        context,
                        viewportHeight: constraints.maxHeight,
                        hasContent: hasContent,
                        isMobile: isMobile,
                        isStacked: isStacked,
                        textScale: textScale,
                        entries: entries,
                        pendingEntries: pendingEntries,
                        historyEntries: historyEntries,
                        totalPendingCount: pendingCount,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPageHead({
    required bool isNarrow,
    required bool showSummary,
    required int pendingCount,
    required int unreadCount,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '通知',
          style: isNarrow
              ? Theme.of(context).textTheme.headlineMedium
              : Theme.of(context).textTheme.headlineLarge,
        ),
        if (showSummary) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          _buildLede(pendingCount: pendingCount, unreadCount: unreadCount),
        ],
      ],
    );
  }

  Widget _buildLede({required int pendingCount, required int unreadCount}) {
    return Text.rich(
      TextSpan(
        style: Theme.of(context).textTheme.bodySmall,
        children: <InlineSpan>[
          if (pendingCount == 0)
            const TextSpan(
              text: '待处理已清空',
              style: TextStyle(
                color: AppColors.success,
                fontWeight: FontWeight.w600,
              ),
            )
          else
            TextSpan(
              text: '$pendingCount 条需要你处理',
              style: const TextStyle(
                color: AppColors.accentDeep,
                fontWeight: FontWeight.w700,
              ),
            ),
          const TextSpan(text: '  ·  '),
          TextSpan(text: '$unreadCount 条未读'),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required double viewportHeight,
    required bool hasContent,
    required bool isMobile,
    required bool isStacked,
    required double textScale,
    required List<NotificationEntry> entries,
    required List<NotificationEntry> pendingEntries,
    required List<NotificationEntry> historyEntries,
    required int totalPendingCount,
  }) {
    final Widget? retry = widget.onRetry == null
        ? null
        : TextButton(onPressed: widget.onRetry, child: const Text('重新加载'));
    if (widget.loading && !hasContent) {
      return SizedBox(
        height: math.max(200, viewportHeight - 220),
        child: const AppStatusView(message: '正在加载通知…', loading: true),
      );
    }

    if (!widget.available) {
      return AppStatusBanner.offline(
        message: widget.error ?? '通知暂不可用',
        action: retry,
      );
    }
    if (widget.error != null && !hasContent) {
      return AppStatusBanner.error(message: widget.error!, action: retry);
    }

    final Widget? refreshStatus = widget.loading
        ? const AppStatusView(message: '正在刷新通知…', loading: true)
        : widget.error == null
        ? null
        : AppStatusBanner.error(message: widget.error!, action: retry);

    final bool showFooter =
        widget.hasMore || widget.loadingMore || widget.loadMoreError != null;

    if (entries.isEmpty && totalPendingCount == 0) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ?refreshStatus,
          if (widget.extraSection != null)
            widget.extraSection!
          else if (!showFooter)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
              child: AppEmptyState(
                icon: Icons.notifications_none_rounded,
                title: '暂无通知',
                message: '新通知会显示在这里。',
              ),
            ),
          if (showFooter) _buildLoadMoreFooter(),
        ],
      );
    }

    final int pendingSectionCount = math.max(
      pendingEntries.where((entry) => entry.pending).length,
      totalPendingCount,
    );
    final bool confirmedCleared =
        pendingEntries.isEmpty &&
        totalPendingCount == 0 &&
        (widget.pendingCount != null || !widget.hasMore);
    final bool deferredPending = pendingEntries.isEmpty && !confirmedCleared;
    final Widget pendingSection = Column(
      key: const ValueKey('pending-notifications'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildSectionHead('需要你处理', pendingSectionCount, hot: true),
        if (pendingEntries.isNotEmpty)
          _buildPendingStack(
            context,
            pendingEntries,
            isMobile: isMobile,
            textScale: textScale,
          )
        else if (confirmedCleared)
          const AppStatusView(message: '待处理已清空')
        else
          _buildDeferredPendingBox(context, totalPendingCount),
        if (deferredPending &&
            (widget.loadingMore || widget.loadMoreError != null))
          _buildLoadMoreFooter(),
      ],
    );

    final Widget historySection = Column(
      key: const ValueKey('notification-history'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildSectionHead('通知记录', historyEntries.length),
        _buildHistoryPanel(context, historyEntries, isMobile: isMobile),
      ],
    );

    if (isStacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ?refreshStatus,
          pendingSection,
          const SizedBox(height: AppSpacing.xl),
          historySection,
          if (showFooter && !deferredPending) ...<Widget>[
            const SizedBox(height: 16),
            _buildLoadMoreFooter(),
          ],
          if (widget.extraSection != null) ...<Widget>[
            const SizedBox(height: 28),
            widget.extraSection!,
          ],
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ?refreshStatus,
        Row(
          key: _splitKey,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: AnimatedBuilder(
                animation: _scrollController,
                child: KeyedSubtree(key: _leftColumnKey, child: pendingSection),
                builder: (BuildContext context, Widget? child) {
                  final double shift = _computeStickyShift();
                  if (shift == 0) {
                    return child!;
                  }
                  return Transform.translate(
                    offset: Offset(0, shift),
                    child: child,
                  );
                },
              ),
            ),
            const SizedBox(width: 30),
            Expanded(
              child: KeyedSubtree(key: _rightColumnKey, child: historySection),
            ),
          ],
        ),
        if (showFooter && !deferredPending) ...<Widget>[
          const SizedBox(height: 16),
          _buildLoadMoreFooter(),
        ],
        if (widget.extraSection != null) ...<Widget>[
          const SizedBox(height: 28),
          widget.extraSection!,
        ],
      ],
    );
  }

  Widget _buildSectionHead(String title, int count, {bool hot = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.smPlus),
      child: Row(
        children: <Widget>[
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(width: 8),
          Container(
            constraints: const BoxConstraints(minWidth: 22, minHeight: 20),
            padding: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              color: hot ? AppColors.accentSoft : AppColors.paper,
              borderRadius: BorderRadius.circular(AppRadius.compact),
            ),
            alignment: Alignment.center,
            child: Text(
              '$count',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: hot ? AppColors.accentDeep : AppColors.inkMuted,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeferredPendingBox(BuildContext context, int totalPendingCount) {
    final String title = totalPendingCount > 0
        ? '还有 $totalPendingCount 条待处理'
        : '可能有更多待处理';
    final bool canLoadMore =
        widget.hasMore &&
        widget.onLoadMore != null &&
        !widget.loadingMore &&
        widget.loadMoreError == null;
    final TextStyle buttonStyle =
        (Theme.of(context).textTheme.labelLarge ?? const TextStyle()).copyWith(
          fontSize: AppFontSize.body,
          fontWeight: FontWeight.w600,
        );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Container(
            width: 32,
            height: 32,
            decoration: const BoxDecoration(
              color: AppColors.accentSoft,
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.outlined_flag_rounded,
              size: 16,
              color: AppColors.accentDeep,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 10,
              children: <Widget>[
                Text(
                  title,
                  style: const TextStyle(
                    color: AppColors.ink,
                    fontSize: AppFontSize.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (canLoadMore)
                  FilledButton(
                    key: NotificationCenter.loadMoreKey,
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.accentDeep,
                      foregroundColor: AppColors.surface,
                      minimumSize: const Size(0, 44),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      textStyle: buttonStyle,
                    ),
                    onPressed: widget.onLoadMore,
                    child: const Text('加载更多'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingStack(
    BuildContext context,
    List<NotificationEntry> entries, {
    required bool isMobile,
    required double textScale,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (int i = 0; i < entries.length; i += 1) ...<Widget>[
          if (i > 0) const SizedBox(height: 14),
          _buildPendingCard(
            context,
            entries[i],
            isMobile: isMobile,
            textScale: textScale,
          ),
        ],
      ],
    );
  }

  Widget _buildPendingCard(
    BuildContext context,
    NotificationEntry entry, {
    required bool isMobile,
    required double textScale,
  }) {
    final _TypeVisual visual = _typeVisual(entry);
    final List<NotificationEntryAction> availableActions = entry.actions
        .where((NotificationEntryAction a) => a.available)
        .toList(growable: false);
    final List<_SecondaryAction> secondary = _secondaryActions(entry);

    Widget card(ValueChanged<NotificationEntryAction> pick) => Container(
      key: NotificationCenter.entryKey(entry.id),
      padding: EdgeInsets.all(isMobile ? AppSpacing.smPlus : AppSpacing.md),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(AppRadius.card),
      ),
      child: AppListRow(
        leading: _buildIconTile(visual, isMobile: isMobile),
        main: _buildEntryText(
          context,
          entry,
          showInlineTime: isMobile,
          actions: isMobile
              ? _buildMobileCardActions(
                  context,
                  entry,
                  availableActions: availableActions,
                  onPick: pick,
                  secondary: secondary,
                  textScale: textScale,
                )
              : _buildDesktopCardActions(
                  context,
                  entry,
                  availableActions: availableActions,
                  onPick: pick,
                  secondary: secondary,
                ),
        ),
        trailing: isMobile ? null : _buildTime(context, entry),
      ),
    );

    return AnchoredFocusMenu<String>.gesture(
      key: ValueKey('notification-menu-${entry.id}'),
      label: '通知处理',
      focusRadius: BorderRadius.circular(AppRadius.card),
      dangerPanel: 'reject',
      gestureBuilder: (_, focus, menu) => Focus(
        focusNode: focus,
        skipTraversal: true,
        onKeyEvent: (_, event) {
          if (!isAnchoredMenuKey(event) ||
              !availableActions.any((action) => action.onPressed != null)) {
            return KeyEventResult.ignored;
          }
          menu.open();
          return KeyEventResult.handled;
        },
        child: GestureDetector(
          onTap: availableActions.any((action) => action.onPressed != null)
              ? () => menu.open()
              : null,
          child: card((action) => _pickAction(action, menu, initial: true)),
        ),
      ),
      panelBuilder: (_, panel, menu) {
        if (panel == null) {
          return Padding(
            padding: const EdgeInsets.all(AppSpacing.xs),
            child: Column(
              children: [
                for (final action in availableActions)
                  AnchoredMenuAction(
                    label: action.label,
                    danger: action.id == 'reject',
                    onPressed: action.onPressed == null
                        ? null
                        : () => _pickAction(action, menu),
                  ),
              ],
            ),
          );
        }
        final selected = availableActions
            .where((action) => action.id == panel)
            .firstOrNull;
        return AnchoredMenuConfirmation(
          title: selected == null ? '此操作已不可用' : '${selected.label}这个请求？',
          message: entry.title,
          confirmLabel: '确认',
          danger: panel == 'reject',
          onBack: menu.back,
          onConfirm: selected?.onPressed == null
              ? null
              : () {
                  menu.dismiss();
                  selected!.onPressed!();
                },
          key: NotificationCenter.confirmActionKey(entry.id, panel),
        );
      },
    );
  }

  void _pickAction(
    NotificationEntryAction action,
    AnchoredFocusMenuController<String> menu, {
    bool initial = false,
  }) {
    if (const {'approve', 'accept', 'reject'}.contains(action.id)) {
      if (initial) {
        menu.open(panel: action.id);
      } else {
        menu.showPanel(action.id);
      }
    } else {
      menu.dismiss();
      action.onPressed?.call();
    }
  }

  Widget _buildDesktopCardActions(
    BuildContext context,
    NotificationEntry entry, {
    required List<NotificationEntryAction> availableActions,
    required ValueChanged<NotificationEntryAction> onPick,
    required List<_SecondaryAction> secondary,
  }) {
    final List<Widget> primaryButtons = <Widget>[
      for (final NotificationEntryAction action in availableActions)
        _buildActionButton(context, entry.id, action, onPick, compact: false),
    ];
    final List<Widget> linkWidgets = <Widget>[
      for (final _SecondaryAction item in secondary)
        _buildLinkButton(context, item),
    ];
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: <Widget>[
          if (primaryButtons.isNotEmpty)
            Wrap(spacing: 8, runSpacing: 6, children: primaryButtons),
          if (linkWidgets.isNotEmpty)
            Wrap(spacing: 2, runSpacing: 4, children: linkWidgets),
        ],
      ),
    );
  }

  Widget _buildMobileCardActions(
    BuildContext context,
    NotificationEntry entry, {
    required List<NotificationEntryAction> availableActions,
    required ValueChanged<NotificationEntryAction> onPick,
    required List<_SecondaryAction> secondary,
    required double textScale,
  }) {
    if (availableActions.length > 2 || textScale > 1.35) {
      return SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[
            if (availableActions.isNotEmpty)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final NotificationEntryAction action in availableActions)
                    _buildActionButton(
                      context,
                      entry.id,
                      action,
                      onPick,
                      compact: true,
                    ),
                ],
              ),
            if (secondary.isNotEmpty) _buildMoreButton(entry, secondary),
          ],
        ),
      );
    }

    return Row(
      children: <Widget>[
        if (availableActions.isNotEmpty)
          Expanded(
            child: Row(
              children: <Widget>[
                for (
                  int i = 0;
                  i < availableActions.length;
                  i += 1
                ) ...<Widget>[
                  if (i > 0) const SizedBox(width: 6),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 160),
                      child: SizedBox(
                        width: double.infinity,
                        child: _buildActionButton(
                          context,
                          entry.id,
                          availableActions[i],
                          onPick,
                          compact: true,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        if (secondary.isNotEmpty) ...<Widget>[
          if (availableActions.isNotEmpty) const SizedBox(width: 6),
          _buildMoreButton(entry, secondary),
        ],
      ],
    );
  }

  Widget _buildActionButton(
    BuildContext context,
    String entryId,
    NotificationEntryAction action,
    ValueChanged<NotificationEntryAction> onPick, {
    required bool compact,
  }) {
    final bool isReject = action.id == 'reject';
    final EdgeInsets padding = compact
        ? const EdgeInsets.symmetric(horizontal: 10)
        : const EdgeInsets.symmetric(horizontal: 18);
    final TextStyle labelStyle =
        (Theme.of(context).textTheme.labelLarge ?? const TextStyle()).copyWith(
          fontSize: 14,
          fontWeight: FontWeight.w600,
        );
    if (isReject) {
      return OutlinedButton(
        key: NotificationCenter.actionKey(entryId, action.id),
        style: OutlinedButton.styleFrom(
          backgroundColor: AppColors.surface,
          foregroundColor: AppColors.danger,
          minimumSize: const Size(48, 48),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: padding,
          side: const BorderSide(color: AppColors.dangerBorder),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          textStyle: labelStyle,
        ),
        onPressed: action.onPressed == null ? null : () => onPick(action),
        child: Text(action.label),
      );
    }
    return FilledButton(
      key: NotificationCenter.actionKey(entryId, action.id),
      style: FilledButton.styleFrom(
        backgroundColor: AppColors.accentDeep,
        foregroundColor: AppColors.surface,
        minimumSize: const Size(48, 48),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: padding,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: labelStyle,
      ),
      onPressed: action.onPressed == null ? null : () => onPick(action),
      child: Text(action.label),
    );
  }

  Widget _buildLinkButton(BuildContext context, _SecondaryAction action) {
    final TextStyle labelStyle =
        (Theme.of(context).textTheme.labelLarge ?? const TextStyle()).copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w600,
        );
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.accentDeep,
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: labelStyle,
      ),
      onPressed: action.onPressed,
      icon: Icon(action.icon, size: 14, color: AppColors.accent),
      label: Text(action.label),
    );
  }

  Widget _buildMoreButton(
    NotificationEntry entry,
    List<_SecondaryAction> secondary,
  ) {
    return AppTooltipGroup(
      child: AppTooltip(
        message: '更多操作',
        child: SizedBox.square(
          dimension: AppSpacing.xxl,
          child: AppMenuButton(
            key: NotificationCenter.moreKey(entry.id),
            icon: Icons.more_horiz_rounded,
            actions: [
              for (final item in secondary)
                (label: item.label, onPressed: item.onPressed),
              (label: '取消', onPressed: () {}),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHistoryPanel(
    BuildContext context,
    List<NotificationEntry> entries, {
    required bool isMobile,
  }) {
    return Container(
      padding: EdgeInsets.fromLTRB(
        isMobile ? AppSpacing.smPlus : AppSpacing.md,
        AppSpacing.micro,
        isMobile ? AppSpacing.smPlus : AppSpacing.md,
        AppSpacing.micro,
      ),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(AppRadius.card),
      ),
      child: entries.isEmpty
          ? const AppStatusView(message: '还没有通知记录。')
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (int i = 0; i < entries.length; i += 1) ...<Widget>[
                  if (i > 0) const Divider(height: 1, color: AppColors.border),
                  _buildHistoryRow(context, entries[i], isMobile: isMobile),
                ],
              ],
            ),
    );
  }

  Widget _buildHistoryRow(
    BuildContext context,
    NotificationEntry entry, {
    required bool isMobile,
  }) {
    final visual = _typeVisual(entry);
    final secondary = _secondaryActions(entry);

    return AppListRow(
      key: NotificationCenter.entryKey(entry.id),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.smPlus),
      leading: _buildIconTile(visual, isMobile: isMobile),
      main: _buildEntryText(
        context,
        entry,
        showInlineTime: isMobile,
        actions: !isMobile && secondary.isNotEmpty
            ? Wrap(
                spacing: AppSpacing.micro,
                runSpacing: AppSpacing.xs,
                children: [
                  for (final item in secondary) _buildLinkButton(context, item),
                ],
              )
            : null,
      ),
      trailing: isMobile
          ? secondary.isEmpty
                ? null
                : _buildMoreButton(entry, secondary)
          : _buildTime(context, entry),
    );
  }

  Widget _buildEntryText(
    BuildContext context,
    NotificationEntry entry, {
    required bool showInlineTime,
    Widget? actions,
  }) {
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: AppSpacing.xs,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _buildLifecycleTag(context, entry),
            _buildReadTag(context, entry),
            if (showInlineTime) _buildTime(context, entry, inline: true),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          entry.title,
          style: textTheme.titleSmall?.copyWith(
            fontWeight: entry.pending || !entry.read ? FontWeight.w700 : null,
          ),
        ),
        const SizedBox(height: AppSpacing.micro),
        Text(entry.body, style: textTheme.bodySmall),
        if (actions != null) ...[
          const SizedBox(height: AppSpacing.sm),
          actions,
        ],
      ],
    );
  }

  Widget _buildIconTile(_TypeVisual visual, {required bool isMobile}) {
    final (Color bg, Color fg) = switch (visual.tone) {
      _TileTone.accent => (AppColors.accentSoft, AppColors.accentDeep),
      _TileTone.success => (AppColors.successSurface, AppColors.success),
      _TileTone.neutral => (AppColors.paper, AppColors.inkMutedOnTint),
    };
    final double size = isMobile ? AppSpacing.xl : 40;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.compact),
      ),
      child: Icon(visual.icon, size: AppSpacing.lgPlus, color: fg),
    );
  }

  Widget _buildTime(
    BuildContext context,
    NotificationEntry entry, {
    bool inline = false,
  }) {
    final text = Text(
      entry.timeLabel,
      textAlign: inline ? TextAlign.start : TextAlign.end,
      style: Theme.of(context).textTheme.labelMedium
          ?.copyWith(color: AppColors.chatTime),
    );
    if (inline) return text;
    final double scale = MediaQuery.textScalerOf(context).scale(12) / 12;
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: AppSpacing.smPlus),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 72 * scale),
        child: text,
      ),
    );
  }

  Widget _buildLifecycleTag(BuildContext context, NotificationEntry entry) {
    final (
      String label,
      IconData icon,
      Color bg,
      Color border,
      Color fg,
    ) = entry.pending
        ? (
            entry.statusLabel ?? '待处理',
            Icons.outlined_flag_rounded,
            AppColors.accentSoft,
            AppColors.border,
            AppColors.accentDeep,
          )
        : entry.invalidated
        ? (
            '已失效',
            Icons.info_outline_rounded,
            AppColors.paper,
            AppColors.border,
            AppColors.inkMuted,
          )
        : entry.statusLabel == '已处理'
        ? (
            '已处理',
            Icons.check_rounded,
            AppColors.successSurface,
            AppColors.successBorder,
            AppColors.success,
          )
        : (
            entry.statusLabel ?? '仅告知',
            Icons.info_outline_rounded,
            AppColors.paper,
            AppColors.border,
            AppColors.inkMuted,
          );

    return AnimatedSwitcher(
      duration: AppMotion.duration(
        context,
        AppMotion.state,
        allowReducedFade: true,
      ),
      child: KeyedSubtree(
        key: ValueKey(label),
        child: _buildTagPill(
          bg: bg,
          border: border,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 12, color: fg),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: fg),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReadTag(BuildContext context, NotificationEntry entry) {
    final bool reduced = AppMotion.isReduced(context);
    return AnimatedContainer(
      // Set the current color immediately if reduced motion is enabled mid-fade.
      key: ValueKey(reduced),
      duration: AppMotion.duration(context, AppMotion.micro),
      curve: AppMotion.out,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.micro,
      ),
      decoration: BoxDecoration(
        color: entry.read ? AppColors.paper : AppColors.accentSoft,
        border: Border.all(color: AppColors.border),
        borderRadius: BorderRadius.circular(AppRadius.compact),
      ),
      child: Text(
        entry.read ? '已读' : '未读',
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: entry.read ? AppColors.inkMutedOnTint : AppColors.accentDeep,
        ),
      ),
    );
  }

  Widget _buildTagPill({
    required Color bg,
    required Color border,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.micro,
      ),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(AppRadius.compact),
      ),
      child: child,
    );
  }

  Widget _buildLoadMoreFooter() {
    if (widget.loadingMore) {
      return const AppStatusView(message: '正在加载更多通知…', loading: true);
    }
    if (widget.loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: AppStatusBanner.error(
          message: widget.loadMoreError!,
          action: TextButton(
            key: NotificationCenter.loadMoreKey,
            onPressed: widget.onLoadMore,
            child: const Text('重试加载更多'),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Center(
        child: TextButton(
          key: NotificationCenter.loadMoreKey,
          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
          onPressed: widget.onLoadMore,
          child: const Text('加载更多'),
        ),
      ),
    );
  }
}
