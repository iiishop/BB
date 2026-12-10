/// Paging layer shared by the chat and Space viewers.
///
/// It exists because `PageView` and `InteractiveViewer` fight over horizontal
/// drags: without pausing the pager while a picture is zoomed, a two-finger
/// pinch is read as a page swipe on the first finger. That rule, the desktop
/// arrows, the arrow-key paging and Escape-to-close are identical on both
/// surfaces, so they live here once.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';

/// Element keys for one viewer instance.
///
/// The prefix keeps two viewers mounted in the same app (and their tests) from
/// colliding while leaving each surface's established key strings unchanged.
class PhotoViewerKeys {
  const PhotoViewerKeys(this.prefix);

  final String prefix;

  Key get pages => Key('$prefix-pages');
  Key get close => Key('$prefix-close');
  Key get save => Key('$prefix-save');
  Key get index => Key('$prefix-index');
  Key get status => Key('$prefix-status');
  Key get original => Key('$prefix-original');
  Key get originalProgress => Key('$prefix-original-progress');
  Key get previewRetry => Key('$prefix-preview-retry');
  Key get previous => Key('$prefix-previous');
  Key get next => Key('$prefix-next');
}

/// Paging request produced by the arrow keys.
///
/// Arrow keys are declared as shortcuts instead of being read in
/// [Focus.onKeyEvent]: `WidgetsApp` binds them to `DirectionalFocusIntent` above
/// the page, so a listener on this node never sees them and the keys travel
/// focus instead of paging. A shortcut closer to the focused node wins.
class _StepIntent extends Intent {
  const _StepIntent(this.delta);

  final int delta;
}

/// Callbacks a page gets from the pager.
///
/// The page owns gestures (the scale recognizer is closest to the pixels and
/// wins a single finger), so it relays swipes up here; [onZoom] is for the
/// caller's own chrome (the chat viewer keeps a downward-drag-to-close gesture
/// that must not fire while a picture is zoomed).
class PhotoPagerHandlers {
  const PhotoPagerHandlers({
    required this.onZoom,
    required this.onPanDelta,
    required this.onPanEnd,
  });

  final ValueChanged<bool> onZoom;
  final ValueChanged<Offset> onPanDelta;
  final VoidCallback onPanEnd;
}

typedef PhotoPageBuilder = Widget Function(
  BuildContext context,
  int index,
  PhotoPagerHandlers handlers,
);

class PhotoPager extends StatefulWidget {
  const PhotoPager({
    super.key,
    required this.controller,
    required this.initialIndex,
    required this.itemCount,
    required this.itemBuilder,
    required this.keys,
    this.onPageChanged,
    this.onDismiss,
    this.dragProgress,
    this.desktopArrows = true,
  });

  final PageController controller;
  final int initialIndex;
  final int itemCount;

  /// Builds one page and hands it the pager callbacks.
  final PhotoPageBuilder itemBuilder;

  final PhotoViewerKeys keys;

  /// Fired after the pager settles on a new page.
  final ValueChanged<int>? onPageChanged;

  /// Handles Escape and a committed downward pull on an unzoomed photo.
  final Future<bool> Function()? onDismiss;

  /// The same normalized pull drives the surrounding backdrop and photo scale.
  final ValueNotifier<double>? dragProgress;

  /// Desktop-only chevrons; mobile stays swipe-only because a persistent arrow
  /// would sit on the photo with no hover to reveal it.
  final bool desktopArrows;

  static bool desktopOf(BuildContext context) {
    final TargetPlatform platform = Theme.of(context).platform;
    return platform == TargetPlatform.windows ||
        platform == TargetPlatform.linux ||
        platform == TargetPlatform.macOS;
  }

  @override
  State<PhotoPager> createState() => _PhotoPagerState();
}

