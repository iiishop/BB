import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:mermaid_core/mermaid_core.dart';
import 'package:pure_svg/svg.dart';
import 'package:pure_ui/pure_ui.dart' show FontLoader;

const requiresRootIsolate = false;

const _fontFamily = 'BB Mermaid Sans';
const _fontFile = 'bb-mermaid-noto-sans-sc.ttf.gz';
final _svgFontFamily = RegExp(r'font-family="[^"]*"');

Future<Uint8List> rasterMermaid(RenderScene scene) async {
  if (!FontLoader.hasFamily(_fontFamily)) {
    FontLoader.load(_fontFamily, await _readFont());
  }
  final width = scene.size.width;
  final height = scene.size.height;
  // The standalone SVG rasterizer expects numeric rect sizes.
  final source = renderSceneToSvg(scene)
      .replaceFirst(
        '<rect width="100%" height="100%"',
        '<rect width="$width" height="$height"',
      )
      .replaceAll(_svgFontFamily, 'font-family="$_fontFamily"');
  return svg.toPng(SvgStringLoader(source));
}

Future<Uint8List> _readFont() async {
  // Font selection is fixed to a shipped asset. Diagram text never supplies a
  // name, file path or URL to the registry.
  final uri = await Isolate.resolvePackageUri(
    Uri.parse('package:bb_client/services/mermaid_fonts/$_fontFile'),
  );
  final file = uri?.scheme == 'file' ? File.fromUri(uri!) : null;
  final asset = file != null && await file.exists()
      ? file
      // The Dart CLI bundle can run independently of the source checkout.
      : File.fromUri(Uri.file(Platform.resolvedExecutable).resolve(_fontFile));
  return Uint8List.fromList(gzip.decode(await asset.readAsBytes()));
}
