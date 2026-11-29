import 'dart:io';
import 'dart:typed_data';

import 'package:bb_client/services/mermaid_snapshot.dart';
import 'package:image/image.dart' as image;

const _fixtureDirectory = 'test/fixtures/markdown';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError(
      'Usage: standalone_mermaid_probe.dart render|check PNG',
    );
  }
  final output = File(args[1]);
  final Uint8List png;
  switch (args[0]) {
    case 'render':
      final source = await File('$_fixtureDirectory/mermaid-mixed.mmd')
          .readAsString();
      png =
          await renderMermaidSnapshot(source, const Duration(seconds: 20)) ??
          (throw StateError('Expected a Mermaid snapshot'));
      await output.writeAsBytes(png);
    case 'check':
      png = await output.readAsBytes();
    default:
      throw ArgumentError.value(args[0], 'mode', 'expected render or check');
  }
  await _checkLabelInk(png);
  stdout.writeln(
    'PASS Mermaid Chinese and English glyph masks inside both nodes',
  );
}

Future<void> _checkLabelInk(Uint8List png) async {
  final actual =
      image.decodePng(png) ??
      (throw StateError('Expected a decodable Mermaid PNG'));
  // These windows lie inside the two nodes, away from outlines and the arrow.
  // Separate the scripts so a visible label in one script cannot mask a loss
  // in the other.
  const labels = [
    (text: '开始', x: 31, width: 40),
    (text: 'Start', x: 71, width: 48),
    (text: '展馆', x: 212, width: 39),
    (text: 'End', x: 251, width: 40),
  ];
  if (actual.width != 322 || actual.height != 66) {
    throw StateError(
      'Unexpected mixed-sample size ${actual.width}×${actual.height}',
    );
  }
  const top = 14;
  const bottom = 51;

  List<int> ink(image.Image png, int x, int width) => [
    for (var row = top; row < bottom; row++)
      for (var column = x; column < x + width; column++)
        if (_isTextInk(png.getPixel(column, row)))
          (row - top) * width + column - x,
  ];

  final missing = [
    for (final label in labels)
      if (ink(actual, label.x, label.width).length < 24) label.text,
  ];
  if (missing.isNotEmpty) {
    throw StateError(
      'Missing glyph ink inside the nodes for ${missing.join(', ')}',
    );
  }
  final reference = image.decodePng(
    await File('$_fixtureDirectory/mermaid-mixed-labels.png').readAsBytes(),
  )!;
  for (final label in labels) {
    final expected = ink(reference, label.x, label.width).toSet();
    final drawn = ink(actual, label.x, label.width).toSet();
    // Allow small antialiasing differences. A missing or replacement glyph
    // must still fail the shape comparison for its script.
    final matched = drawn.intersection(expected).length;
    if (matched / drawn.union(expected).length < 0.95) {
      throw StateError(
        'Unexpected glyph shapes inside the node for ${label.text}',
      );
    }
  }
}

bool _isTextInk(image.Pixel pixel) =>
    pixel.a >= 128 && pixel.r < 100 && pixel.g < 100 && pixel.b < 100;
