import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';

import 'mermaid_raster.dart'
    if (dart.library.ui) 'mermaid_raster_flutter.dart'
    as raster;

/// Lays out untrusted diagram text in a killable isolate. Flutter paints the
/// bounded scene on the engine isolate so the diagram can use platform fonts.
Future<Uint8List?> renderMermaidSnapshot(
  String source,
  Duration timeout,
) async {
  final elapsed = Stopwatch()..start();
  final result = ReceivePort();
  final isolate = await Isolate.spawn(
    _render,
    (source, result.sendPort),
    onExit: result.sendPort,
    onError: result.sendPort,
  );
  try {
    final value = await result.first.timeout(timeout);
    if (value is RenderScene) {
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) return null;
      return await raster.rasterMermaid(value).timeout(remaining);
    }
    return value is Uint8List ? value : null;
  } catch (_) {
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
    if (raster.requiresRootIsolate) Isolate.exit(reply, scene);
    Isolate.exit(reply, await raster.rasterMermaid(scene));
  }, zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}));
}
