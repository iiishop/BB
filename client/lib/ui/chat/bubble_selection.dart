import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../widgets/app_copy_button.dart';
import '../widgets/app_overlays.dart';
import 'bubble_text.dart';
import 'chat_markdown.dart';

class BubbleSelection extends StatefulWidget {
  const BubbleSelection({
    super.key,
    required this.child,
    required this.menuOpen,
    required this.openMenu,
    required this.body,
  });
  final Widget child;
  final bool menuOpen;
  final ValueChanged<Offset> openMenu;
  final String body;

  @override
  State<BubbleSelection> createState() => BubbleSelectionState();
}

class BubbleSelectionState extends State<BubbleSelection>
    with WidgetsBindingObserver {
  final _portal = OverlayPortalController();
  final _focus = FocusNode(skipTraversal: true);
  final _feedback = AppCopyFeedback();
  BubbleDocument? _doc;
  ScrollPosition? _scroll;
  Timer? _menuTimer, _autoScroll;
  int _fixed = 0, _moving = 0;
  bool _touch = false, _dragging = false, _copying = false;
  Offset _origin = Offset.zero, _point = Offset.zero, _adjust = Offset.zero;
  int get _start => math.min(_fixed, _moving);
  int get _end => math.max(_fixed, _moving);
  bool get _holding => _menuTimer?.isActive ?? false;

  @override
  void didUpdateWidget(BubbleSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.body != oldWidget.body) clear();
    if (widget.menuOpen) _stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) clear();
  }

  void _stop() {
    _menuTimer?.cancel();
    _autoScroll?.cancel();
    _autoScroll = null;
    _dragging = false;
  }

  void clear() {
    if (_doc == null) return;
    _stop();
    _doc = null;
    _scroll?.removeListener(_scrolled);
    _scroll = null;
    WidgetsBinding.instance.removeObserver(this);
    _feedback.reset();
    _copying = false;
    if (_portal.isShowing) _portal.hide();
  }

  @override
  void dispose() {
    clear();
    _focus.dispose();
    _feedback.dispose();
    super.dispose();
  }

  void _scrolled() {
    if (!_dragging) clear();
  }

  void _begin(BubbleDocument document, TextRange range, {required bool touch}) {
    clear();
    _doc = document;
    _touch = touch;
    _fixed = range.start;
    _moving = range.end;
    _adjust = Offset.zero;
    _scroll = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    _scroll?.addListener(_scrolled);
    WidgetsBinding.instance.addObserver(this);
    _focus.requestFocus();
    _portal.show();
  }

  void _hold(LongPressStartDetails d) {
    _origin = d.globalPosition;
    final doc = BubbleDocument(context.findRenderObject()!);
    final glyph = doc.hit(_origin, exact: true);
    if (glyph == null) {
      widget.openMenu(_origin);
      return;
    }
    _begin(doc, glyph, touch: true);
    unawaited(HapticFeedback.selectionClick());
    _menuTimer = Timer(const Duration(milliseconds: 700), () {
      widget.openMenu(_origin);
    });
  }

  void _mouseStart(DragStartDetails details) {
    final doc = BubbleDocument(context.findRenderObject()!);
    final point = details.globalPosition;
    if (doc.hit(point, exact: true) == null) return;
    final caret = doc.hit(point);
    if (caret == null) return;
    _begin(doc, caret, touch: false);
    _dragging = true;
  }

  void _swap() {
    final temp = _moving;
    _moving = _fixed;
    _fixed = temp;
  }

  void _move(Offset point) {
    final doc = _doc;
    if (doc == null || widget.menuOpen) return;
    if (!doc.attached) return clear();
    if (_holding) {
      if ((point - _origin).distance < 9) return;
      _menuTimer!.cancel();
      final next = doc.hit(point)?.start;
      if (next != null && next <= _fixed) {
        _swap();
      }
    }
    _point = point;
    _dragging = true;
    _extend();
    _autoScroll ??= Timer.periodic(const Duration(milliseconds: 16), _tick);
  }

  void _extend() {
    final doc = _doc!;
    final index = doc.hit(_point + _adjust)?.start;
    if (index == _fixed && _moving != _fixed) {
      // A collapsed drag keeps one grapheme on the side we came from.
      final step = _moving > _fixed ? 1 : -1;
      _moving = doc.boundaries[doc.boundary(_fixed) + step];
    } else if (index != null) {
      _moving = index;
    }
    setState(() {});
  }

  Rect get _viewport {
    final box =
        Scrollable.maybeOf(
              context,
              axis: Axis.vertical,
            )?.context.findRenderObject()
            as RenderBox?;
    return box == null
        ? Offset.zero & MediaQuery.sizeOf(context)
        : box.localToGlobal(Offset.zero) & box.size;
  }

  void _tick(Timer timer) {
    final scroll = _scroll;
    if (scroll == null || !_dragging) return;
    final view = _viewport;
    const edge = AppSpacing.xl;
    final dy = _point.dy > view.bottom - edge
        ? _point.dy - view.bottom + edge
        : math.min(0.0, _point.dy - view.top - edge);
    if (dy == 0) return;
    final box = context.findRenderObject()! as RenderBox;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    if (dy > 0
        ? rect.bottom <= view.bottom - AppSpacing.lg
        : rect.top >= view.top + AppSpacing.lg) {
      return;
    }
    if (!_scrollBy(scroll, dy.clamp(-edge, edge) * .12)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _dragging && _doc?.attached == true) _extend();
    });
  }

  bool _scrollBy(ScrollPosition scroll, double delta) {
    final sign = scroll.axisDirection == AxisDirection.up ? -1 : 1;
    final target = (scroll.pixels + sign * delta).clamp(
      scroll.minScrollExtent,
      scroll.maxScrollExtent,
    );
    if (target == scroll.pixels) return false;
    scroll.jumpTo(target);
    return true;
  }

  // Reveal a clipped endpoint before ending auto-scroll. Do not hit-test
  // again after this correction: the released range is already final.
  void _revealEdge(BubbleDocument doc, ScrollPosition scroll) {
    final boxes = doc.boxes(_start, _end);
    final active = _moving == _end ? boxes.lastOrNull : boxes.firstOrNull;
    if (active == null) return;
    final view = _viewport;
    final above = active.top - view.top;
    final below = active.bottom + AppSpacing.lg + 9 - view.bottom;
    if (above < 0 || below > 0) _scrollBy(scroll, above < 0 ? above : below);
  }

  void _finish() {
    final doc = _doc;
    if (doc == null) return;
    final scroll = _scroll;
    if (_touch && _dragging && scroll != null && doc.attached) {
      _revealEdge(doc, scroll);
    }
    _stop();
    if (_start == _end) return clear();
    setState(() {});
  }

  Future<void> _copy() async {
    final doc = _doc;
    if (doc == null || _copying || _holding || _dragging || widget.menuOpen) {
      return;
    }
    final range = TextRange(start: _start, end: _end);
    final value = range.textInside(doc.text);
    _copying = true;
    final ok = await _feedback.copy(value);
    if (!mounted || doc != _doc) return;
    _copying = false;
    if (range.start != _start || range.end != _end || widget.menuOpen) return;
    if (ok) clear();
    showAppToast(
      context,
      ok ? '已复制所选 · ${value.characters.length} 字' : '复制失败，请重试',
    );
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final doc = _doc;
    if (doc == null || widget.menuOpen || event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final command = keyboard.isControlPressed || keyboard.isMetaPressed;
    if (key == LogicalKeyboardKey.escape) {
      clear();
    } else if (command && key == LogicalKeyboardKey.keyC) {
      unawaited(_copy());
    } else if (command && key == LogicalKeyboardKey.keyA) {
      setState(() {
        _fixed = 0;
        _moving = doc.text.length;
      });
    } else if (keyboard.isShiftPressed &&
        (key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.arrowLeft)) {
      final step = key == LogicalKeyboardKey.arrowRight ? 1 : -1;
      final index = (doc.boundary(_moving) + step).clamp(
        0,
        doc.boundaries.length - 1,
      );
      if (doc.boundaries[index] != _fixed) {
        setState(() => _moving = doc.boundaries[index]);
      }
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final drag = context
        .dependOnInheritedWidgetOfExactType<MarkdownDragScope>()!
        .drag;
    return Focus(
      focusNode: _focus,
      onKeyEvent: _key,
      child: TapRegion(
        groupId: this,
        onTapOutside: (_) {
          if (!widget.menuOpen) clear();
        },
        child: OverlayPortal.overlayChildLayoutBuilder(
          controller: _portal,
          overlayLocation: OverlayChildLocation.rootOverlay,
          overlayChildBuilder: _overlay,
          child: Listener(
            onPointerSignal: (e) {
              if (e is PointerScrollEvent && !widget.menuOpen) clear();
            },
            onPointerDown: (e) {
              if (e.buttons == kPrimaryButton) clear();
            },
            onPointerCancel: (_) {
              if (!widget.menuOpen) clear();
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onLongPressStart: _hold,
              onLongPressMoveUpdate: (d) => _move(d.globalPosition),
              onLongPressEnd: (_) => _finish(),
              child: RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                gestures: {
                  _MouseSelection:
                      GestureRecognizerFactoryWithHandlers<_MouseSelection>(
                        _MouseSelection.new,
                        (gesture) => gesture
                          ..drag = drag
                          ..dragStartBehavior = DragStartBehavior.down
                          ..onStart = _mouseStart
                          ..onUpdate = (d) {
                            _move(d.globalPosition);
                          }
                          ..onEnd = (_) => _finish(),
                      ),
                },
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _overlay(BuildContext context, OverlayChildLayoutInfo info) {
    final doc = _doc;
    if (doc == null || widget.menuOpen || !doc.attached) {
      return const SizedBox.shrink();
    }
    final view = _viewport.intersect(
      MediaQuery.paddingOf(context).deflateRect(Offset.zero & info.overlaySize),
    );
    final boxes = doc.boxes(_start, _end).toList();
    if (boxes.isEmpty || view.isEmpty) return const SizedBox.shrink();
    final first = boxes.first, last = boxes.last;
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(painter: _Highlight(boxes, view)),
          ),
        ),
        if (_touch)
          for (final start in [true, false])
            _handle(start, start ? first : last, view),
        if (!_dragging)
          Positioned.fill(
            child: CustomSingleChildLayout(
              delegate: _BarLayout(view, first, last, _moving == _end, _touch),
              child: TapRegion(
                groupId: this,
                child: Material(
                  elevation: 3,
                  color: AppColors.accentSoft,
                  borderRadius: BorderRadius.circular(AppRadius.media),
                  child: _holding
                      ? Padding(
                          padding: const EdgeInsets.all(AppSpacing.smPlus),
                          child: Text(
                            '松开选字，继续按住操作整条',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        )
                      : TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: AppColors.accentDeep,
                            minimumSize: Size(
                              AppSpacing.xxl,
                              _touch ? AppSpacing.xxl : AppSpacing.xl,
                            ),
                          ),
                          onPressed: _copy,
                          child: const Text('复制所选'),
                        ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _handle(bool start, Rect rect, Rect view) {
    final edge = start ? rect.bottomLeft : rect.bottomRight;
    final visible = view.overlaps(rect);
    // Keep the recognizer mounted if a moving endpoint crosses the edge.
    if (!visible && !_dragging) return const SizedBox.shrink();
    final target = _handleTarget(start, rect, view);
    return Positioned(
      left: visible ? target.left : -AppSpacing.xxl,
      top: target.top,
      child: TapRegion(
        groupId: this,
        child: Semantics(
          label: start ? '调整起点' : '调整终点',
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            dragStartBehavior: DragStartBehavior.down,
            onPanStart: (d) {
              _adjust = Offset(edge.dx, rect.center.dy) - d.globalPosition;
              if (start != (_moving == _start)) _swap();
              setState(() => _dragging = true);
            },
            onPanUpdate: (d) => _move(d.globalPosition),
            onPanEnd: (_) => _finish(),
            onPanCancel: _finish,
            child: SizedBox.square(
              dimension: AppSpacing.xxl,
              child: Center(
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    color: AppColors.accent,
                    borderRadius: BorderRadius.circular(9).copyWith(
                      topLeft: start ? null : Radius.zero,
                      topRight: start ? Radius.zero : null,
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

class _Highlight extends CustomPainter {
  _Highlight(this.boxes, this.view);
  final List<Rect> boxes;
  final Rect view;
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = AppColors.accent.withValues(alpha: .26);
    for (final box in boxes) {
      if (view.overlaps(box)) canvas.drawRect(view.intersect(box), paint);
    }
  }

  @override
  bool shouldRepaint(_Highlight oldDelegate) => true;
}

// Keep the full touch target in the transcript even when the selected line
// is partly clipped. The drag offset still uses the actual text edge.
Rect _handleTarget(bool start, Rect rect, Rect view) {
  final edge = start ? rect.bottomLeft : rect.bottomRight;
  final half = AppSpacing.lg;
  final inset = view.deflate(half);
  final center = inset.isEmpty
      ? view.center
      : Offset(
          (edge.dx + (start ? -9 : 9)).clamp(inset.left, inset.right),
          (edge.dy + 9).clamp(inset.top, inset.bottom),
        );
  return Rect.fromCenter(
    center: center,
    width: AppSpacing.xxl,
    height: AppSpacing.xxl,
  );
}

class _BarLayout extends SingleChildLayoutDelegate {
  _BarLayout(this.view, this.first, this.last, this.end, this.touch);
  final Rect view, first, last;
  final bool end, touch;
  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(view.size);
  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final active = end ? last : first;
    final h = childSize.height;
    final gap = touch ? AppSpacing.xxl : AppSpacing.sm;
    final x = ((end ? last.right : first.left) - childSize.width / 2).clamp(
      view.left,
      view.right - childSize.width,
    );
    final handles = [
      if (touch && view.overlaps(first)) _handleTarget(true, first, view),
      if (touch && view.overlaps(last)) _handleTarget(false, last, view),
    ];
    final candidates = [
      first.top - h - AppSpacing.sm,
      last.bottom + gap,
      active.top - h - AppSpacing.sm,
      active.bottom + gap,
      for (final handle in handles) handle.top - h - AppSpacing.sm,
      view.top,
      view.bottom - h,
    ];
    final y = candidates.firstWhere(
      (y) =>
          y >= view.top &&
          y + h <= view.bottom &&
          handles.every((r) => y + h <= r.top || y >= r.bottom) &&
          [
            first,
            last,
          ].every((r) => y + h <= r.top - AppSpacing.sm || y >= r.bottom + gap),
      orElse: () =>
          active.center.dy > view.center.dy ? view.top : view.bottom - h,
    );
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_BarLayout oldDelegate) => true;
}

// Horizontal code and table viewports arbitrate pan versus swipe-to-reply
// from the original pointer location. Do not enter their drag arena.
class _MouseSelection extends PanGestureRecognizer {
  _MouseSelection() : super(supportedDevices: const {PointerDeviceKind.mouse});
  late MarkdownDrag drag;

  // Match the parent's horizontal swipe threshold. As the inner recognizer
  // we can then win on the same event, including 1 dp mouse updates.
  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind kind,
    double? deviceTouchSlop,
  ) => globalDistanceMoved.abs() > computeHitSlop(kind, gestureSettings);

  @override
  bool isPointerAllowed(PointerEvent event) =>
      super.isPointerAllowed(event) && !drag.hitsViewport(event.position);
}
