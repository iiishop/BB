import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';
import 'package:pure_svg/svg.dart';

const requiresRootIsolate = false;

Future<Uint8List> rasterMermaid(RenderScene scene) {
  final width = scene.size.width;
  final height = scene.size.height;
  // The standalone SVG rasterizer expects numeric rect sizes.
  final source = renderSceneToSvg(scene).replaceFirst(
    '<rect width="100%" height="100%"',
    '<rect width="$width" height="$height"',
  );
  return svg.toPng(SvgStringLoader(source));
}
