import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';
import 'package:mermaid_flutter/mermaid_flutter.dart';

const requiresRootIsolate = true;

/// Uses Flutter's font fallback so node labels survive the PNG snapshot.
Future<Uint8List> rasterMermaid(RenderScene scene) =>
    renderSceneToPng(scene, pixelRatio: 1);
