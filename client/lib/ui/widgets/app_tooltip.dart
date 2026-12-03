import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Adjacent tools share one anchored tooltip and one enter animation.
class AppTooltipGroup extends StatefulWidget {
  const AppTooltipGroup({super.key, required this.child});

  final Widget child;

  @override
  State<AppTooltipGroup> createState() => _AppTooltipGroupState();
}

class _AppTooltipGroupState extends State<AppTooltipGroup>
    with SingleTickerProviderStateMixin {
  static const _hoverDelay = Duration(milliseconds: 500);
  static const _touchHold = Duration(milliseconds: 1500);

  late final _animation = AnimationController(vsync: this)
    ..addStatusListener((status) {
      if (status == AnimationStatus.dismissed) {
        _shown?._portal.hide();
        _shown = null;
      }
    });

  _AppTooltipState? _focused;
  _AppTooltipState? _hovered;
  _AppTooltipState? _shown;
  Timer? _hoverTimer;
  Timer? _touchTimer;
  bool _browsing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduced = AppMotion.isReduced(context);
    _animation.duration = AppMotion.duration(context, AppMotion.tooltipEnter);
    _animation.reverseDuration = AppMotion.duration(
      context,
      AppMotion.pressOut,
    );
    if (reduced && _animation.isAnimating) {
      // The portal can only be updated outside the layout/build pass.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !AppMotion.isReduced(context)) return;
        _animation.value = _animation.status == AnimationStatus.reverse ? 0 : 1;
      });
    }
  }

  void _show(_AppTooltipState target, {bool immediately = false}) {
    if (!target.mounted) return;
    _touchTimer?.cancel();
    if (_shown != target) {
      _shown?._portal.hide();
      _shown = target;
      target._portal.show();
    }
    if (immediately || AppMotion.isReduced(context)) {
      _animation.value = 1;
    } else {
      _animation.forward();
    }
  }

  void _focusChanged(_AppTooltipState target, bool eligible) {
    if (eligible) {
      _focused = target;
      // A dwell that started before keyboard focus must not take over later.
      _hoverTimer?.cancel();
      _show(target);
    } else if (_focused == target) {
      _focused = null;
      if (_shown == target) _hide();
    }
  }

  void _enterHover(_AppTooltipState target) {
    _hovered = target;
    _hoverTimer?.cancel();
    if (_browsing) {
      _show(target, immediately: true);
    } else {
      _hoverTimer = Timer(_hoverDelay, () {
        if (!mounted || _hovered != target || !target.mounted) return;
        _browsing = true;
        _show(target);
      });
    }
  }

  void _leaveHover(_AppTooltipState target) {
    if (_hovered != target) return;
    _hovered = null;
    _hoverTimer?.cancel();
    // A direct move between tools dispatches exit before the next enter.
    scheduleMicrotask(() {
      if (mounted && _hovered == null && _browsing) _restoreFocus();
    });
  }

  void _leaveGroup() {
    final bool hadHover = _hovered != null || _browsing;
    _hovered = null;
    _hoverTimer?.cancel();
    _browsing = false;
    if (hadHover) _restoreFocus();
  }

  void _restoreFocus() {
    final target = _focused;
    if (target != null && target.mounted) {
      _show(target, immediately: true);
    } else {
      _hide();
    }
  }

  void _showTouch(_AppTooltipState target) {
    _show(target);
    _touchTimer = Timer(_touchHold, _restoreFocus);
  }

  void _dismiss() {
    _focused = null;
    _hovered = null;
    _browsing = false;
    _hoverTimer?.cancel();
    _hide(immediately: true);
  }

  void _hide({bool immediately = false}) {
    _touchTimer?.cancel();
    final shown = _shown;
    if (shown == null) return;
    if (immediately || !shown.mounted || _animation.value == 0) {
      shown._portal.hide();
      _shown = null;
      _animation.value = 0;
    } else {
      _animation.reverse();
    }
  }

  void _forget(_AppTooltipState target) {
    if (_focused == target) _focused = null;
    _leaveHover(target);
    if (_shown == target) _restoreFocus();
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    _touchTimer?.cancel();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onExit: (event) {
      if (event.kind == PointerDeviceKind.mouse) _leaveGroup();
    },
    child: widget.child,
  );
}

class AppTooltip extends StatefulWidget {
  const AppTooltip({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  @override
  State<AppTooltip> createState() => _AppTooltipState();
}

class _AppTooltipState extends State<AppTooltip> {
  final _portal = OverlayPortalController();
  late _AppTooltipGroupState _group;
  bool _pointerActivation = false;
  int _pointerGeneration = 0;

  void _endPointerActivation(PointerEvent _) {
    final int generation = _pointerGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && generation == _pointerGeneration) {
        _pointerActivation = false;
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    final group = _group;
    scheduleMicrotask(() {
      if (group.mounted) group._forget(this);
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final group = _group = context
        .findAncestorStateOfType<_AppTooltipGroupState>()!;
    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portal,
      overlayChildBuilder: (context, layout) {
        final Offset target = MatrixUtils.transformPoint(
          layout.childPaintTransform,
          layout.childSize.center(Offset.zero),
        );
        return IgnorePointer(
          child: ExcludeSemantics(
            child: CustomSingleChildLayout(
              delegate: _TooltipPosition(
                target: target,
                verticalOffset: layout.childSize.height / 2 + AppSpacing.xs,
              ),
              child: FadeTransition(
                opacity: group._animation.drive(
                  CurveTween(curve: AppMotion.out),
                ),
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    color: AppColors.ink,
                    borderRadius: BorderRadius.all(
                      Radius.circular(AppRadius.micro),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: AppSpacing.xs,
                    ),
                    child: Text(
                      widget.message,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: AppColors.onAccent),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
      child: Semantics(
        tooltip: widget.message,
        child: Focus(
          canRequestFocus: false,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.space ||
                    event.logicalKey == LogicalKeyboardKey.escape)) {
              group._dismiss();
            }
            return KeyEventResult.ignored;
          },
          onFocusChange: (focused) => group._focusChanged(
            this,
            focused &&
                !_pointerActivation &&
                FocusManager.instance.highlightMode ==
                    FocusHighlightMode.traditional,
          ),
          child: MouseRegion(
            onEnter: (event) {
              if (event.kind == PointerDeviceKind.mouse) {
                group._enterHover(this);
              }
            },
            onExit: (event) {
              if (event.kind == PointerDeviceKind.mouse) {
                group._leaveHover(this);
              }
            },
            child: Listener(
              onPointerDown: (_) {
                _pointerActivation = true;
                _pointerGeneration++;
                group._dismiss();
              },
              onPointerUp: _endPointerActivation,
              onPointerCancel: _endPointerActivation,
              child: GestureDetector(
                supportedDevices: const {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.stylus,
                },
                onLongPress: () => group._showTouch(this),
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TooltipPosition extends SingleChildLayoutDelegate {
  const _TooltipPosition({required this.target, required this.verticalOffset});

  final Offset target;
  final double verticalOffset;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(
        Size(
          (constraints.maxWidth - AppSpacing.md).clamp(0, 320).toDouble(),
          constraints.maxHeight,
        ),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) => positionDependentBox(
    size: size,
    childSize: childSize,
    target: target,
    preferBelow: true,
    verticalOffset: verticalOffset,
    margin: AppSpacing.sm,
  );

  @override
  bool shouldRelayout(_TooltipPosition oldDelegate) =>
      oldDelegate.target != target ||
      oldDelegate.verticalOffset != verticalOffset;
}
