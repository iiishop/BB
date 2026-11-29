import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widget_previews.dart';

import '../../config/app_colors.dart';
import '../../services/chat_markdown_syntax.dart';
import '../../models/mention_span.dart';
import 'chat_markdown.dart';

typedef _Unit = ({int start, int end, int blankLines});

List<_Unit> _units(String text) {
  final lines = <_Unit>[];
  var start = 0;
  for (final breakInText in RegExp(r'\r\n|\n|\r').allMatches(text)) {
    lines.add((start: start, end: breakInText.start, blankLines: 0));
    start = breakInText.end;
  }
  lines.add((start: start, end: text.length, blankLines: 0));
  final blocks =
      markdownElements(chatMarkdown().parse(text))
          .where(
            (node) => const {
              'table',
              'fencedCodeBlock',
              'indentedCodeBlock',
              'displayMath',
              'setextHeading',
            }.contains(node.type),
          )
          .map((node) => (start: node.start.offset, end: node.end.offset))
          .toList()
        ..sort((a, b) => a.start.compareTo(b.start));
  final result = <_Unit>[];
  var blockIndex = 0;
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    while (blockIndex < blocks.length && blocks[blockIndex].end <= line.start) {
      blockIndex++;
    }
    if (blockIndex < blocks.length && blocks[blockIndex].start <= line.end) {
      final block = blocks[blockIndex++];
      while (index + 1 < lines.length && lines[index + 1].start < block.end) {
        index++;
      }
      result.add((start: line.start, end: lines[index].end, blankLines: 0));
    } else if (text.substring(line.start, line.end).trim().isEmpty) {
      var blanks = 1;
      while (index + 1 < lines.length &&
          text
              .substring(lines[index + 1].start, lines[index + 1].end)
              .trim()
              .isEmpty) {
        index++;
        blanks++;
      }
      result.add((
        start: line.start,
        end: lines[index].end,
        blankLines: blanks,
      ));
    } else {
      result.add(line);
    }
  }
  return result;
}

/// Shows real logical lines and atomic Markdown blocks. The composer owns the
/// only draft and holds the global selection. The field edits one projection.
class MarkdownFocusEditor extends StatefulWidget {
  const MarkdownFocusEditor({
    super.key,
    required this.draft,
    required this.focusNode,
    this.mentions = const [],
    this.enabled = true,
    this.compact = false,
    this.compactHint,
    this.fieldKey = inputKey,
    this.contextMenuBuilder = defaultContextMenu,
  });

  final TextEditingController draft;
  final FocusNode focusNode;
  final List<MentionSpan> mentions;
  final bool enabled;
  final bool compact;
  final String? compactHint;
  final Key fieldKey;
  final EditableTextContextMenuBuilder contextMenuBuilder;

  static const inputKey = ValueKey('chat-markdown-source');
  static const previewKey = ValueKey('chat-markdown-preview');

  static Widget defaultContextMenu(BuildContext _, EditableTextState editor) =>
      SystemContextMenu.isSupportedByField(editor)
      ? SystemContextMenu.editableText(editableTextState: editor)
      : AdaptiveTextSelectionToolbar.editableText(editableTextState: editor);

  @override
  State<MarkdownFocusEditor> createState() => _MarkdownFocusEditorState();
}

class _MarkdownFocusEditorState extends State<MarkdownFocusEditor> {
  final _inputKey = GlobalKey();
  late final _SourceController _edit = _SourceController(
    () => widget.mentions,
    () => _start,
  );
  String? _lastText;
  List<_Unit> _rows = const [];
  var _first = 0;
  var _last = 0;
  var _start = 0;
  var _end = 0;
  bool _syncing = false;

  static const _style = TextStyle(
    fontSize: 16,
    height: 1.48,
    color: AppColors.ink,
  );

  @override
  void initState() {
    super.initState();
    _sync();
    _edit.addListener(_write);
    widget.draft.addListener(_read);
  }

