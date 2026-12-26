import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Only marked body text contributes to a selection. Never walk into a quote,
/// attachment, formula, or a code block's toolbar looking for visible labels.
class BubbleText extends SingleChildRenderObjectWidget {
  const BubbleText({super.key, required super.child});

  @override
  RenderProxyBox createRenderObject(BuildContext context) => _BodyText();
}

/// Include only the displayed name when a range crosses a mention. Its own
/// tap and long press remain profile and message actions respectively.
class BubbleMentionLabel extends BubbleText {
  const BubbleMentionLabel({super.key, required super.child});

  @override
  RenderProxyBox createRenderObject(BuildContext context) => _MentionLabel();
}

class _MentionLabel extends _BodyText {}

class _BodyText extends RenderProxyBox {
  @override
  bool hitTestSelf(Offset position) => true;
}

class _Run {
  _Run(this.box, this.local, this.start, this.end);
  final RenderBox box;
  final int local, start;
  int end;

  Rect get bounds => MatrixUtils.transformRect(
    box.getTransformTo(null),
    Offset.zero & box.size,
  );

  int position(Offset point) {
    final index = switch (box) {
      RenderParagraph p =>
        p.getPositionForOffset(p.globalToLocal(point)).offset,
      RenderEditable e => e.getPositionForPoint(point).offset,
      _ => throw StateError('Missing text layout'),
    };
    return start + index - local;
  }

  Iterable<Rect> boxes(int from, int to) sync* {
    final selection = TextSelection(
      baseOffset: local + math.max<int>(start, from) - start,
      extentOffset: local + math.min<int>(end, to) - start,
    );
    final boxes = switch (box) {
      RenderParagraph p => p.getBoxesForSelection(selection),
      RenderEditable e => e.getBoxesForSelection(selection),
      _ => throw StateError('Missing text layout'),
    };
    final transform = box.getTransformTo(null);
    // A code block or table can be wider than its horizontal scrollport.
    // The root overlay must honor that clip as well as the transcript clip.
    final RenderObject? viewport = RenderAbstractViewport.maybeOf(box);
    final clip = viewport is RenderBox && viewport is! RenderViewport
        ? MatrixUtils.transformRect(
            viewport.getTransformTo(null),
            Offset.zero & viewport.size,
          )
        : null;
    for (final b in boxes) {
      if (b.left != b.right) {
        final rect = MatrixUtils.transformRect(transform, b.toRect());
        if (clip == null || clip.overlaps(rect)) {
          yield clip?.intersect(rect) ?? rect;
        }
      }
    }
  }
}

/// A lazy, single-bubble map between displayed UTF-16 offsets and layout.
/// The render objects keep ownership of wrapping, scaling and glyph shaping.
class BubbleDocument {
  BubbleDocument(RenderObject root) {
    void visit(RenderObject node) {
      if (node is _BodyText) {
        _paragraph(node);
      } else {
        node.visitChildren(visit);
      }
    }

    visit(root);
  }

  final _buffer = StringBuffer();
  final _runs = <_Run>[];
  late final text = _buffer.toString();
  late final boundaries = _boundaries();

  List<int> _boundaries() {
    final result = [0];
    for (final cluster in text.characters) {
      result.add(result.last + cluster.length);
    }
    return result;
  }

  void _paragraph(RenderObject node) {
    final span = switch (node) {
      RenderParagraph p => p.text,
      RenderEditable e => e.text,
      _ => null,
    };
    if (span == null) {
      node.visitChildren(_paragraph);
      return;
    }
    final box = node as RenderBox;
    final children = <RenderObject>[];
    node.visitChildren(children.add);
    var child = 0, local = 0;
    if (_buffer.isNotEmpty) _buffer.write('\n\n');
    span.visitChildren((part) {
      if (part is PlaceholderSpan) {
        // Links and mention labels have their own layout. Only read marked
        // text, never semantics, avatar fallbacks or placeholder characters.
        if (child < children.length) {
          void inlineText(RenderObject object) {
            if (object is _BodyText) {
              if (object.child case final RenderParagraph p) {
                _add(p, 0, p.text.toPlainText(includeSemanticsLabels: false));
              }
            } else {
              object.visitChildren(inlineText);
            }
          }

          inlineText(children[child++]);
        }
        local++;
      } else if (part is TextSpan && part.text != null) {
        _add(box, local, part.text!);
        local += part.text!.length;
      }
      return true;
    });
  }

  void _add(RenderBox box, int local, String value) {
    if (value.isEmpty) return;
    final start = _buffer.length;
    _buffer.write(value);
    // Formatting spans share the same shaping and offset space. Coalesce
    // them so dragging over a highlighted code block does not remeasure
    // the paragraph once per syntax token.
    final previous = _runs.lastOrNull;
    if (previous != null &&
        previous.box == box &&
        previous.end == start &&
        previous.local + start - previous.start == local) {
      previous.end = _buffer.length;
    } else {
      _runs.add(_Run(box, local, start, _buffer.length));
    }
  }

  bool get attached => _runs.every((run) => run.box.attached);

  Iterable<Rect> boxes(int from, int to) sync* {
    for (final run in _runs) {
      if (run.start >= to) break;
      if (run.end > from) yield* run.boxes(from, to);
    }
  }

  int boundary(int index) {
    var low = 0, high = boundaries.length - 1;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (boundaries[mid] < index) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  // Exact hits reject trailing line space and whitespace. During a drag the
  // nearest caret wins, even outside this bubble, without crossing into another.
  TextRange? hit(Offset point, {bool exact = false}) {
    if (!exact && _runs.isNotEmpty) {
      // Flutter projects vertical overshoot onto the closest line at the
      // pointer's x. A drag past the message must stop at its outer caret.
      if (point.dy < _runs.first.bounds.top) {
        return const TextRange.collapsed(0);
      }
      if (point.dy >= _runs.last.bounds.bottom) {
        return TextRange.collapsed(text.length);
      }
    }
    double best = double.infinity;
    TextRange? result;
    for (final run in _runs) {
      final bounds = run.bounds;
      if (exact &&
          (!bounds.contains(point) || run.box.parent is _MentionLabel)) {
        continue;
      }
      final verticalDistance =
          (point.dy - point.dy.clamp(bounds.top, bounds.bottom)).abs();
      if (verticalDistance * 1000 > best) continue;
      final position = run.position(point);
      if (exact && (position < run.start || position > run.end)) continue;
      final caret = boundary(position.clamp(run.start, run.end));
      for (final i in [caret - 1, caret]) {
        if (i < 0 || i + 1 >= boundaries.length) continue;
        final a = boundaries[i], b = boundaries[i + 1];
        if (a >= run.end || b <= run.start) continue;
        for (final rect in run.boxes(a, b)) {
          if (exact) {
            if (rect.contains(point) &&
                text.substring(a, b).trim().isNotEmpty) {
              return TextRange(start: a, end: b);
            }
            continue;
          }
          final dy = (point.dy - point.dy.clamp(rect.top, rect.bottom)).abs();
          final dx = (point.dx - point.dx.clamp(rect.left, rect.right)).abs();
          final distance = dy * 1000 + dx;
          if (distance < best) {
            best = distance;
            result = TextRange.collapsed(position <= a ? a : b);
          }
        }
      }
    }
    return result;
  }
}
