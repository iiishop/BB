import 'dart:math' as math;
import 'dart:ui' show ClipOp, SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Controls one low-frequency, object-local menu. The root panel is `null`.
abstract interface class AnchoredFocusMenuController<T extends Object> {
  bool get isOpen;
  void open({Offset? globalPosition, T? panel});
  void toggle();
  void showPanel(T panel);
  void back();
  void dismiss({bool restoreFocus = true});
}

/// Keeps the focused object in its list and paints the operation panel on the
/// navigator overlay. Place the supplied trigger exactly once within the object.
/// Callers may also open it from the object's long-press or secondary-click
/// handler. Give list instances a stable object key.
class AnchoredFocusMenu<T extends Object> extends StatefulWidget {
  const AnchoredFocusMenu({
    super.key,
    required this.label,
    required this.focusRadius,
    required this.objectBuilder,
    required this.triggerBuilder,
    required this.panelBuilder,
    this.dangerPanel,
    this.focusColor,
  }) : gestureBuilder = null,
       keepWithinViewport = false;

  /// Uses the object itself as the anchor and focus target. The builder places
  /// [FocusNode] on the existing interactive surface.
  const AnchoredFocusMenu.gesture({
    super.key,
    required this.label,
    required this.focusRadius,
    required this.gestureBuilder,
    required this.panelBuilder,
    this.dangerPanel,
    this.focusColor,
    this.keepWithinViewport = false,
  }) : objectBuilder = null,
       triggerBuilder = null;

  final String label;
  final BorderRadius focusRadius;
  final Widget Function(
    BuildContext context,
    Widget trigger,
    AnchoredFocusMenuController<T> menu,
  )?
  objectBuilder;
  final Widget Function(
    BuildContext context,
    FocusNode focusNode,
    AnchoredFocusMenuController<T> menu,
  )?
  triggerBuilder;
  final Widget Function(
    BuildContext context,
    FocusNode focusNode,
    AnchoredFocusMenuController<T> menu,
  )?
  gestureBuilder;
  final Widget Function(
    BuildContext context,
    T? panel,
    AnchoredFocusMenuController<T> menu,
  )
  panelBuilder;
  final T? dangerPanel;
  final Color? focusColor;
  final bool keepWithinViewport;

  @override
  State<AnchoredFocusMenu<T>> createState() => _AnchoredFocusMenuState<T>();
}

