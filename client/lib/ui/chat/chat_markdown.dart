import 'dart:async';

import 'package:dart_markdown/dart_markdown.dart' as md;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:highlight/highlight.dart' as syntax;
import 'package:url_launcher/url_launcher.dart';

import '../../app.dart';
import '../../services/chat_markdown_syntax.dart';
import '../../services/mermaid_snapshot.dart';
import '../widgets/app_copy_button.dart';
import 'bubble_text.dart';

/// Keeps trusted attachments and mentions out of the Markdown language itself.
class MarkdownObjects {
  MarkdownObjects(String source) {
    while (source.contains(_prefix)) {
      _prefix += '\uE000';
    }
  }

  String _prefix = '\uE000';
  final Map<String, Widget> _widgets = {};

  String add(Widget child) {
    final key = '$_prefix${_widgets.length}\uE001';
    _widgets[key] = child;
    return key;
  }

  List<md.Node> parse(String text) =>
      chatMarkdown(extensions: [_ObjectSyntax(_widgets.keys)]).parse(text);

  Widget? operator [](String? key) => _widgets[key];
}

class _ObjectSyntax extends md.InlineSyntax {
  _ObjectSyntax(Iterable<String> keys)
    : super(
        RegExp(keys.isEmpty ? r'(?!)' : keys.map(RegExp.escape).join('|')),
        startCharacter: 0xE000,
      );

  @override
  md.InlineElement parse(md.InlineParser parser, Match match) {
    final value = match[0]!;
    final spans = parser.consumeBy(value.length);
    return md.InlineElement(
      'bbObject',
      attributes: {'key': value},
      start: spans.first.start,
      end: spans.last.end,
    );
  }
}

typedef MermaidSnapshotRenderer = Future<MermaidSnapshotResult> Function(
  String source,
  Duration timeout,
);

