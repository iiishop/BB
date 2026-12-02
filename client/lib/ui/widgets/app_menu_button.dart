import 'dart:async';
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// A flat toolbar menu whose entries can be used as soon as it opens.
class AppMenuButton extends StatefulWidget {
  const AppMenuButton({super.key, required this.icon, required this.actions});

  final IconData icon;
  final List<({String label, VoidCallback? onPressed})> actions;

  @override
  State<AppMenuButton> createState() => _AppMenuButtonState();
}

class _AppMenuButtonState extends State<AppMenuButton>
    with SingleTickerProviderStateMixin {
  final _menu = MenuController();
  final _trigger = FocusNode();
  final _menuFocus = FocusScopeNode(
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );
  late final _animation = AnimationController(vsync: this)
    ..addStatusListener((status) {
      if (status == AnimationStatus.dismissed) {
        scheduleMicrotask(() {
          if (mounted && !_interactive) _finishClose();
        });
      }
    });
  late final _opacity = CurvedAnimation(
    parent: _animation,
    curve: AppMotion.out,
    reverseCurve: AppMotion.out.flipped,
  );
  bool _interactive = false;
  VoidCallback? _hideOverlay;
  LocalHistoryEntry? _history;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animation.duration = AppMotion.duration(context, AppMotion.popoverEnter);
    _animation.reverseDuration = AppMotion.duration(
      context,
      AppMotion.popoverExit,
    );
    if (AppMotion.isReduced(context) && _animation.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !AppMotion.isReduced(context)) return;
        _animation.value = _interactive ? 1 : 0;
      });
    }
  }

  void _open(Offset? _, VoidCallback showOverlay) {
    if (_interactive) return;
    _hideOverlay = null;
    setState(() => _interactive = true);
    if (!_menu.isOpen) showOverlay();
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    if (route != null) {
      final LocalHistoryEntry entry = LocalHistoryEntry(
        impliesAppBarDismissal: false,
        onRemove: () {
          _history = null;
          if (_interactive) _menu.close();
        },
      );
      _history = entry;
      route.addLocalHistoryEntry(entry);
    }
    _animation.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _interactive) _menuFocus.requestFocus();
    });
  }

  void _close(VoidCallback hideOverlay) {
    if (!_interactive) return;
    setState(() => _interactive = false);
    _history?.remove();
    _trigger.requestFocus();
    _hideOverlay = hideOverlay;
    if (_animation.isDismissed) {
      _finishClose();
    } else {
      _animation.reverse();
    }
  }

  void _finishClose() {
    final VoidCallback? hide = _hideOverlay;
    _hideOverlay = null;
    hide?.call();
  }

  @override
  void dispose() {
    _interactive = false;
    _history?.remove();
    _opacity.dispose();
    _animation.dispose();
    _trigger.dispose();
    _menuFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RawMenuAnchor(
    controller: _menu,
    childFocusNode: _trigger,
    consumeOutsideTaps: _interactive,
    onOpenRequested: _open,
    onCloseRequested: _close,
    overlayBuilder: (context, info) {
      final TextStyle? textStyle = Theme.of(context).textTheme.bodyMedium;
      final int firstEnabled = widget.actions.indexWhere(
        (entry) => entry.onPressed != null,
      );
      return CustomSingleChildLayout(
        delegate: _MenuPosition(info.anchorRect),
        child: FadeTransition(
          opacity: _opacity,
          alwaysIncludeSemantics: true,
          child: ExcludeSemantics(
            excluding: !_interactive,
            child: IgnorePointer(
              ignoring: !_interactive,
              child: TapRegion(
                groupId: info.tapRegionGroupId,
                onTapOutside: (_) => _menu.close(),
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape):
                        _menu.close,
                  },
                  child: FocusScope(
                    node: _menuFocus,
                    descendantsAreFocusable: _interactive,
                    autofocus: _interactive,
                    child: Semantics(
                      role: SemanticsRole.menu,
                      explicitChildNodes: true,
                      child: Material(
                        color: AppColors.surface,
                        elevation: 2,
                        borderRadius: BorderRadius.circular(AppRadius.media),
                        clipBehavior: Clip.antiAlias,
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(
                            vertical: AppSpacing.xs,
                          ),
                          child: IntrinsicWidth(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final (index, action)
                                    in widget.actions.indexed)
                                  MenuItemButton(
                                    autofocus: index == firstEnabled,
                                    closeOnActivate: false,
                                    onPressed: action.onPressed == null
                                        ? null
                                        : () {
                                            _menu.close();
                                            action.onPressed!();
                                          },
                                    style: Theme.of(context)
                                        .textButtonTheme
                                        .style
                                        ?.copyWith(
                                          alignment:
                                              AlignmentDirectional.centerStart,
                                          textStyle: WidgetStatePropertyAll(
                                            textStyle,
                                          ),
                                          shape: const WidgetStatePropertyAll(
                                            RoundedRectangleBorder(),
                                          ),
                                        ),
                                    child: Text(action.label),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
    child: Semantics(
      expanded: _interactive,
      child: IconButton(
        focusNode: _trigger,
        onPressed: () => _interactive ? _menu.close() : _menu.open(),
        icon: Icon(widget.icon),
      ),
    ),
  );
}

class _MenuPosition extends SingleChildLayoutDelegate {
  const _MenuPosition(this.anchor);

  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final double maxWidth = (constraints.maxWidth - AppSpacing.md)
        .clamp(0, 320)
        .toDouble();
    final double maxHeight = (constraints.maxHeight - AppSpacing.md)
        .clamp(0, double.infinity)
        .toDouble();
    return BoxConstraints(
      minWidth: maxWidth.clamp(0, 160),
      maxWidth: maxWidth,
      maxHeight: maxHeight,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) => positionDependentBox(
    size: size,
    childSize: childSize,
    target: anchor.center,
    verticalOffset: anchor.height / 2 + AppSpacing.xs,
    preferBelow: true,
    margin: AppSpacing.sm,
  );

  @override
  bool shouldRelayout(_MenuPosition oldDelegate) =>
      anchor != oldDelegate.anchor;
}
