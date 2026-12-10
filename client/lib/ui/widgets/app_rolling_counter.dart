import 'dart:ui' show FontFeature, lerpDouble;

import 'package:flutter/material.dart';

import '../../app.dart';

/// Rolls only changed digits within a stable, clipped text footprint.
class AppRollingCounter extends StatefulWidget {
  const AppRollingCounter({
    super.key,
    required this.value,
    this.format,
    this.reserve = '',
    this.style,
  });

  final int value;
  final String Function(int)? format;

  /// A sample of the longest displayed value to keep adjacent layout stable.
  final String reserve;
  final TextStyle? style;

  String get label => format?.call(value) ?? value.toString();

  @override
  State<AppRollingCounter> createState() => _AppRollingCounterState();
}

typedef _Glyph = ({String text, double offset, double opacity});
typedef _Roll = ({_Glyph from, _Glyph to});

class _AppRollingCounterState extends State<AppRollingCounter>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress = AnimationController(
    vsync: this,
    duration: AppMotion.state,
    value: 1,
  );
  List<List<_Roll>> _rolls = [];
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = AppMotion.isReduced(context);
    if (_reduced) {
      _rolls = [];
      _progress.value = 1;
    }
  }

  _Glyph _sample(_Roll roll) {
    final t = AppMotion.standard.transform(_progress.value);
    return (
      text: roll.to.text,
      offset: lerpDouble(roll.from.offset, roll.to.offset, t)!,
      opacity: lerpDouble(roll.from.opacity, roll.to.opacity, t)!,
    );
  }

  @override
  void didUpdateWidget(AppRollingCounter oldWidget) {
    super.didUpdateWidget(oldWidget);
    final String label = widget.label;
    if (_reduced || oldWidget.label == label) return;
    final double direction = widget.value >= oldWidget.value ? 1 : -1;
    final bool active = _progress.value < 1;
    final int length = [
      _withSuffixSlot(label).length,
      _withSuffixSlot(oldWidget.label).length,
      widget.reserve.length,
      if (active) _rolls.length,
    ].reduce((a, b) => a > b ? a : b);
    // Slots are counted from the right so crossing a power of ten keeps
    // existing places aligned.
    final String previous = _withSuffixSlot(oldWidget.label).padLeft(length);
    final String next = _withSuffixSlot(label).padLeft(length);
    final oldRolls = _rolls;
    _rolls = List.generate(length, (index) {
      final String target = next[index];
      final int oldIndex = index - (length - oldRolls.length);
      final visible = <String, _Glyph>{};
      if (active && oldIndex >= 0) {
        for (final roll in oldRolls[oldIndex]) {
          final glyph = _sample(roll);
          if (glyph.opacity > 0) visible[glyph.text] = glyph;
        }
      } else if (previous[index] != ' ') {
        final glyph = previous[index];
        visible[glyph] = (text: glyph, offset: 0, opacity: 1);
      }
      final existing = visible.remove(target);
      // Punctuation may change between formats without rolling.
      return [
        for (final glyph in visible.values)
          if (_isDigit(glyph.text))
            (
              from: glyph,
              to: (text: glyph.text, offset: -direction, opacity: 0),
            ),
        if (target != ' ')
          (
            from:
                existing ??
                (
                  text: target,
                  offset: _isDigit(target) ? direction : 0,
                  opacity: _isDigit(target) ? 0 : 1,
                ),
            to: (text: target, offset: 0, opacity: 1),
          ),
      ];
    });
    _progress.forward(from: 0);
  }

  bool get _reservesSuffix => widget.reserve.endsWith('+');

  String _withSuffixSlot(String label) =>
      _reservesSuffix && !label.endsWith('+') ? '$label ' : label;

  bool _isDigit(String text) {
    final int code = text.codeUnitAt(0);
    return code >= 48 && code <= 57;
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final tabular = style.copyWith(
      fontFeatures: [
        ...?style.fontFeatures,
        const FontFeature.tabularFigures(),
      ],
    );
    final String label = widget.label;
    final String slots = _withSuffixSlot(label);
    final String sample = widget.reserve.length >= slots.length
        ? widget.reserve
        : slots.replaceAll(' ', '+');
    final double suffixWidth = _reservesSuffix && !label.endsWith('+')
        ? _widthOf(context, '+', tabular)
        : 0;
    final samples = sample.padLeft(_rolls.length, '0');
    final widths = <double>[
      for (int i = 0; i < samples.length; i++)
        _widthOf(context, samples[i], tabular),
    ];
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Stack(
          alignment: Alignment.centerRight,
          children: [
            Opacity(opacity: 0, child: Text(sample, style: tabular)),
            AnimatedBuilder(
              animation: _progress,
              builder: (context, _) {
                if (_progress.value >= 1 || AppMotion.isReduced(context)) {
                  return Padding(
                    padding: EdgeInsets.only(right: suffixWidth),
                    child: Text(label, style: tabular, softWrap: false),
                  );
                }
                return ClipRect(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (int i = 0; i < _rolls.length; i++)
                        SizedBox(
                          width: widths[i],
                          child: _rolls[i].isEmpty
                              ? const SizedBox.shrink()
                              : Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    for (final roll in _rolls[i])
                                      _buildGlyph(_sample(roll), tabular),
                                  ],
                                ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  double _widthOf(BuildContext context, String character, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: character, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  Widget _buildGlyph(_Glyph glyph, TextStyle style) => FractionalTranslation(
    translation: Offset(0, glyph.offset),
    child: Opacity(
      opacity: glyph.opacity,
      child: Text(glyph.text, style: style, softWrap: false),
    ),
  );
}
