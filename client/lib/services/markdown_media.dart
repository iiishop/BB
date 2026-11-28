import 'package:dart_markdown/dart_markdown.dart' as md;

import 'chat_markdown_syntax.dart';
import 'media_source.dart';
import 'mermaid_snapshot.dart';
import 'outgoing_part.dart';

/// Finds media in the source document, while keeping all untouched text verbatim.
Future<List<OutgoingPart>> expandMarkdownMedia(
  List<OutgoingPart> parts, {
  required Duration diagramTimeout,
}) async {
  final source = StringBuffer();
  final replacements = <({int start, int end, OutgoingPart part})>[];
  for (final part in parts) {
    if (part is OutgoingText) {
      source.write(part.text);
    } else {
      final token = part is OutgoingImage && part.markdownSource == null
          ? '\n\n\uFFFC\n\n'
          : '\uFFFC';
      replacements.add((
        start: source.length,
        end: source.length + token.length,
        part: part,
      ));
      source.write(token);
    }
  }
  final text = source.toString();
  final boundParts = List.of(replacements);
  for (final node in _mediaNodes(chatMarkdown().parse(text))) {
    final start = node.start.offset;
    final end = node.end.offset;
    if (boundParts.any((part) => start < part.end && part.start < end)) {
      continue;
    }
    final markdownSource = text.substring(start, end);
    if (node.type == 'fencedCodeBlock') {
      final png = await renderMermaidSnapshot(node.textContent, diagramTimeout);
      if (png != null) {
        replacements.add((
          start: start,
          end: end,
          part: OutgoingImage(
            MediaSource(
              bytes: png,
              filename: 'mermaid.png',
              mimeType: 'image/png',
            ),
            markdownSource: markdownSource,
            timeoutFallback: markdownSource,
          ),
        ));
      }
      continue;
    }

    final url = node.attributes['destination']!;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      continue;
    }
    final label = (node.attributes['description'] ?? '').trim();
    replacements.add((
      start: start,
      end: end,
      part: OutgoingImage(
        MediaSource(url: uri.toString()),
        markdownSource: markdownSource,
        timeoutFallback:
            '[${_escapeLabel(label.isEmpty ? url : label)}]'
            '(${_escapeDestination(uri.toString())})',
      ),
    ));
  }

  if (replacements.length == boundParts.length) return parts;
  replacements.sort((a, b) => a.start.compareTo(b.start));
  final result = <OutgoingPart>[];
  var cursor = 0;

  void addText(int end) {
    var start = cursor;
    var count = 0;
    for (var i = start; i < end; i++) {
      final unit = text.codeUnitAt(i);
      final lowSurrogate = unit >= 0xDC00 && unit <= 0xDFFF;
      if (lowSurrogate) continue;
      if (count == 20000) {
        result.add(OutgoingText(text.substring(start, i)));
        start = i;
        count = 0;
      }
      count++;
    }
    if (start < end) result.add(OutgoingText(text.substring(start, end)));
  }

  for (final item in replacements) {
    addText(item.start);
    result.add(item.part);
    cursor = item.end;
  }
  addText(text.length);
  return result;
}

Iterable<md.Element> _mediaNodes(Iterable<md.Node> nodes) sync* {
  for (final node in nodes) {
    if (node is! md.Element) continue;
    if (node.type == 'image' ||
        (node.type == 'fencedCodeBlock' &&
            node.attributes['language']?.toLowerCase() == 'mermaid' &&
            node.markers.length == 2)) {
      yield node;
    } else {
      yield* _mediaNodes(node.children);
    }
  }
}

String _escapeLabel(String text) => text
    .replaceAll(RegExp(r'[\r\n]+'), ' ')
    .replaceAllMapped(RegExp(r'[\\`*_\[\]<>!~]'), (m) => '\\${m[0]}');

String _escapeDestination(String text) =>
    text.replaceAllMapped(RegExp(r'[\\()]'), (m) => '\\${m[0]}');