/// Renders the same syntax tree for chat bubbles and inactive draft blocks.
class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown({
    super.key,
    required this.nodes,
    required this.style,
    this.objects,
    this.editPreview = false,
    this.mermaidRenderer,
  });

  final List<md.Node> nodes;
  final TextStyle style;
  final MarkdownObjects? objects;
  final bool editPreview;
  final MermaidSnapshotRenderer? mermaidRenderer;

  @override
  Widget build(BuildContext context) => _blocks(nodes);

  Widget _blocks(Iterable<md.Node> nodes) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final node in nodes)
        if (node is! md.Element || node.type != 'linkReferenceDefinition')
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.micro),
            child: _block(node),
          ),
    ],
  );

  Widget _block(md.Node node) {
    if (node is! md.Element) return Text(node.textContent, style: style);
    final children = node.children;
    switch (node.type) {
      case 'paragraph':
        if (children.length == 1 && children.first is md.Element) {
          final only = children.first as md.Element;
          if (only.type == 'displayMath') return _math(only, display: true);
          if (only.type == 'bbObject') {
            return objects?[only.attributes['key']] ?? const SizedBox.shrink();
          }
        }
        return _paragraph(children, style);
      case 'atxHeading':
      case 'setextHeading':
        final level = int.tryParse(node.attributes['level'] ?? '') ?? 1;
        return _paragraph(
          children,
          style.copyWith(
            fontWeight: FontWeight.w600,
            fontSize:
                (style.fontSize ?? 16) +
                switch (level) {
                  1 => 8,
                  2 => 4,
                  3 => 2,
                  _ => 0,
                },
            height: 1.35,
          ),
        );
      case 'blockquote':
      case 'fencedBlockquote':
        return Container(
          decoration: const BoxDecoration(
            border: Border(left: BorderSide(color: AppColors.border, width: 3)),
          ),
          padding: const EdgeInsets.only(left: 8),
          child: _blocks(children),
        );
      case 'bulletList':
      case 'orderedList':
        var number = int.tryParse(node.attributes['start'] ?? '') ?? 1;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final item in children.whereType<md.Element>())
              Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 6, top: 2),
                    child: item.attributes.containsKey('taskListItem')
                        ? Icon(
                            item.attributes['taskListItem'] == 'checked'
                                ? Icons.check_box
                                : Icons.check_box_outline_blank,
                            size: 15,
                            color: AppColors.accentDeep,
                            semanticLabel:
                                item.attributes['taskListItem'] == 'checked'
                                ? '已完成'
                                : '未完成',
                          )
                        : Text(
                            node.type == 'orderedList' ? '${number++}.' : '•',
                            style: style,
                          ),
                  ),
                  Flexible(child: _blocks(item.children)),
                ],
              ),
          ],
        );
      case 'fencedCodeBlock':
      case 'indentedCodeBlock':
        final language = node.attributes['language'] ?? '';
        final code = node.textContent;
        final block = _CodeBlock(code: code, language: language, style: style);
        if (editPreview && language.toLowerCase() == 'mermaid') {
          return _MermaidPreview(
            code: code,
            style: style,
            fallback: block,
            render: mermaidRenderer,
          );
        }
        return block;
      case 'table':
        final rows = children
            .whereType<md.Element>()
            .expand((group) => group.children.whereType<md.Element>())
            .toList();
        if (rows.isEmpty || rows.first.children.isEmpty) {
          return Text(node.textContent, style: style);
        }
        return _BlockFrame(
          child: MarkdownHorizontal(
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: const TableBorder(
                horizontalInside: BorderSide(color: AppColors.border),
              ),
              children: [
                for (final (index, row) in rows.indexed)
                  TableRow(
                    decoration: index == 0
                        ? const BoxDecoration(color: AppColors.paper)
                        : null,
                    children: [
                      for (final cell in row.children.whereType<md.Element>())
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          child: _paragraph(
                            cell.children,
                            style.copyWith(
                              fontSize: 13,
                              fontWeight: index == 0 ? FontWeight.bold : null,
                            ),
                            softWrap: false,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        );
      case 'thematicBreak':
        return const Divider(height: 9, color: AppColors.border);
      default:
        return node.isBlock && children.isNotEmpty
            ? _blocks(children)
            : _paragraph([node], style);
    }
  }

  Widget _paragraph(
    Iterable<md.Node> nodes,
    TextStyle style, {
    bool softWrap = true,
  }) => BubbleText(
    child: Text.rich(
      TextSpan(
        style: style,
        children: [for (final node in nodes) _inline(node, style)],
      ),
      softWrap: softWrap,
      textAlign: TextAlign.left,
    ),
  );

  InlineSpan _inline(md.Node node, TextStyle style) {
    if (node is! md.Element) {
      return TextSpan(text: node.textContent, style: style);
    }
    switch (node.type) {
      case 'bbObject':
        final content = objects?[node.attributes['key']];
        if (content == null) return const TextSpan();
        return _inlineWidget(content);
      case 'inlineMath':
      case 'displayMath':
        return _inlineWidget(_math(node, display: false));
      case 'link':
      case 'autolink':
      case 'image':
        final destination = node.attributes['destination'] ?? '';
        final label =
            node.attributes['description'] ??
            node.attributes['text'] ??
            node.textContent;
        final uri = Uri.tryParse(destination);
        final canOpen =
            !editPreview &&
            uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty;
        if (!canOpen) {
          return TextSpan(
            text: label.isEmpty ? destination : label,
            style: style,
          );
        }
        final linkStyle = style.copyWith(
          color: AppColors.accentDeep,
          decoration: TextDecoration.underline,
        );
        return _inlineWidget(
          Semantics(
            link: true,
            child: InkWell(
              onTap: () => unawaited(_openExternal(uri)),
              child: BubbleText(
                child: Text(
                  label.isEmpty ? destination : label,
                  style: linkStyle,
                ),
              ),
            ),
          ),
        );
      case 'codeSpan':
        return TextSpan(
          text: node.textContent,
          style: style.copyWith(
            fontFamily: 'monospace',
            fontSize: 14,
            height: 1.5,
            backgroundColor: AppColors.paper,
          ),
        );
      case 'hardLineBreak':
      case 'softLineBreak':
        return const TextSpan(text: '\n');
    }
    final emphasis = switch (node.type) {
      'emphasis' => style.copyWith(fontStyle: FontStyle.italic),
      'strongEmphasis' => style.copyWith(fontWeight: FontWeight.bold),
      'strikethrough' => style.copyWith(decoration: TextDecoration.lineThrough),
      _ => style,
    };
    return node.children.isEmpty
        ? TextSpan(text: node.textContent, style: emphasis)
        : TextSpan(
            children: [
              for (final child in node.children) _inline(child, emphasis),
            ],
          );
  }

  WidgetSpan _inlineWidget(Widget child) => WidgetSpan(
    alignment: PlaceholderAlignment.middle,
    // Text.rich already applies its font's scaling to the whole placeholder.
    child: MediaQuery.withNoTextScaling(child: child),
  );

  Widget _math(md.Element node, {required bool display}) {
    final formula = Math.tex(
      node.attributes['tex']!,
      mathStyle: display ? MathStyle.display : MathStyle.text,
      textStyle: style,
      onErrorFallback: (_) => Text(node.attributes['source']!, style: style),
    );
    return display
        ? _BlockFrame(
            child: MarkdownHorizontal(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                child: formula,
              ),
            ),
          )
        : formula;
  }
}

Future<void> _openExternal(Uri uri) async {
  try {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on PlatformException {
    // No HTTP or file access in the client if the platform cannot open it.
  }
}

class _BlockFrame extends StatelessWidget {
  const _BlockFrame({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: AppColors.paper,
      border: Border.all(color: AppColors.border),
      borderRadius: BorderRadius.circular(AppRadius.media),
    ),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.media),
      child: child,
    ),
  );
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock({
    required this.code,
    required this.language,
    required this.style,
  });
  final String code;
  final String language;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final codeStyle = style.copyWith(
      fontFamily: 'monospace',
      fontSize: 14,
      height: 1.5,
    );
    final displayed = code.endsWith('\n')
        ? code.substring(0, code.length - 1)
        : code;
    List<syntax.Node>? tokens;
    if (language.isNotEmpty && language.toLowerCase() != 'mermaid') {
      try {
        tokens = syntax.highlight
            .parse(displayed, language: language.toLowerCase())
            .nodes;
      } on ArgumentError {
        tokens = null;
      } on StateError {
        tokens = null;
      }
    }

    return _BlockFrame(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  language.isEmpty ? 'TEXT' : language.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              AppCopyButton(
                text: code,
                tooltip: '复制本块',
                iconSize: 15,
                style: IconButton.styleFrom(
                  minimumSize: const Size(36, 34),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
          const Divider(height: 1, color: AppColors.border),
          MarkdownHorizontal(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.sm),
              child: BubbleText(
                child: Text.rich(
                  TextSpan(
                    style: codeStyle,
                    text: tokens == null ? displayed : null,
                    children: tokens?.map(_token).toList(),
                  ),
                  softWrap: false,
                  textAlign: TextAlign.left,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  TextSpan _token(syntax.Node token) => TextSpan(
    text: token.value,
    style: TextStyle(
      // G-05 / C-01: The code palette only highlights syntax in user content.
      color: switch (token.className) {
        'keyword' || 'built_in' || 'type' => const Color(0xFF6D4183),
        'string' || 'regexp' => AppColors.accentDeep,
        'number' || 'literal' => const Color(0xFF94531A),
        'comment' => AppColors.inkMuted,
        'title' || 'function' => const Color(0xFF315D93),
        _ => null,
      },
    ),
    children: token.children?.map(_token).toList(),
  );
}

class _MermaidPreview extends StatefulWidget {
  const _MermaidPreview({
    required this.code,
    required this.style,
    required this.fallback,
    this.render,
  });
  final String code;
  final TextStyle style;
  final Widget fallback;
  final MermaidSnapshotRenderer? render;

  @override
  State<_MermaidPreview> createState() => _MermaidPreviewState();
}

class _MermaidPreviewState extends State<_MermaidPreview> {
  int _token = 0;
  MermaidSnapshotResult? _outcome;
  late Future<Uint8List?> _image = _render();

  Future<Uint8List?> _render() async {
    final token = ++_token;
    final outcome = await (widget.render ?? renderMermaidSnapshotDetail)(
      widget.code,
      const Duration(seconds: 20),
    );
    if (token == _token && mounted) {
      _outcome = outcome;
    }
    return outcome.bytes;
  }

  @override
  void didUpdateWidget(covariant _MermaidPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.code != oldWidget.code || widget.render != oldWidget.render) {
      _outcome = null;
      _image = _render();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _image,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return widget.fallback;
      }
      if (snapshot.data != null) {
        return Image.memory(snapshot.data!, fit: BoxFit.contain);
      }
      final outcome = _outcome;
      final message = outcome?.errorMessage?.trim();
      final detail = message != null && message.isNotEmpty
          ? '$message · 不影响其余块'
          : '不影响其余块';
      return switch (outcome?.status) {
        MermaidSnapshotStatus.syntaxError => _MermaidNoticeBlock(
          code: widget.code,
          style: widget.style,
          icon: Icons.error_outline_rounded,
          title: outcome?.line == null
              ? 'Mermaid 语法错误'
              : 'Mermaid 语法错误 · 第 ${outcome!.line} 行',
          detail: detail,
          accent: AppColors.danger,
          surface: AppColors.dangerSurface,
          border: AppColors.dangerBorder,
          codeColor: AppColors.ink,
        ),
        MermaidSnapshotStatus.sizeLimit => _MermaidNoticeBlock(
          code: widget.code,
          style: widget.style,
          icon: Icons.aspect_ratio_rounded,
          title: 'Mermaid 超出尺寸限制',
          detail: message != null && message.isNotEmpty
              ? '$message · 发送时将保留源码 · 不影响其余块'
              : '图表超出本地渲染尺寸上限 · 发送时将保留源码 · 不影响其余块',
          accent: AppColors.warning,
          surface: AppColors.warningSurface,
          border: AppColors.warningBorder,
        ),
        MermaidSnapshotStatus.timeout => _MermaidNoticeBlock(
          code: widget.code,
          style: widget.style,
          icon: Icons.schedule_rounded,
          title: 'Mermaid 准备超时',
          detail: '预览准备超时 · 不影响其余块',
          accent: AppColors.warning,
          surface: AppColors.warningSurface,
          border: AppColors.warningBorder,
        ),
        MermaidSnapshotStatus.failed ||
        MermaidSnapshotStatus.ok ||
        null => _MermaidNoticeBlock(
          code: widget.code,
          style: widget.style,
          icon: Icons.info_outline_rounded,
          title: 'Mermaid 预览未完成',
          detail: detail,
          accent: AppColors.inkMuted,
          surface: AppColors.paper,
          border: AppColors.border,
        ),
      };
    },
  );
}

class _MermaidNoticeBlock extends StatelessWidget {
  const _MermaidNoticeBlock({
    required this.code,
    required this.style,
    required this.icon,
    required this.title,
    required this.detail,
    required this.accent,
    required this.surface,
    required this.border,
    this.codeColor = AppColors.ink,
  });

  final String code;
  final TextStyle style;
  final IconData icon;
  final String title;
  final String detail;
  final Color accent;
  final Color surface;
  final Color border;
  final Color codeColor;

  @override
  Widget build(BuildContext context) {
    final displayed = code.endsWith('\n')
        ? code.substring(0, code.length - 1)
        : code;
    final codeStyle = style.copyWith(
      fontFamily: 'monospace',
      fontSize: AppFontSize.secondary,
      color: codeColor,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: surface,
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              child: Row(
                children: [
                  Icon(icon, size: 15, color: accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: border.withValues(alpha: 0.7)),
            MarkdownHorizontal(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Text(displayed, softWrap: false, style: codeStyle),
              ),
            ),
            Divider(height: 1, color: border.withValues(alpha: 0.55)),
            Padding(
              padding: const EdgeInsets.fromLTRB(9, 4, 7, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      detail,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppFontSize.meta,
                        color: AppColors.inkMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  AppCopyButton(
                    text: code,
                    tooltip: '复制本块',
                    builder: (context, copy, icon) => OutlinedButton.icon(
                      onPressed: copy,
                      icon: icon,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        minimumSize: const Size(0, 28),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        side: BorderSide(color: border),
                        backgroundColor: AppColors.surface.withValues(
                          alpha: 0.75,
                        ),
                        foregroundColor: accent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(7),
                        ),
                        textStyle: const TextStyle(
                          fontSize: AppFontSize.meta,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      label: const Text('复制源码'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MarkdownHorizontal extends StatefulWidget {
  const MarkdownHorizontal({super.key, required this.child});
  final Widget child;

  @override
  State<MarkdownHorizontal> createState() => _MarkdownHorizontalState();
}

class _MarkdownHorizontalState extends State<MarkdownHorizontal> {
  final controller = ScrollController();
  MarkdownDragScope? scope;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = context
        .dependOnInheritedWidgetOfExactType<MarkdownDragScope>();
    if (next == scope) return;
    scope?.drag._viewports.remove(this);
    scope = next;
    scope?.drag._viewports.add(this);
  }

  @override
  void dispose() {
    scope?.drag._viewports.remove(this);
    controller.dispose();
    super.dispose();
  }

  bool hit(Offset position) {
    final box = context.findRenderObject();
    return box is RenderBox &&
        box.hasSize &&
        (Offset.zero & box.size).contains(box.globalToLocal(position));
  }

  void scroll(double delta) {
    if (!controller.hasClients) return;
    final position = controller.position;
    controller.jumpTo(
      (position.pixels - delta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerSignal: (event) {
      if (scope == null ||
          event is! PointerScrollEvent ||
          event.scrollDelta.dx == 0) {
        return;
      }
      GestureBinding.instance.pointerSignalResolver.register(
        event,
        (_) => scroll(-event.scrollDelta.dx),
      );
    },
    child: Scrollbar(
      controller: controller,
      thumbVisibility: true,
      scrollbarOrientation: ScrollbarOrientation.bottom,
      thickness: 4,
      radius: const Radius.circular(4),
      interactive: false,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          key: const ValueKey('chat-markdown-horizontal'),
          scrollDirection: Axis.horizontal,
          controller: controller,
          physics: scope == null ? null : const NeverScrollableScrollPhysics(),
          child: widget.child,
        ),
      ),
    ),
  );
}

class MarkdownDragScope extends InheritedWidget {
  const MarkdownDragScope({
    super.key,
    required this.drag,
    required super.child,
  });
  final MarkdownDrag drag;

  @override
  bool updateShouldNotify(MarkdownDragScope oldWidget) =>
      oldWidget.drag != drag;
}

/// The pointer's starting position decides the owner for this entire drag.
class MarkdownDrag {
  final Set<_MarkdownHorizontalState> _viewports = {};
  _MarkdownHorizontalState? _hit;
  bool _left = false;
  bool _right = false;
  bool? _claimed;

  bool hitsViewport(Offset global) =>
      _viewports.any((viewport) => viewport.hit(global));

  void begin(Offset global) {
    _claimed = null;
    _hit = null;
    for (final viewport in _viewports) {
      if (!viewport.controller.hasClients || !viewport.hit(global)) continue;
      final position = viewport.controller.position;
      _hit = viewport;
      _left = position.maxScrollExtent - position.pixels > 0.5;
      _right = position.pixels - position.minScrollExtent > 0.5;
      break;
    }
  }

  bool move(double dx) {
    if (dx == 0) return _claimed ?? false;
    _claimed ??= _hit != null && (dx < 0 ? _left : _right);
    if (_claimed!) _hit?.scroll(dx);
    return _claimed!;
  }

  bool get claimed => _claimed ?? false;
}
