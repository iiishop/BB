import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';

import '../../app.dart';

Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  final NavigatorState navigator = Navigator.of(context, rootNavigator: true);
  return navigator.push(
    _AppDialogRoute<T>(
      context: context,
      builder: builder,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierDismissible: barrierDismissible,
      reduced: AppMotion.isReduced(context),
    ),
  );
}

class _AppDialogRoute<T> extends DialogRoute<T> {
  _AppDialogRoute({
    required super.context,
    required super.builder,
    required super.themes,
    required super.barrierDismissible,
    required bool reduced,
  }) : super(
         barrierColor: AppColors.ink.withValues(alpha: 0.36),
         traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
         animationStyle: AnimationStyle(
           duration: reduced ? AppMotion.instant : AppMotion.dialogEnter,
           curve: AppMotion.out,
           reverseCurve: AppMotion.out.flipped,
         ),
       );

  @override
  Duration get reverseTransitionDuration =>
      transitionDuration == AppMotion.instant
      ? AppMotion.instant
      : AppMotion.dialogExit;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => _RouteMotion(
    controller: controller!,
    enter: AppMotion.dialogEnter,
    exit: AppMotion.dialogExit,
    child: super.buildTransitions(
      context,
      animation,
      secondaryAnimation,
      ScaleTransition(
        scale: animation
            .drive(CurveTween(curve: AppMotion.out))
            .drive(Tween(begin: AppMotion.dialogScale, end: 1)),
        child: child,
      ),
    ),
  );
}

/// Retains Material sheet drag, return, focus and result handling.
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool? showDragHandle,
  bool enableDrag = true,
  bool isDismissible = true,
  Color? backgroundColor,
  ShapeBorder? shape,
  BoxConstraints? constraints,
}) {
  final NavigatorState navigator = Navigator.of(context);
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  return navigator.push(
    _AppSheetRoute<T>(
      builder: builder,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      barrierLabel: localizations.scrimLabel,
      barrierOnTapHint: localizations.scrimOnTapHint(
        localizations.bottomSheetLabel,
      ),
      isScrollControlled: isScrollControlled,
      showDragHandle: showDragHandle,
      enableDrag: enableDrag,
      isDismissible: isDismissible,
      backgroundColor: backgroundColor,
      shape: shape,
      constraints: constraints,
      reduced: AppMotion.isReduced(context),
    ),
  );
}

class _AppSheetRoute<T> extends ModalBottomSheetRoute<T> {
  _AppSheetRoute({
    required super.builder,
    required super.capturedThemes,
    required super.barrierLabel,
    required super.barrierOnTapHint,
    required super.isScrollControlled,
    required super.showDragHandle,
    required super.enableDrag,
    required super.isDismissible,
    super.backgroundColor,
    super.shape,
    super.constraints,
    required bool reduced,
  }) : super(
         modalBarrierColor: AppColors.ink.withValues(alpha: 0.36),
         sheetAnimationStyle: AnimationStyle(
           duration: reduced ? AppMotion.instant : AppMotion.sheetEnter,
           reverseDuration: reduced ? AppMotion.instant : AppMotion.sheetExit,
           curve: AppMotion.drawer,
           reverseCurve: AppMotion.drawer.flipped,
         ),
       );

  @override
  Curve get barrierCurve => AppMotion.drawer;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => _RouteMotion(
    controller: controller!,
    enter: AppMotion.sheetEnter,
    exit: AppMotion.sheetExit,
    child: super.buildTransitions(
      context,
      animation,
      secondaryAnimation,
      child,
    ),
  );
}

/// Settles an in-flight route if the system motion preference changes.
class _RouteMotion extends StatefulWidget {
  const _RouteMotion({
    required this.controller,
    required this.enter,
    required this.exit,
    required this.child,
  });

  final AnimationController controller;
  final Duration enter;
  final Duration exit;
  final Widget child;

  @override
  State<_RouteMotion> createState() => _RouteMotionState();
}

class _RouteMotionState extends State<_RouteMotion> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduced = AppMotion.isReduced(context);
    final AnimationController controller = widget.controller;
    controller.duration = AppMotion.duration(context, widget.enter);
    controller.reverseDuration = AppMotion.duration(context, widget.exit);
    if (reduced && controller.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !AppMotion.isReduced(context) ||
            !controller.isAnimating) {
          return;
        }
        controller.value = controller.status == AnimationStatus.reverse ? 0 : 1;
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

final _toastStacks = Expando<_AppToastStack>();

/// Brief, non-modal feedback. Actions that require a response stay with their
/// owning dialog or snackbar.
void showAppToast(
  BuildContext context,
  String message, {
  Duration duration = const Duration(seconds: 3),
}) {
  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  final stack = _toastStacks[overlay] ??= _AppToastStack(overlay);
  final scaffold = Scaffold.maybeOf(context);
  final rootScaffold = context.findRootAncestorStateOfType<ScaffoldState>();
  stack.show(
    _ToastNotice(
      message,
      duration,
      ModalRoute.of(context),
      hasBottomBar:
          scaffold?.widget.bottomNavigationBar != null ||
          rootScaffold?.widget.bottomNavigationBar != null,
    ),
  );
}

