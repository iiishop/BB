import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';

import 'mermaid_raster.dart'
    if (dart.library.ui) 'mermaid_raster_flutter.dart'
    as raster;

enum MermaidSnapshotStatus { ok, syntaxError, timeout, failed }

class MermaidSnapshotResult {
  const MermaidSnapshotResult({
    this.bytes,
    required this.status,
    this.line,
    this.errorMessage,
  });

  final Uint8List? bytes;
  final MermaidSnapshotStatus status;
  final int? line;
  final String? errorMessage;
}

/// Lays out untrusted diagram text in a killable isolate. Flutter paints the
/// bounded scene on the engine isolate so the diagram can use platform fonts.
Future<Uint8List?> renderMermaidSnapshot(
  String source,
  Duration timeout,
) async => (await renderMermaidSnapshotDetail(source, timeout)).bytes;

/// Renders [source] and distinguishes syntax errors from preparation timeouts.
Future<MermaidSnapshotResult> renderMermaidSnapshotDetail(
  String source,
  Duration timeout,
) async {
  if (timeout <= Duration.zero) {
    return const MermaidSnapshotResult(status: MermaidSnapshotStatus.timeout);
  }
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
      if (remaining <= Duration.zero) {
        return const MermaidSnapshotResult(
          status: MermaidSnapshotStatus.timeout,
        );
      }
      final bytes = await raster.rasterMermaid(value).timeout(remaining);
      return MermaidSnapshotResult(
        bytes: bytes,
        status: MermaidSnapshotStatus.ok,
      );
    }
    if (value is Uint8List) {
      return MermaidSnapshotResult(
        bytes: value,
        status: MermaidSnapshotStatus.ok,
      );
    }
    if (value is (String, int?, String)) {
      return MermaidSnapshotResult(
        status: MermaidSnapshotStatus.syntaxError,
        line: value.$2,
        errorMessage: value.$3,
      );
    }
    return const MermaidSnapshotResult(status: MermaidSnapshotStatus.failed);
  } on TimeoutException {
    return const MermaidSnapshotResult(status: MermaidSnapshotStatus.timeout);
  } catch (_) {
    return const MermaidSnapshotResult(status: MermaidSnapshotStatus.failed);
  } finally {
    isolate.kill(priority: Isolate.immediate);
    result.close();
  }
}

Future<void> _render((String, SendPort) request) async {
  final (source, reply) = request;
  await runZoned(() async {
    try {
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
        Isolate.exit(reply, ('syntaxError', null, '图表尺寸无效'));
      }
      if (raster.requiresRootIsolate) Isolate.exit(reply, scene);
      Isolate.exit(reply, await raster.rasterMermaid(scene));
    } on MermaidParseException catch (error) {
      Isolate.exit(reply, ('syntaxError', error.line, error.message));
    } on UnsupportedError catch (error) {
      Isolate.exit(reply, ('syntaxError', null, error.message ?? '不支持的图表类型'));
    } on FormatException catch (error) {
      Isolate.exit(reply, ('syntaxError', null, error.message));
    } catch (error) {
      Isolate.exit(reply, ('syntaxError', null, error.toString()));
    }
  }, zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}));
}
