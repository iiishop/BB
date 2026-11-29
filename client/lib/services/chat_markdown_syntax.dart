import 'package:dart_markdown/dart_markdown.dart' as md;

md.Markdown chatMarkdown({Iterable<md.Syntax> extensions = const []}) =>
    md.Markdown(
      enableTaskList: true,
      enableEmoji: false,
      extensions: [_MathSyntax(), ...extensions],
    );

Iterable<md.Element> markdownElements(Iterable<md.Node> nodes) sync* {
  for (final node in nodes.whereType<md.Element>()) {
    yield node;
    yield* markdownElements(node.children);
  }
}

class _MathSyntax extends md.InlineSyntax {
  _MathSyntax()
    : super(
        RegExp(
          r'\$\$((?:\\[\s\S]|[^$])+?)\$\$|\$(?!\$)((?:\\[^\n]|[^$\\\n])+?)\$(?!\$)',
        ),
        startCharacter: 36,
      );

  @override
  md.InlineElement? parse(md.InlineParser parser, Match match) {
    final source = match[1] ?? match[2]!;
    if (source.trim().isEmpty) return null;
    final spans = parser.consumeBy(match[0]!.length);
    return md.InlineElement(
      match[1] == null ? 'inlineMath' : 'displayMath',
      attributes: {'tex': source, 'source': match[0]!},
      start: spans.first.start,
      end: spans.last.end,
    );
  }
}