class _ToastNotice {
  _ToastNotice(
    this.message,
    this.duration,
    this.route, {
    required this.hasBottomBar,
  });

  final String message;
  final Duration duration;
  final ModalRoute<dynamic>? route;
  final bool hasBottomBar;
  bool closing = false;
}

class _AppToastStack {
  _AppToastStack(this.overlay);

  final OverlayState overlay;
  final List<_ToastNotice> _notices = [];
  OverlayEntry? _entry;

  void show(_ToastNotice notice) {
    _notices.removeWhere(
      (old) => old.message == notice.message && old.route == notice.route,
    );
    if (_notices.length == 3) _notices.removeAt(0);
    _notices.add(notice);
    unawaited(notice.route?.completed.then((_) => _remove(notice)));
    if (_entry case final entry?) {
      entry.markNeedsBuild();
    } else {
      _entry = OverlayEntry(builder: _build);
      overlay.insert(_entry!);
    }
  }

  void _remove(_ToastNotice notice) {
    if (!_notices.remove(notice)) return;
    if (_notices.isEmpty) {
      _entry?.remove();
      _entry?.dispose();
      _entry = null;
    } else {
      _entry?.markNeedsBuild();
    }
  }

  Widget _build(BuildContext context) => Positioned(
    left: AppSpacing.md,
    right: AppSpacing.md,
    bottom:
        math.max(
          MediaQuery.viewInsetsOf(context).bottom,
          _notices.any((notice) => notice.hasBottomBar) ? AppSpacing.xxxl : 0.0,
        ) +
        AppSpacing.sm,
    child: SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 400,
            maxHeight: MediaQuery.sizeOf(context).height * 0.45,
          ),
          child: SingleChildScrollView(
            reverse: true,
            primary: false,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.all(AppSpacing.xs),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final notice in _notices)
                  _AppToast(
                    key: ObjectKey(notice),
                    notice: notice,
                    isLatest: () => identical(
                      notice,
                      _notices.reversed
                          .where((item) => !item.closing)
                          .firstOrNull,
                    ),
                    onDismiss: () => _remove(notice),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _AppToast extends StatefulWidget {
  const _AppToast({
    super.key,
    required this.notice,
    required this.isLatest,
    required this.onDismiss,
  });

  final _ToastNotice notice;
  final bool Function() isLatest;
  final VoidCallback onDismiss;

  @override
  State<_AppToast> createState() => _AppToastState();
}

class _AppToastState extends State<_AppToast> with TickerProviderStateMixin {
  late final AnimationController _lifetime = AnimationController(
    vsync: this,
    duration: widget.notice.duration,
    animationBehavior: AnimationBehavior.preserve,
  );
  late final AnimationController _motion = AnimationController.unbounded(
    vsync: this,
    value: 1,
  );
  late final FocusManager _focusManager = FocusManager.instance;
  bool _hover = false;
  bool _focused = false;
  bool _dragging = false;
  bool get _exiting => widget.notice.closing;
  bool? _horizontal;
  Offset _drag = Offset.zero;
  Offset _from = Offset.zero;
  Offset _to = Offset.zero;
  double _opacityFrom = 0;
  double _opacityTo = 1;
  bool _reduced = false;
  bool _initialized = false;

  double get _progress => _motion.value.clamp(0.0, 1.0);
  Offset get _position => Offset.lerp(_from, _to, _progress)!;
  double get _opacity => _opacityFrom + (_opacityTo - _opacityFrom) * _progress;

  @override
  void initState() {
    super.initState();
    _focusManager.addEarlyKeyEventHandler(_onKey);
    _lifetime.addStatusListener((status) {
      if (status == AnimationStatus.completed) _dismiss();
    });
    _lifetime.forward();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = AppMotion.isReduced(context);
    if (!_initialized) {
      _initialized = true;
      _from = reduced ? Offset.zero : const Offset(0, AppMotion.localOffset);
      _motion.value = 0;
      _motion.animateTo(
        1,
        duration: reduced ? AppMotion.reducedFade : AppMotion.micro,
        curve: reduced ? AppMotion.linear : AppMotion.standard,
      );
    } else if (reduced && !_reduced && _motion.isAnimating) {
      _motion.value = 1;
      if (_exiting) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onDismiss();
        });
      }
    }
    _reduced = reduced;
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (widget.isLatest() &&
        !_exiting &&
        (widget.notice.route?.isCurrent ?? true) &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _dismiss();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _setLifetime() {
    if (_exiting || _hover || _focused || _dragging) {
      _lifetime.stop();
    } else {
      _lifetime.forward();
    }
  }

  void _dragStart(DragStartDetails details) {
    _motion.stop();
    _drag = _position;
    _horizontal = null;
    _dragging = true;
    _setLifetime();
  }

  void _dragUpdate(DragUpdateDetails details) {
    _horizontal ??= details.delta.dx.abs() >= details.delta.dy.abs();
    _drag += _horizontal!
        ? Offset(details.delta.dx, 0)
        : Offset(0, details.delta.dy);
    if (!_horizontal! && _drag.dy > 0) _drag = Offset.zero;
    final width = context.size?.width ?? 400;
    setState(() {
      _from = _to = _drag;
      _opacityFrom = _opacityTo =
          1 - (_drag.distance / (width * 0.65)).clamp(0.0, 0.65);
    });
  }

  void _dragEnd(DragEndDetails details) {
    final speed = details.velocity.pixelsPerSecond;
    final width = context.size?.width ?? 400;
    if (_horizontal == true &&
        (_drag.dx.abs() > width * 0.42 ||
            (_drag.dx.abs() > AppSpacing.md &&
                _drag.dx * speed.dx.sign > 0 &&
                speed.dx.abs() > 750))) {
      _dismiss(
        target: Offset(width * _drag.dx.sign, 0),
        velocity: Offset(speed.dx, 0),
      );
    } else if (_horizontal == false &&
        (_drag.dy < -AppSpacing.xxxl ||
            (_drag.dy < -AppSpacing.md && speed.dy < -650))) {
      _dismiss(
        target: Offset(0, -math.max(context.size?.height ?? 0.0, 160.0)),
        velocity: Offset(0, speed.dy),
      );
    } else {
      _restore(_horizontal == true ? Offset(speed.dx, 0) : Offset(0, speed.dy));
    }
  }

  void _restore([Offset velocity = Offset.zero]) {
    if (!_dragging || _exiting) return;
    _dragging = false;
    _animate(Offset.zero, 1, velocity);
    _setLifetime();
  }

  void _dismiss({Offset target = Offset.zero, Offset velocity = Offset.zero}) {
    if (_exiting) return;
    setState(() => widget.notice.closing = true);
    _setLifetime();
    _animate(target, 0, velocity).then((_) {
      if (mounted) widget.onDismiss();
    });
  }

  TickerFuture _animate(Offset target, double opacity, Offset velocity) {
    final start = _position;
    final startOpacity = _opacity;
    final delta = target - start;
    setState(() {
      _from = _reduced ? Offset.zero : start;
      _to = _reduced ? Offset.zero : target;
      _opacityFrom = startOpacity;
      _opacityTo = opacity;
      _motion.value = 0;
    });
    if (_reduced || delta.distanceSquared < 1) {
      return _motion.animateTo(
        1,
        duration: _reduced ? AppMotion.reducedFade : AppMotion.pressOut,
        curve: AppMotion.linear,
      );
    }
    final speed =
        (velocity.dx * delta.dx + velocity.dy * delta.dy) /
        delta.distanceSquared;
    return _motion.animateWith(
      ScrollSpringSimulation(
        AppMotion.springSettle,
        0,
        1,
        speed.clamp(-8, 18),
        tolerance: const Tolerance(distance: 0.002, velocity: 0.025),
      ),
    );
  }

  @override
  void dispose() {
    _focusManager.removeEarlyKeyEventHandler(_onKey);
    _lifetime.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final card = Material(
      color: AppColors.paper,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.brand),
        side: const BorderSide(color: AppColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.md),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.notice.message,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  onPressed: _dismiss,
                  tooltip: '关闭提示',
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
          ExcludeSemantics(
            child: AnimatedBuilder(
              animation: _lifetime,
              builder: (context, _) => LinearProgressIndicator(
                value: 1 - _lifetime.value,
                minHeight: 2,
                backgroundColor: AppColors.accentSoft,
                color: AppColors.accent,
              ),
            ),
          ),
        ],
      ),
    );
    return AnimatedBuilder(
      animation: _motion,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.xs),
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.brand),
            boxShadow: const [
              BoxShadow(
                color: Color(0x1A000000),
                blurRadius: 16,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: card,
        ),
      ),
      builder: (context, child) => Align(
        alignment: Alignment.bottomCenter,
        heightFactor: _exiting && !_reduced ? 1 - _progress : 1,
        child: Transform.translate(
          offset: _position,
          child: Opacity(
            opacity: _opacity,
            child: IgnorePointer(
              ignoring: _exiting,
              child: ExcludeSemantics(
                excluding: _exiting,
                child: Semantics(
                  liveRegion: true,
                  child: MouseRegion(
                    onEnter: (_) {
                      _hover = true;
                      _setLifetime();
                    },
                    onExit: (_) {
                      _hover = false;
                      _setLifetime();
                    },
                    child: Focus(
                      canRequestFocus: false,
                      onFocusChange: (focused) {
                        _focused = focused;
                        _setLifetime();
                      },
                      child: GestureDetector(
                        onPanStart: _dragStart,
                        onPanUpdate: _dragUpdate,
                        onPanEnd: _dragEnd,
                        onPanCancel: _restore,
                        child: child,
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
  }
}