class _PhotoPagerState extends State<PhotoPager>
    with SingleTickerProviderStateMixin {
  late int _index;

  /// Where the current swipe started: pixel offset and page. Snapping compares
  /// against these so a half-page drag returns to where it began.
  double _dragStartPixels = 0;
  int _dragStartPage = 0;
  bool _dragging = false;
  int? _targetPage;
  int? _pointer;
  VelocityTracker? _tracker;
  Offset _releaseVelocity = Offset.zero;
  Axis? _photoAxis;
  bool _dismissRequested = false;
  bool _pulling = false;
  double _pullThreshold = 160;
  late final AnimationController _pull = AnimationController.unbounded(
    vsync: this,
    animationBehavior: AnimationBehavior.preserve,
  )..addListener(_publishPull);

  double get _pullProgress => (_pull.value / _pullThreshold).clamp(0.0, 1.0);

  void _publishPull() {
    widget.dragProgress?.value = _pullProgress;
  }

  @override
  void dispose() {
    _pull.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _index = widget.itemCount == 0
        ? 0
        : widget.initialIndex.clamp(0, widget.itemCount - 1);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.isReduced(context)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !AppMotion.isReduced(context)) return;
        if (_targetPage case final target?) _goToPage(target, immediate: true);
        if (_pull.isAnimating) _pull.value = 0;
      });
    }
  }

  @override
  void didUpdateWidget(covariant PhotoPager oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.itemCount != widget.itemCount) {
      _targetPage = null;
      _dragging = false;
    }
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_pointer != null) {
      _cancelDrag();
      return;
    }
    _pointer = event.pointer;
    _releaseVelocity = Offset.zero;
    if (!_dismissRequested) _pull.stop();
    _tracker = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.position);
    if (_targetPage != null && widget.controller.hasClients) {
      final position =
          widget.controller.position as ScrollPositionWithSingleContext;
      position.goIdle();
    }
  }

  void _onPointerUp(PointerEvent event) {
    if (_pointer != event.pointer) return;
    _releaseVelocity = _tracker?.getVelocity().pixelsPerSecond ?? Offset.zero;
    _pointer = null;
    _tracker = null;
    // The gesture recognizer handles release after the raw pointer event.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pointer != null) return;
      if (!_dismissRequested &&
          !_pulling &&
          !_pull.isAnimating &&
          _pull.value > 0) {
        _restorePull();
      }
      final int? target = _targetPage;
      if (target != null &&
          _pointer == null &&
          !_dragging &&
          widget.controller.hasClients &&
          !widget.controller.position.isScrollingNotifier.value) {
        _goToPage(target);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _cancelDrag() {
    _photoAxis = null;
    if (_pulling || (_pull.value > 0 && !_dismissRequested)) {
      _pulling = false;
      _restorePull();
    }
    if (_dragging) {
      _dragging = false;
      _goToPage(_dragStartPage);
    }
  }

  /// Single-finger swipe relayed by a page. The `PageView` keeps
  /// `NeverScrollableScrollPhysics` because a page's scale recognizer wins that
  /// arena, so this is the only thing that moves pages by finger.
  void _onHorizontalDelta(Offset delta) {
    final PageController controller = widget.controller;
    if (!controller.hasClients || delta.dx == 0) {
      return;
    }
    final ScrollPosition position = controller.position;
    final double viewport = position.viewportDimension;
    if (viewport <= 0) {
      return;
    }
    if (!_dragging) {
      _dragging = true;
      _targetPage = null;
      _dragStartPixels = position.pixels;
      _dragStartPage = (position.pixels / viewport).round();
    }
    controller.jumpTo(
      (position.pixels - delta.dx).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  /// Snaps after a swipe: a quarter of a page is enough to advance, anything
  /// less returns to the page the swipe started on.
  void _onPanEnd() {
    if (!_dragging) {
      return;
    }
    _dragging = false;
    final PageController controller = widget.controller;
    if (!controller.hasClients) {
      return;
    }
    final double viewport = controller.position.viewportDimension;
    if (viewport <= 0) {
      return;
    }
    final double moved =
        (controller.position.pixels - _dragStartPixels) / viewport;
    int target = _dragStartPage;
    if (moved > 0.25) {
      target += 1;
    } else if (moved < -0.25) {
      target -= 1;
    }
    _goToPage(target, velocity: -_releaseVelocity.dx);
  }

  void _onPhotoDelta(Offset delta) {
    if (_dismissRequested || delta == Offset.zero) return;
    _photoAxis ??= _pull.value > 0 || delta.dy.abs() > delta.dx.abs()
        ? Axis.vertical
        : Axis.horizontal;
    if (_photoAxis == Axis.horizontal) {
      _onHorizontalDelta(delta);
    } else if (widget.onDismiss != null) {
      final height = context.size?.height ?? 600.0;
      _pullThreshold = (height * 0.29).clamp(96.0, 180.0);
      _pulling = true;
      _pull.value = (_pull.value + delta.dy).clamp(0.0, height);
    }
  }

  void _onPhotoEnd() {
    final Axis? axis = _photoAxis;
    _photoAxis = null;
    if (axis == Axis.horizontal) {
      _onPanEnd();
      return;
    }
    if (!_pulling) return;
    _pulling = false;
    final double velocity = _releaseVelocity.dy;
    if ((_pull.value >= _pullThreshold && velocity > -450) ||
        (_pull.value >= AppSpacing.xl && velocity >= 850)) {
      _dismissRequested = true;
      unawaited(
        widget.onDismiss!().then((dismissed) {
          if (mounted && !dismissed) {
            _dismissRequested = false;
            _restorePull();
          }
        }),
      );
    } else {
      _restorePull(velocity);
    }
  }

  void _restorePull([double velocity = 0]) {
    if (_pull.value <= 0 || AppMotion.isReduced(context)) {
      _pull.value = 0;
      return;
    }
    _pull.animateWith(
      ScrollSpringSimulation(
        AppMotion.springSettle,
        _pull.value,
        0,
        velocity.clamp(-_pull.value * 18, _pull.value * 4),
        tolerance: const Tolerance(distance: 0.5, velocity: 5),
      ),
    );
  }

  void _goToPage(int target, {bool immediate = false, double velocity = 0}) {
    final PageController controller = widget.controller;
    if (!controller.hasClients || widget.itemCount == 0) return;
    final int next = target.clamp(0, widget.itemCount - 1);
    final position = controller.position as ScrollPositionWithSingleContext;
    if (immediate || AppMotion.isReduced(context) || controller.page == next) {
      _targetPage = null;
      controller.jumpToPage(next);
      return;
    }
    final double pixels = position.pixels;
    final double destination =
        pixels +
        (next - controller.page!) *
            position.viewportDimension *
            controller.viewportFraction;
    final double limit = (destination - pixels).abs() * 18;
    _targetPage = next;
    position.beginActivity(
      BallisticScrollActivity(
        position,
        ScrollSpringSimulation(
          AppMotion.springSettle,
          pixels,
          destination,
          velocity.clamp(-limit, limit),
          tolerance: position.physics.toleranceFor(position),
        ),
        position.context.vsync,
        false,
      ),
    );
  }

  void _step(int delta, {bool keyboard = false}) {
    if (widget.itemCount == 0 || _dismissRequested) return;
    if (_pull.value > 0) _restorePull();
    final int index = _targetPage ?? _index;
    final int next = (index + delta).clamp(0, widget.itemCount - 1);
    if (next == index) return;
    _dragging = false;
    _goToPage(next, immediate: keyboard);
  }

  Widget _pagingArrow({
    required Key key,
    required int delta,
    required IconData icon,
    required String tooltip,
    required Alignment alignment,
  }) {
    return Align(
      alignment: alignment,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
        child: IconButton(
          key: key,
          onPressed: () => _step(delta),
          tooltip: tooltip,
          style: IconButton.styleFrom(
            backgroundColor: Colors.black54,
            foregroundColor: Colors.white,
            minimumSize: const Size(48, 48),
          ),
          icon: Icon(icon, size: 32),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool arrows = widget.desktopArrows && PhotoPager.desktopOf(context);
    final dismiss = widget.onDismiss;
    return Shortcuts(
      shortcuts: <ShortcutActivator, Intent>{
        const SingleActivator(LogicalKeyboardKey.arrowLeft): const _StepIntent(
          -1,
        ),
        const SingleActivator(LogicalKeyboardKey.arrowRight): const _StepIntent(
          1,
        ),
        // Escape only closes where the caller gave a dismiss action.
        if (dismiss != null)
          const SingleActivator(LogicalKeyboardKey.escape):
              const DismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _StepIntent: CallbackAction<_StepIntent>(
            onInvoke: (_StepIntent intent) {
              _step(intent.delta, keyboard: true);
              return null;
            },
          ),
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) {
              unawaited(dismiss?.call());
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: Listener(
            onPointerDown: _onPointerDown,
            onPointerMove: (event) {
              if (_pointer == event.pointer) {
                _tracker?.addPosition(event.timeStamp, event.position);
              }
            },
            onPointerUp: _onPointerUp,
            onPointerCancel: (event) {
              _cancelDrag();
              _onPointerUp(event);
            },
            child: GestureDetector(
              // Fallback for pages that carry no gesture layer of their own (a
              // video page). On an image page the scale recognizer is nearer the
              // pixels and wins the arena, so this never fires there.
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (DragUpdateDetails details) =>
                  _onHorizontalDelta(Offset(details.delta.dx, 0)),
              onHorizontalDragEnd: (DragEndDetails details) {
                _releaseVelocity = details.velocity.pixelsPerSecond;
                _onPanEnd();
              },
              onHorizontalDragCancel: _cancelDrag,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  AnimatedBuilder(
                    animation: _pull,
                    builder: (context, child) => Transform.translate(
                      key: const Key('photo-viewer-pull'),
                      offset: Offset(0, _pull.value < 0 ? 0 : _pull.value),
                      child: Transform.scale(
                        scale: AppMotion.isReduced(context)
                            ? 1
                            : 1 - 0.24 * _pullProgress,
                        child: child,
                      ),
                    ),
                    child: NotificationListener<ScrollEndNotification>(
                      onNotification: (notification) {
                        final int? target = _targetPage;
                        if (notification.depth == 0 &&
                            target != null &&
                            widget.controller.hasClients &&
                            ((widget.controller.page ?? target) - target)
                                    .abs() <
                                0.001) {
                          _targetPage = null;
                        }
                        return false;
                      },
                      child: PageView.builder(
                        key: widget.keys.pages,
                        controller: widget.controller,
                        // Pages drive paging themselves (single-finger swipes are
                        // relayed by the page's scale recognizer), so the view never
                        // scrolls on its own.
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: widget.itemCount,
                        onPageChanged: (int value) {
                          setState(() => _index = value);
                          widget.onPageChanged?.call(value);
                        },
                        itemBuilder: (BuildContext context, int index) {
                          return widget.itemBuilder(
                            context,
                            index,
                            PhotoPagerHandlers(
                              onZoom: (bool zoomed) {
                                if (zoomed) _cancelDrag();
                              },
                              onPanDelta: _onPhotoDelta,
                              onPanEnd: _onPhotoEnd,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  if (arrows && _index > 0)
                    _pagingArrow(
                      key: widget.keys.previous,
                      delta: -1,
                      icon: Icons.chevron_left_rounded,
                      tooltip: '上一张',
                      alignment: Alignment.centerLeft,
                    ),
                  if (arrows && _index < widget.itemCount - 1)
                    _pagingArrow(
                      key: widget.keys.next,
                      delta: 1,
                      icon: Icons.chevron_right_rounded,
                      tooltip: '下一张',
                      alignment: Alignment.centerRight,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
