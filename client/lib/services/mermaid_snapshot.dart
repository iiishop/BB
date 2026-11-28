import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';
import 'package:pure_svg/svg.dart';

/// Rasterizes a generated scene in a killable isolate. The renderer receives
/// only source text and does not load fonts, images or scripts from that source.
Future<Uint8List?> renderMermaidSnapshot(
  String source,
  Duration timeout,
) async {
  final result = ReceivePort();
  final isolate = await Isolate.spawn(
    _render,
    (source, result.sendPort),
    onExit: result.sendPort,
    onError: result.sendPort,
  );
  try {
    final value = await result.first.timeout(timeout);
    return value is Uint8List ? value : null;
  } on TimeoutException {
    return null;
  } finally {
    isolate.kill(priority: Isolate.immediate);
    result.close();
  }
}

Future<void> _render((String, SendPort) request) async {
  final (source, reply) = request;
  await runZoned(() async {
    final scene = const Mermaid(measurer: ApproximateTextMeasurer())
        .render(source);
    final width = scene.size.width;
    final height = scene.size.height;
    const maxSide = 2048;
    if (!width.isFinite ||
        !height.isFinite ||
        width < 1 ||
        height < 1 ||
        width > maxSide ||
        height > maxSide) {
      return;
    }
    // The SVG rasterizer expects numeric rect sizes.
    final svgSource = renderSceneToSvg(scene).replaceFirst(
      '<rect width="100%" height="100%"',
      '<rect width="$width" height="$height"',
    );
    final png = await svg.toPng(SvgStringLoader(svgSource));
    Isolate.exit(reply, png);
  }, zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}));
}
