import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app.dart';

typedef PhotoThumbnail = ({ImageProvider<Object> image, double aspectRatio});

/// Identifies a rendered occurrence, including its surface. Two tiles showing
/// the same bytes on different routes (or in different messages) never pair.
class PhotoOrigin {
  PhotoOrigin(String description) : _tile = GlobalKey(debugLabel: description);

  final GlobalKey _tile;

  PhotoOriginTile? get _widget => _tile.currentWidget as PhotoOriginTile?;

  PhotoThumbnail? get thumbnail {
    final tile = _widget;
    return tile != null && tile.canDisplay() ? tile.thumbnail : null;
  }

  bool get visible {
    if (thumbnail == null) return false;
    final element = _tile.currentContext as Element?;
    final object = element?.renderObject;
    if (object is! RenderBox || !object.attached || !object.hasSize) {
      return false;
    }
    Rect rect = MatrixUtils.transformRect(
      object.getTransformTo(null),
      Offset.zero & object.size,
    );
    RenderObject child = object;
    while (child.parent != null) {
      final RenderObject parent = child.parent!;
      if (parent.describeApproximatePaintClip(child) case final Rect clip) {
        rect = rect.intersect(
          MatrixUtils.transformRect(parent.getTransformTo(null), clip),
        );
        if (rect.isEmpty) return false;
      }
      child = parent;
    }
    return rect.isFinite && !rect.isEmpty;
  }

  Widget destination(BuildContext context, Widget child) {
    final route = ModalRoute.of(context);
    return AnimatedBuilder(
      animation: route?.animation ?? const AlwaysStoppedAnimation(1.0),
      child: child,
      builder: (context, child) {
        if (AppMotion.isReduced(context) || !visible) return child!;
        return Hero(
          tag: this,
          curve: AppMotion.standard,
          createRectTween: _rectTween,
          flightShuttleBuilder: _shuttle,
          child: child!,
        );
      },
    );
  }

  static RectTween _rectTween(Rect? begin, Rect? end) =>
      RectTween(begin: begin, end: end);

  Widget _shuttle(
    BuildContext context,
    Animation<double> animation,
    HeroFlightDirection direction,
    BuildContext from,
    BuildContext to,
  ) {
    final PhotoThumbnail? preview = thumbnail;
    final radius = _widget?.radius ?? BorderRadius.zero;
    if (preview == null) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: animation,
      child: Image(
        key: const Key('photo-hero-flight'),
        image: preview.image,
        fit: BoxFit.fill,
        excludeFromSemantics: true,
      ),
      builder: (context, child) {
        if (AppMotion.isReduced(context) || thumbnail == null) {
          return const SizedBox.shrink();
        }
        return LayoutBuilder(
          builder: (context, constraints) {
            final frame = constraints.biggest;
            const alignment = Alignment.center;
            final ratio = preview.aspectRatio;
            final scaledWidth = frame.height * ratio;
            final coverWidth = scaledWidth > frame.width
                ? scaledWidth
                : frame.width;
            final containWidth = scaledWidth < frame.width
                ? scaledWidth
                : frame.width;
            final t = animation.value;
            final width = coverWidth + (containWidth - coverWidth) * t;
            final height = width / ratio;
            return ClipRRect(
              borderRadius: BorderRadius.lerp(radius, BorderRadius.zero, t)!,
              child: OverflowBox(
                alignment: alignment,
                minWidth: width,
                maxWidth: width,
                minHeight: height,
                maxHeight: height,
                child: child,
              ),
            );
          },
        );
      },
    );
  }
}

class PhotoOriginTile extends StatelessWidget {
  PhotoOriginTile({
    required this.origin,
    required this.thumbnail,
    required this.radius,
    required this.canDisplay,
    required this.child,
  }) : super(key: origin._tile);

  final PhotoOrigin origin;
  final PhotoThumbnail thumbnail;
  final BorderRadius radius;
  final bool Function() canDisplay;
  final Widget child;

  @override
  Widget build(BuildContext context) => HeroMode(
    enabled: !AppMotion.isReduced(context),
    child: Hero(
      tag: origin,
      curve: AppMotion.standard,
      createRectTween: PhotoOrigin._rectTween,
      flightShuttleBuilder: origin._shuttle,
      child: child,
    ),
  );
}

/// The source stays laid out below the image stage so a drag can reveal it.
class PhotoViewerRoute extends PageRouteBuilder<void> {
  PhotoViewerRoute({required bool reduced, required super.pageBuilder})
    : super(
        opaque: false,
        fullscreenDialog: true,
        transitionDuration: reduced ? AppMotion.instant : AppMotion.sharedMedia,
        reverseTransitionDuration: reduced
            ? AppMotion.instant
            : AppMotion.sharedMediaExit,
      );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool reduced = AppMotion.isReduced(context);
    final motion = controller!;
    motion.duration = reduced ? AppMotion.instant : AppMotion.sharedMedia;
    motion.reverseDuration = reduced
        ? AppMotion.instant
        : AppMotion.sharedMediaExit;
    if (reduced && motion.isAnimating) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted &&
            AppMotion.isReduced(context) &&
            motion.isAnimating) {
          motion.value = motion.status == AnimationStatus.reverse ? 0 : 1;
        }
      });
    }
    return FadeTransition(
      opacity: animation.drive(
        CurveTween(curve: reduced ? AppMotion.linear : AppMotion.standard),
      ),
      child: child,
    );
  }
}

class PhotoViewerBackdrop extends StatelessWidget {
  const PhotoViewerBackdrop({
    super.key,
    required this.progress,
    required this.color,
  });

  final ValueListenable<double> progress;
  final Color color;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: progress,
    builder: (context, value, _) =>
        ColoredBox(color: color.withValues(alpha: 1 - 0.82 * value)),
  );
}