  @override
  void didUpdateWidget(covariant MarkdownFocusEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.draft != widget.draft) {
      oldWidget.draft.removeListener(_read);
      widget.draft.addListener(_read);
      _sync();
    }
  }

  @override
  void dispose() {
    widget.draft.removeListener(_read);
    _edit.dispose();
    super.dispose();
  }

  int _rowFor(int offset) {
    final beyond = _rows.indexWhere((row) => offset <= row.end);
    return beyond < 0 ? _rows.length - 1 : beyond;
  }

  void _read() => setState(_sync);

  KeyEventResult _moveBetweenUnits(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent ||
        !_edit.selection.isCollapsed ||
        _edit.value.composing.isValid ||
        HardwareKeyboard.instance.isShiftPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final offset = _edit.selection.extentOffset;
    final key = event.logicalKey;
    final up =
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowLeft;
    final down =
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowRight;
    if (up && offset == 0 && _first > 0) {
      widget.draft.selection = TextSelection.collapsed(
        offset: _rows[_first - 1].end,
      );
      return KeyEventResult.handled;
    }
    if (down && offset == _edit.text.length && _last < _rows.length - 1) {
      widget.draft.selection = TextSelection.collapsed(
        offset: _rows[_last + 1].start,
      );
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _sync() {
    final value = widget.draft.value;
    if (_lastText != value.text) {
      _lastText = value.text;
      _rows = _units(value.text);
    }
    final selection = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    _first = _rowFor(selection.start);
    _last = _rowFor(selection.end);
    if (value.isComposingRangeValid && !value.composing.isCollapsed) {
      final composingStart = _rowFor(value.composing.start);
      final composingEnd = _rowFor(value.composing.end);
      if (composingStart < _first) _first = composingStart;
      if (composingEnd > _last) _last = composingEnd;
    }
    _start = _rows[_first].start;
    _end = _rows[_last].end;
    _syncing = true;
    _edit.value = TextEditingValue(
      text: value.text.substring(_start, _end),
      selection: TextSelection(
        baseOffset: selection.baseOffset - _start,
        extentOffset: selection.extentOffset - _start,
        affinity: selection.affinity,
        isDirectional: selection.isDirectional,
      ),
      composing: value.isComposingRangeValid && !value.composing.isCollapsed
          ? TextRange(
              start: value.composing.start - _start,
              end: value.composing.end - _start,
            )
          : TextRange.empty,
    );
    _syncing = false;
  }

  void _write() {
    if (_syncing) return;
    final value = _edit.value;
    if (!value.selection.isValid) return;
    final previous = widget.draft.value;
    final next = previous.text.replaceRange(_start, _end, value.text);
    widget.draft.value = TextEditingValue(
      text: next,
      selection: TextSelection(
        baseOffset: _start + value.selection.baseOffset,
        extentOffset: _start + value.selection.extentOffset,
        affinity: value.selection.affinity,
        isDirectional: value.selection.isDirectional,
      ),
      composing: value.isComposingRangeValid && !value.composing.isCollapsed
          ? TextRange(
              start: _start + value.composing.start,
              end: _start + value.composing.end,
            )
          : TextRange.empty,
    );
  }

  bool _canDeleteBoundary({required bool forward}) {
    if (!widget.enabled) return false;
    final value = _edit.value;
    if (value.isComposingRangeValid && !value.composing.isCollapsed) {
      return false;
    }
    if (!value.selection.isValid || !value.selection.isCollapsed) {
      return false;
    }
    final offset = value.selection.extentOffset;
    return forward
        ? offset == _edit.text.length && _last < _rows.length - 1
        : offset == 0 && _first > 0;
  }

  void _deleteBoundary({required bool forward}) {
    final text = widget.draft.text;
    late final int deleteStart;
    late final int deleteEnd;
    if (!forward) {
      if (_start >= 2 &&
          text.codeUnitAt(_start - 2) == 0x0D &&
          text.codeUnitAt(_start - 1) == 0x0A) {
        deleteStart = _start - 2;
        deleteEnd = _start;
      } else if (_start >= 1 &&
          (text.codeUnitAt(_start - 1) == 0x0A ||
              text.codeUnitAt(_start - 1) == 0x0D)) {
        deleteStart = _start - 1;
        deleteEnd = _start;
      } else {
        return;
      }
    } else {
      if (_end + 2 <= text.length &&
          text.codeUnitAt(_end) == 0x0D &&
          text.codeUnitAt(_end + 1) == 0x0A) {
        deleteStart = _end;
        deleteEnd = _end + 2;
      } else if (_end < text.length &&
          (text.codeUnitAt(_end) == 0x0A || text.codeUnitAt(_end) == 0x0D)) {
        deleteStart = _end;
        deleteEnd = _end + 1;
      } else {
        return;
      }
    }
    widget.draft.value = TextEditingValue(
      text: text.replaceRange(deleteStart, deleteEnd, ''),
      selection: TextSelection.collapsed(offset: deleteStart),
    );
  }

  void _activate(_Unit row) {
    if (!widget.enabled) return;
    widget.draft.selection = TextSelection.collapsed(offset: row.start);
    widget.focusNode.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _inputKey.currentContext;
      if (context != null) Scrollable.ensureVisible(context);
    });
  }

  Widget _render(_Unit row) {
    final source = widget.draft.text.substring(row.start, row.end);
    final nodes = chatMarkdown().parse(source);
    final code = markdownElements(nodes).any(
      (node) => const {
        'codeSpan',
        'fencedCodeBlock',
        'indentedCodeBlock',
        'inlineMath',
        'displayMath',
      }.contains(node.type),
    );
    final objects = MarkdownObjects(source);
    final preview = StringBuffer();
    var offset = row.start;
    if (!code) {
      for (final mention in widget.mentions) {
        if (mention.start < offset || mention.end > row.end) continue;
        preview.write(widget.draft.text.substring(offset, mention.start));
        preview.write(
          objects.add(
            Text(
              mention.label,
              style: _style.copyWith(
                color: AppColors.accentDeep,
                backgroundColor: AppColors.accentSoft,
              ),
            ),
          ),
        );
        offset = mention.end;
      }
    }
    preview.write(widget.draft.text.substring(offset, row.end));
    return ChatMarkdown(
      key: MarkdownFocusEditor.previewKey,
      nodes: offset == row.start ? nodes : objects.parse(preview.toString()),
      style: _style,
      objects: objects,
      editPreview: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = Focus(
      skipTraversal: true,
      onKeyEvent: _moveBetweenUnits,
      child: _buildRows(),
    );
    return widget.compact
        ? ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 116),
            child: SingleChildScrollView(child: rows),
          )
        : rows;
  }

  Widget _buildRows() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final (index, row) in _rows.indexed)
        if (index == _first)
          Container(
            key: _inputKey,
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 1 : 9,
              vertical: 4,
            ),
            decoration: widget.compact
                ? null
                : BoxDecoration(
                    color: AppColors.surface.withValues(alpha: 0.6),
                    border: Border.all(
                      color: AppColors.accent.withValues(alpha: 0.38),
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Actions(
                  actions: <Type, Action<Intent>>{
                    DeleteCharacterIntent: _BoundaryDeleteAction(
                      canHandle: (forward) =>
                          _canDeleteBoundary(forward: forward),
                      onBoundary: (forward) =>
                          _deleteBoundary(forward: forward),
                    ),
                  },
                  child: TextField(
                    key: widget.fieldKey,
                    controller: _edit,
                    focusNode: widget.focusNode,
                    enabled: widget.enabled,
                    contextMenuBuilder: widget.contextMenuBuilder,
                    style: _style,
                    maxLines: null,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      hintText: widget.compactHint ?? '输入消息…',
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      disabledBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 3),
                    ),
                  ),
                ),
                if (!widget.compact && _edit.text.isNotEmpty)
                  const Positioned(
                    top: -10,
                    right: 0,
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: AppColors.surface),
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 3),
                        child: Text(
                          '源码',
                          style: TextStyle(
                            fontSize: 9,
                            color: AppColors.accentDeep,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          )
        else if (index < _first || index > _last)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _activate(row),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
              child: row.blankLines == 0
                  ? _render(row)
                  : Center(
                      child: Text(
                        row.blankLines == 1 ? ' ' : '${row.blankLines} 个空行',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.inkMuted,
                        ),
                      ),
                    ),
            ),
          ),
    ],
  );
}

