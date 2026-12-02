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