class _AnchoredFocusMenuState<T extends Object>
    extends State<AnchoredFocusMenu<T>>
    with SingleTickerProviderStateMixin
    implements AnchoredFocusMenuController<T> {
  final _portal = OverlayPortalController();
  final _objectKey = GlobalKey();
  final _triggerKey = GlobalKey();
  late final _triggerFocus = FocusNode(
    debugLabel: switch (widget.key) {
      ValueKey<String>(:final value) => value,
      _ => 'Anchored menu trigger',
    },
  );
  final _menuFocus = FocusScopeNode(
    debugLabel: 'Anchored menu panel',
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    directionalTraversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );
  late final _animation = AnimationController(
    vsync: this,
    animationBehavior: AnimationBehavior.preserve,
  )..addStatusListener(_onAnimationStatus);
  late final _progress = CurvedAnimation(
    parent: _animation,
    curve: AppMotion.out,
    reverseCurve: AppMotion.out.flipped,
  );

  LocalHistoryEntry? _rootHistory;
  LocalHistoryEntry? _panelHistory;
  T? _panel;
  Offset? _localPointer;
  FocusNode? _originFocus;
  bool _open = false;

  @override
  bool get isOpen => _open;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animation.duration = AppMotion.duration(
      context,
      AppMotion.popoverEnter,
      allowReducedFade: true,
    );
    _animation.reverseDuration = AppMotion.duration(
      context,
      AppMotion.popoverExit,
      allowReducedFade: true,
    );
  }

  void _onAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !_open) _portal.hide();
  }

  void _focusPanel() {
    final T? target = _panel;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_open || target != _panel) return;
      _menuFocus.requestFocus();
      _menuFocus.nextFocus();
    });
  }

  LocalHistoryEntry? _addHistory({required bool root}) {
    final route = ModalRoute.of(context);
    if (route == null) return null;
    late final LocalHistoryEntry entry;
    entry = LocalHistoryEntry(
      impliesAppBarDismissal: false,
      onRemove: () {
        if (root && identical(_rootHistory, entry)) {
          _rootHistory = null;
          dismiss();
        } else if (!root && identical(_panelHistory, entry)) {
          _panelHistory = null;
          back();
        }
      },
    );
    route.addLocalHistoryEntry(entry);
    return entry;
  }

  void _removePanelHistory() {
    final entry = _panelHistory;
    _panelHistory = null;
    entry?.remove();
  }

  @override
  void open({Offset? globalPosition, T? panel}) {
    final object = _objectKey.currentContext?.findRenderObject();
    if (_open || object is! RenderBox || !object.hasSize) return;
    if (widget.gestureBuilder == null && _triggerKey.currentContext == null) {
      return;
    }
    final focus = FocusManager.instance.primaryFocus;
    _originFocus = focus != null && focus.ancestors.contains(_triggerFocus)
        ? focus
        : null;
    setState(() {
      _panel = panel;
      _localPointer = globalPosition == null
          ? null
          : object.globalToLocal(globalPosition);
      _open = true;
    });
    _rootHistory = _addHistory(root: true);
    if (panel != null) _panelHistory = _addHistory(root: false);
    _portal.show();
    _animation.forward();
    _focusPanel();
  }

  @override
  void toggle() => _open ? back() : open();

  @override
  void showPanel(T panel) {
    if (!_open || _panel == panel) return;
    _panelHistory ??= _addHistory(root: false);
    setState(() => _panel = panel);
    _focusPanel();
  }

  @override
  void back() {
    if (!_open) return;
    if (_panel == null) {
      dismiss();
      return;
    }
    _removePanelHistory();
    setState(() => _panel = null);
    _focusPanel();
  }

  @override
  void dismiss({bool restoreFocus = true}) {
    if (!_open) return;
    setState(() => _open = false);
    _removePanelHistory();
    final entry = _rootHistory;
    _rootHistory = null;
    entry?.remove();
    if (_animation.isDismissed) {
      _portal.hide();
    } else {
      _animation.reverse();
    }
    if (!restoreFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_open && (ModalRoute.of(context)?.isCurrent ?? true)) {
        final origin = _originFocus;
        _originFocus = null;
        if (origin?.context != null && origin!.canRequestFocus) {
          origin.requestFocus();
        } else {
          _triggerFocus.requestFocus();
        }
      }
    });
  }

  @override
  void dispose() {
    _removePanelHistory();
    final entry = _rootHistory;
    _rootHistory = null;
    entry?.remove();
    _progress.dispose();
    _animation.dispose();
    _triggerFocus.dispose();
    _menuFocus.dispose();
    super.dispose();
  }

  double get _lift => -2 * _progress.value;

  @override
  Widget build(BuildContext context) => OverlayPortal.overlayChildLayoutBuilder(
    controller: _portal,
    overlayLocation: OverlayChildLocation.rootOverlay,
    overlayChildBuilder: _buildOverlay,
    child: SizedBox(
      key: _objectKey,
      child: ExcludeFocus(
        excluding: _open,
        child: AnimatedBuilder(
          animation: _progress,
          child:
              widget.gestureBuilder?.call(context, _triggerFocus, this) ??
              widget.objectBuilder!(
                context,
                SizedBox(
                  key: _triggerKey,
                  child: Semantics(
                    expanded: _open,
                    child: widget.triggerBuilder!(context, _triggerFocus, this),
                  ),
                ),
                this,
              ),
          builder: (context, child) => Transform.translate(
            offset: Offset(0, AppMotion.isReduced(context) ? 0 : _lift),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: widget.focusRadius,
                color: widget.focusColor?.withValues(alpha: _progress.value),
                boxShadow: [
                  if (_progress.value > 0)
                    BoxShadow(
                      color: AppColors.ink.withValues(
                        alpha: 0.12 * _progress.value,
                      ),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                ],
              ),
              child: child,
            ),
          ),
        ),
      ),
    ),
  );

  Widget _buildOverlay(BuildContext context, OverlayChildLayoutInfo info) {
    final object = _objectKey.currentContext!.findRenderObject()! as RenderBox;
    final trigger =
        _triggerKey.currentContext?.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context, rootOverlay: true);
    final bounds = Offset.zero & info.overlaySize;
    final bool reduced = AppMotion.isReduced(context);
    final Rect focused = MatrixUtils.transformRect(
      info.childPaintTransform,
      Offset.zero & info.childSize,
    );
    final Rect visible = _visibleBounds(
      object,
      overlay.context.findRenderObject()!,
      bounds,
    );
    final Rect anchor;
    if (trigger != null) {
      anchor = MatrixUtils.transformRect(
        info.childPaintTransform,
        MatrixUtils.transformRect(
          trigger.getTransformTo(object),
          Offset.zero & trigger.size,
        ).translate(0, reduced ? 0 : -_lift),
      );
    } else {
      final target = focused.intersect(visible);
      if (target.isEmpty) {
        anchor = target;
      } else {
        final pointer = _localPointer == null
            ? target.center
            : MatrixUtils.transformPoint(
                info.childPaintTransform,
                _localPointer!,
              );
        // A clipped object can leave less than one logical pixel visible.
        final halfWidth = math.min(.5, target.width / 2);
        final halfHeight = math.min(.5, target.height / 2);
        final x = pointer.dx.clamp(target.left + halfWidth, target.right);
        final y = pointer.dy.clamp(target.top + halfHeight, target.bottom);
        final fitsBeside =
            target.top - visible.top >= 140 ||
            visible.bottom - target.bottom >= 140;
        anchor = fitsBeside
            ? Rect.fromLTRB(
                _localPointer == null ? target.left : x - 2 * halfWidth,
                target.top,
                _localPointer == null ? target.right : x,
                target.bottom,
              )
            : Rect.fromCenter(
                center: Offset(x - halfWidth, y - halfHeight),
                width: 2 * halfWidth,
                height: 2 * halfHeight,
              );
      }
    }
    if (_open && (anchor.isEmpty || !visible.overlaps(anchor))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) dismiss();
      });
      return const SizedBox.shrink();
    }

    final media = MediaQuery.of(overlay.context);
    final systemSafe = _safeBounds(media, bounds, anchor);
    final viewportSafe = systemSafe.intersect(visible);
    final position = _PanelPosition(
      widget.keepWithinViewport && !viewportSafe.isEmpty
          ? viewportSafe
          : systemSafe,
      anchor,
    );
    return ExcludeSemantics(
      excluding: !_open,
      child: IgnorePointer(
        ignoring: !_open,
        child: BlockSemantics(
          blocking: _open,
          child: Stack(
            fit: StackFit.expand,
            children: [
              CustomPaint(
                painter: _FocusScrim(
                  focused: widget.focusRadius.toRRect(focused),
                  visible: visible,
                  progress: _progress,
                  reduced: reduced,
                ),
                child: ModalBarrier(
                  semanticsLabel: MaterialLocalizations.of(context)
                      .modalBarrierDismissLabel,
                  onDismiss: back,
                ),
              ),
              CustomSingleChildLayout(
                delegate: position,
                child: _buildPanel(context, position, reduced),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPanel(
    BuildContext context,
    _PanelPosition position,
    bool reduced,
  ) {
    final alignment = position.above
        ? Alignment.bottomRight
        : Alignment.topRight;
    final duration = reduced ? AppMotion.reducedFade : AppMotion.local;
    final danger = _panel != null && _panel == widget.dangerPanel;
    final panels = AnimatedSwitcher(
      duration: duration,
      switchInCurve: AppMotion.standard,
      switchOutCurve: AppMotion.standard,
      layoutBuilder: (current, previous) => Stack(
        alignment: alignment,
        children: [
          for (final child in previous)
            Positioned.fill(
              child: ExcludeFocus(
                child: ExcludeSemantics(
                  child: IgnorePointer(
                    child: OverflowBox(
                      alignment: alignment,
                      minHeight: 0,
                      maxHeight: position.height,
                      child: child,
                    ),
                  ),
                ),
              ),
            ),
          ?current,
        ],
      ),
      child: Material(
        key: ValueKey<T?>(_panel),
        type: MaterialType.transparency,
        child: SingleChildScrollView(
          primary: false,
          child: widget.panelBuilder(context, _panel, this),
        ),
      ),
    );
    return AnimatedBuilder(
      animation: _progress,
      builder: (context, child) => Transform.scale(
        alignment: alignment,
        scale: reduced ? 1 : 0.97 + 0.03 * _progress.value,
        child: child,
      ),
      child: FadeTransition(
        opacity: _progress,
        alwaysIncludeSemantics: true,
        child: Semantics(
          label: widget.label,
          role: SemanticsRole.dialog,
          explicitChildNodes: true,
          child: CallbackShortcuts(
            bindings: {const SingleActivator(LogicalKeyboardKey.escape): back},
            child: FocusScope(
              node: _menuFocus,
              descendantsAreFocusable: _open,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppRadius.media),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x1F161D1E),
                      blurRadius: 18,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: AnimatedContainer(
                  duration: reduced ? Duration.zero : duration,
                  curve: AppMotion.standard,
                  decoration: BoxDecoration(
                    color: danger ? AppColors.dangerSurface : AppColors.surface,
                    border: Border.all(
                      color: danger ? AppColors.dangerBorder : AppColors.border,
                    ),
                    borderRadius: BorderRadius.circular(AppRadius.media),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: reduced
                      ? panels
                      : AnimatedSize(
                          duration: duration,
                          curve: AppMotion.standard,
                          alignment: alignment,
                          child: panels,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Rect _safeBounds(MediaQueryData media, Rect bounds, Rect anchor) {
    final padding = media.viewPadding;
    final insets = media.viewInsets;
    final usable = Rect.fromLTRB(
      math.max(padding.left, insets.left),
      math.max(padding.top, insets.top),
      bounds.right - math.max(padding.right, insets.right),
      bounds.bottom - math.max(padding.bottom, insets.bottom),
    );
    final panes = DisplayFeatureSubScreen.subScreensInBounds(
      usable,
      DisplayFeatureSubScreen.avoidBounds(media),
    );
    final pane = panes.firstWhere(
      (pane) => pane.contains(anchor.center),
      orElse: () => usable,
    );
    return Rect.fromCenter(
      center: pane.center,
      width: math.max(0, pane.width - AppSpacing.sm * 2),
      height: math.max(0, pane.height - AppSpacing.sm * 2),
    );
  }

  // Keep a partially visible object clipped to its scroll viewport and panes.
  Rect _visibleBounds(RenderObject child, RenderObject overlay, Rect visible) {
    while (child != overlay && child.parent != null) {
      final RenderObject parent = child.parent!;
      final Rect? clip = parent.describeApproximatePaintClip(child);
      if (clip != null) {
        visible = visible.intersect(
          MatrixUtils.transformRect(parent.getTransformTo(overlay), clip),
        );
      }
      child = parent;
    }
    return visible;
  }
}

class _PanelPosition extends SingleChildLayoutDelegate {
  // Scheme A reserves room for the submenu so the anchor side stays fixed
  // when the panel changes. Taller content scrolls within the available side.
  _PanelPosition(this.safe, this.anchor)
    : above =
          safe.bottom - anchor.bottom - AppSpacing.sm < 280 &&
          anchor.top - safe.top > safe.bottom - anchor.bottom;

  final Rect safe;
  final Rect anchor;
  final bool above;

  double get edge => above
      ? (anchor.top - AppSpacing.sm).clamp(safe.top, safe.bottom)
      : (anchor.bottom + AppSpacing.sm).clamp(safe.top, safe.bottom);
  double get height => above ? edge - safe.top : safe.bottom - edge;
  double get width => safe.width.clamp(0, 268);

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.tightFor(width: width)
          .copyWith(minHeight: 0, maxHeight: height);

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    (anchor.right - childSize.width).clamp(
      safe.left,
      safe.right - childSize.width,
    ),
    above ? edge - childSize.height : edge,
  );

  @override
  bool shouldRelayout(_PanelPosition oldDelegate) =>
      safe != oldDelegate.safe || anchor != oldDelegate.anchor;
}

class _FocusScrim extends CustomPainter {
  _FocusScrim({
    required this.focused,
    required this.visible,
    required this.progress,
    required this.reduced,
  }) : super(repaint: progress);

  final RRect focused;
  final Rect visible;
  final Animation<double> progress;
  final bool reduced;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect bounds = Offset.zero & size;
    final Paint paint = Paint()
      ..color = const Color(0xFF2B241A)
          .withValues(alpha: 0.30 * progress.value);
    final RRect opening = focused.shift(
      Offset(0, reduced ? 0 : -2 * progress.value),
    );
    final Path outsideObject = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(bounds)
      ..addRRect(opening);
    if (visible.isEmpty) {
      canvas.drawRect(bounds, paint);
      return;
    }
    if (visible == bounds) {
      canvas.drawPath(outsideObject, paint);
      return;
    }
    canvas.save();
    canvas.clipRect(visible);
    canvas.drawPath(outsideObject, paint);
    canvas.restore();
    canvas.save();
    canvas.clipRect(visible, clipOp: ClipOp.difference);
    canvas.drawRect(bounds, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_FocusScrim oldDelegate) =>
      focused != oldDelegate.focused ||
      visible != oldDelegate.visible ||
      reduced != oldDelegate.reduced ||
      progress != oldDelegate.progress;
}