class _BoundaryDeleteAction extends Action<DeleteCharacterIntent> {
  _BoundaryDeleteAction({required this.canHandle, required this.onBoundary});

  final bool Function(bool forward) canHandle;
  final void Function(bool forward) onBoundary;

  @override
  bool get isActionEnabled => callingAction?.isActionEnabled ?? true;

  @override
  bool isEnabled(DeleteCharacterIntent intent) =>
      canHandle(intent.forward) || (callingAction?.isEnabled(intent) ?? false);

  @override
  bool consumesKey(DeleteCharacterIntent intent) =>
      callingAction?.consumesKey(intent) ?? true;

  @override
  Object? invoke(DeleteCharacterIntent intent) {
    if (canHandle(intent.forward)) {
      onBoundary(intent.forward);
      return null;
    }
    return callingAction?.invoke(intent);
  }
}

class _SourceController extends TextEditingController {
  _SourceController(this.mentions, this.sourceOffset);
  final List<MentionSpan> Function() mentions;
  final int Function() sourceOffset;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (withComposing &&
        value.isComposingRangeValid &&
        !value.composing.isCollapsed) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final spans = <TextSpan>[];
    var cursor = 0;
    final offset = sourceOffset();
    for (final mention in mentions()) {
      final start = mention.start - offset;
      final end = mention.end - offset;
      if (start < cursor ||
          end > text.length ||
          text.substring(start, end) != mention.label) {
        continue;
      }
      spans.add(TextSpan(text: text.substring(cursor, start)));
      spans.add(
        TextSpan(
          text: mention.label,
          style: const TextStyle(
            color: AppColors.accentDeep,
            backgroundColor: AppColors.accentSoft,
          ),
        ),
      );
      cursor = end;
    }
    return TextSpan(
      style: style,
      children: [
        ...spans,
        TextSpan(text: text.substring(cursor)),
      ],
    );
  }
}

@Preview(name: 'Markdown 专注编辑', group: '聊天', size: Size(390, 480))
Widget markdownFocusPreview() => const MaterialApp(home: _FocusPreview());

class _FocusPreview extends StatefulWidget {
  const _FocusPreview();
  @override
  State<_FocusPreview> createState() => _FocusPreviewState();
}

class _FocusPreviewState extends State<_FocusPreview> {
  final focus = FocusNode();
  final draft = TextEditingController(
    text: '# 周末看展\n从 **2 号厅** 门口集合。\n\n\n| 时间 | 位置 |\n| --- | --- |\n| 14:00 | 2 号厅 |\n\n- [x] 预约已确认',
  )..selection = const TextSelection.collapsed(offset: 8);

  @override
  void dispose() {
    draft.dispose();
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.paper,
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: MarkdownFocusEditor(draft: draft, focusNode: focus),
    ),
  );
}
