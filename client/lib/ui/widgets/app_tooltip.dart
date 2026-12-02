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

  _AppTooltipState? _requested;
  _AppTooltipState? _shown;
  Timer? _timer;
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
        _animation.value = _requested == null ? 0 : 1;
      });
    }
  }

  void _request(
    _AppTooltipState target, {
    bool hover = false,
    bool touch = false,
  }) {
    _requested = target;
    _timer?.cancel();
    void show() {
      if (!mounted || _requested != target || !target.mounted) return;
      final bool handoff = hover && _browsing && _shown != target;
      _browsing = hover;
      if (_shown != target) _shown?._portal.hide();
      _shown = target;
      target._portal.show();
      if (handoff || AppMotion.isReduced(context)) {
        _animation.value = 1;
      } else {
        _animation.forward();
      }
      if (touch) _timer = Timer(_touchHold, _clear);
    }

    if (hover && !_browsing) {
      _timer = Timer(_hoverDelay, show);
    } else {
      show();
    }
  }

  void _leave(_AppTooltipState target) {
    if (_requested == target) _clear(keepBrowsing: true);
  }

  void _clear({bool keepBrowsing = false}) {
    _timer?.cancel();
    _requested = null;
    if (!keepBrowsing) _browsing = false;
    if (_shown != null) {
      if (!keepBrowsing || _animation.value == 0) {
        _shown?._portal.hide();
        _shown = null;
        _animation.value = 0;
      } else {
        _animation.reverse();
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      MouseRegion(onExit: (_) => _clear(), child: widget.child);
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
  Widget build(BuildContext context) {
    final _AppTooltipGroupState group = context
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
              group._clear();
            }
            return KeyEventResult.ignored;
          },
          onFocusChange: (focused) {
            if (focused &&
                !_pointerActivation &&
                FocusManager.instance.highlightMode ==
                    FocusHighlightMode.traditional) {
              group._request(this);
            } else {
              group._leave(this);
            }
          },
          child: MouseRegion(
            onEnter: (event) {
              if (event.kind == PointerDeviceKind.mouse) {
                group._request(this, hover: true);
              }
            },
            onExit: (_) => group._leave(this),
            child: Listener(
              onPointerDown: (_) {
                _pointerActivation = true;
                _pointerGeneration++;
                group._clear();
              },
              onPointerUp: _endPointerActivation,
              onPointerCancel: _endPointerActivation,
              child: GestureDetector(
                supportedDevices: const {
                  PointerDeviceKind.touch,
                  PointerDeviceKind.stylus,
                },
                onLongPress: () => group._request(this, touch: true),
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
