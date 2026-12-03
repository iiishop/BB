import 'package:flutter/material.dart';

import '../../app.dart';
import '../widgets/app_list_row.dart';

/// Renders the raw GitHub Release body for the update card.
///
/// The body is untrusted input: it may contain HTML, scripts, remote images or
/// links. This widget therefore never interprets HTML, never loads a remote
/// resource and never opens anything on its own. It supports the small Markdown
/// subset that release notes actually use — headings, paragraphs, emphasis,
/// inline code, fenced code, bullet/ordered lists, block quotes, rules and
/// links — and shows every other character literally.
///
/// Links are shown as visible text with their target: opening the target is an
/// explicit user action outside the update surface, so a release note can never
/// turn a check into a navigation or a download.
class ReleaseNotesView extends StatelessWidget {
  const ReleaseNotesView({
    super.key,
    required this.body,
    this.releaseVersion,
    this.emptyPlaceholder = '此版本未提供更新说明',
    this.onOpenLink,
  });

  /// Raw `release.body` exactly as GitHub returned it.
  final String body;

  final String? releaseVersion;

  /// Shown when the release body is empty or whitespace only. The client must
  /// not invent notes for a release that has none.
  final String emptyPlaceholder;

  /// Supplied by the host: called with an `https` target only after the user
  /// explicitly taps the link. When null the link is inert text (no gesture).
  final void Function(String url)? onOpenLink;

  static const String emptyKey = 'update-release-notes-empty';
  static final RegExp _versionHeading = RegExp(
    r'^\s*(#{1,6})\s+(?:BB\s+)?v?(\d+\.\d+\.\d+(?:-[\w.-]+)?)(?:\+[\w.-]+)?\s*$',
  );
  static final RegExp _codeFence = RegExp(r'^\s*```');

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final String? expectedVersion = releaseVersion
        ?.replaceFirst(RegExp(r'^v'), '')
        .split('+')
        .first;
    final List<String> lines = body.trim().split(RegExp(r'\r?\n'));
    final RegExpMatch? heading = _versionHeading.firstMatch(lines.first);
    final String? headingVersion = heading?.group(2);
    final bool hasVersionHeading =
        heading != null &&
        (expectedVersion == null || headingVersion == expectedVersion);
    final List<int> older = <int>[];
    if (hasVersionHeading) {
      // The release workflow publishes the cumulative changelog in order,
      // with each version introduced by a heading at the same level.
      bool inCode = false;
      for (int i = 1; i < lines.length; i++) {
        final String line = lines[i];
        if (_codeFence.hasMatch(line)) {
          inCode = !inCode;
        } else if (!inCode &&
            _versionHeading.firstMatch(line)?.group(1) == heading.group(1)) {
          older.add(i);
        }
      }
    }
    final String current = lines
        .sublist(hasVersionHeading ? 1 : 0, older.firstOrNull ?? lines.length)
        .join('\n')
        .trim();
    final String? version =
        expectedVersion ?? (hasVersionHeading ? headingVersion : null);
    final String headingLabel = version == null ? '更新说明' : '$version 更新说明';
    final ShapeBorder shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.card),
      side: const BorderSide(color: AppColors.border),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpacing.sm,
      children: <Widget>[
        Material(
          color: AppColors.surface,
          shape: shape,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Wrap(
                  spacing: AppSpacing.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Semantics(
                      header: true,
                      child: Text(headingLabel, style: text.titleMedium),
                    ),
                    if (expectedVersion != null)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: AppColors.successSurface,
                          border: Border.all(color: AppColors.successBorder),
                          borderRadius: BorderRadius.circular(AppRadius.brand),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                            vertical: AppSpacing.xs,
                          ),
                          child: Text(
                            '最新版本',
                            style: text.labelSmall?.copyWith(
                              color: AppColors.success,
                              letterSpacing: 0,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                if (current.isEmpty)
                  Text(
                    emptyPlaceholder,
                    key: const ValueKey<String>(emptyKey),
                    style: text.bodyMedium?.copyWith(color: AppColors.inkMuted),
                  )
                else ...<Widget>[
                  Text('来自 Release 原始正文，未经过改写。', style: text.bodySmall),
                  const SizedBox(height: AppSpacing.sm),
                  ..._parseBlocks(context, current),
                ],
              ],
            ),
          ),
        ),
        if (older.isNotEmpty)
          _ReleaseHistory(
            shape: shape,
            label: '更早的更新（${older.length}）',
            bodyBuilder: (context) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (int i = 0; i < older.length; i++) ...<Widget>[
                  if (i > 0) const Divider(color: AppColors.border),
                  ..._parseBlocks(
                    context,
                    lines
                        .sublist(older[i], older.elementAtOrNull(i + 1))
                        .join('\n'),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  List<Widget> _parseBlocks(BuildContext context, String source) {
    final TextTheme text = Theme.of(context).textTheme;
    final List<Widget> blocks = <Widget>[];
    final List<String> lines = source.split(RegExp(r'\r?\n'));
    final StringBuffer paragraph = StringBuffer();
    int index = 0;

    void flushParagraph() {
      if (paragraph.isEmpty) {
        return;
      }
      blocks.add(
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: Text.rich(
            TextSpan(children: _parseInline(paragraph.toString(), text)),
            style: text.bodyLarge,
          ),
        ),
      );
      paragraph.clear();
    }

    while (index < lines.length) {
      final String line = lines[index];
      final String trimmed = line.trimRight();

      if (trimmed.trim().isEmpty) {
        flushParagraph();
        index += 1;
        continue;
      }

      if (_codeFence.hasMatch(trimmed)) {
        flushParagraph();
        // A fence language is display metadata only; nothing loads it.
        final StringBuffer code = StringBuffer();
        index += 1;
        while (index < lines.length && !_codeFence.hasMatch(lines[index])) {
          if (code.isNotEmpty) {
            code.write('\n');
          }
          code.write(lines[index]);
          index += 1;
        }
        // Skip the closing fence; an unterminated fence still shows the text
        // instead of swallowing the rest of the notes.
        if (index < lines.length) {
          index += 1;
        }
        blocks.add(
          Container(
            margin: const EdgeInsets.only(bottom: AppSpacing.sm),
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: AppColors.paper,
              borderRadius: BorderRadius.circular(AppRadius.field),
              border: Border.all(color: AppColors.border),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                code.isEmpty ? ' ' : code.toString(),
                style: text.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: AppColors.ink,
                ),
                textAlign: TextAlign.left,
              ),
            ),
          ),
        );
        continue;
      }

      final RegExpMatch? heading = RegExp(r'^(#{1,6})\s+(.*)$')
          .firstMatch(trimmed.trim());
      if (heading != null) {
        flushParagraph();
        final int level = heading.group(1)!.length;
        blocks.add(
          Padding(
            padding: const EdgeInsets.only(
              top: AppSpacing.xs,
              bottom: AppSpacing.xs,
            ),
            child: Text(
              _plainText(heading.group(2)!),
              style: level <= 2 ? text.titleMedium : text.titleSmall,
            ),
          ),
        );
        index += 1;
        continue;
      }

      if (RegExp(r'^\s{0,3}([-*_])(\s*\1){2,}\s*$').hasMatch(trimmed)) {
        flushParagraph();
        blocks.add(
          const Divider(height: AppSpacing.md, color: AppColors.border),
        );
        index += 1;
        continue;
      }

      final RegExpMatch? bullet = RegExp(r'^\s{0,3}[-*+]\s+(.*)$')
          .firstMatch(trimmed);
      if (bullet != null) {
        flushParagraph();
        blocks.add(
          _ListItem(
            marker: '•',
            spans: _parseInline(bullet.group(1)!, text),
            style: text.bodyLarge,
          ),
        );
        index += 1;
        continue;
      }

      final RegExpMatch? ordered = RegExp(r'^\s{0,3}(\d{1,3})[.)]\s+(.*)$')
          .firstMatch(trimmed);
      if (ordered != null) {
        flushParagraph();
        blocks.add(
          _ListItem(
            marker: '${ordered.group(1)}.',
            spans: _parseInline(ordered.group(2)!, text),
            style: text.bodyLarge,
          ),
        );
        index += 1;
        continue;
      }

      final RegExpMatch? quote = RegExp(r'^\s{0,3}>\s?(.*)$')
          .firstMatch(trimmed);
      if (quote != null) {
        flushParagraph();
        blocks.add(
          Container(
            margin: const EdgeInsets.only(bottom: AppSpacing.sm),
            padding: const EdgeInsets.only(left: AppSpacing.sm),
            decoration: const BoxDecoration(
              border: Border(
                left: BorderSide(color: AppColors.border, width: 3),
              ),
            ),
            child: Text(
              _plainText(quote.group(1)!),
              style: text.bodySmall?.copyWith(
                color: AppColors.inkMuted,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
        );
        index += 1;
        continue;
      }

      if (paragraph.isNotEmpty) {
        paragraph.write(' ');
      }
      paragraph.write(trimmed.trim());
      index += 1;
    }
    flushParagraph();
    return blocks;
  }

  /// Inline Markdown that release notes commonly use. Everything it does not
  /// recognise stays literal text, so `<script>` can only ever be characters on
  /// screen. Images are rendered as their alt text: the update surface does not
  /// fetch remote media.
  List<InlineSpan> _parseInline(String source, TextTheme text) {
    final TextStyle base = text.bodyLarge ?? const TextStyle();
    final List<InlineSpan> spans = <InlineSpan>[];
    final StringBuffer literal = StringBuffer();

    void flushLiteral() {
      if (literal.isEmpty) {
        return;
      }
      spans.add(TextSpan(text: literal.toString(), style: base));
      literal.clear();
    }

    int index = 0;
    while (index < source.length) {
      final String rest = source.substring(index);
      if (rest.startsWith('`')) {
        final int close = rest.indexOf('`', 1);
        if (close > 0) {
          flushLiteral();
          spans.add(
            TextSpan(
              text: rest.substring(1, close),
              style: base.copyWith(
                fontFamily: 'monospace',
                backgroundColor: AppColors.accentSoft,
              ),
            ),
          );
          index += close + 1;
          continue;
        }
      }
      if (rest.startsWith('**') || rest.startsWith('__')) {
        final String marker = rest.substring(0, 2);
        final int close = rest.indexOf(marker, 2);
        if (close > 0) {
          flushLiteral();
          spans.add(
            TextSpan(
              text: _plainText(rest.substring(2, close)),
              style: base.copyWith(fontWeight: FontWeight.w700),
            ),
          );
          index += close + 2;
          continue;
        }
      }
      // Images first: they share the "[...](" prefix with links.
      final RegExpMatch? image = RegExp(r'^!\[([^\]]*)\]\(([^)\s]+)\)')
          .firstMatch(rest);
      if (image != null) {
        flushLiteral();
        spans.add(
          TextSpan(
            text: '[图片：${_plainText(image.group(1)!.trim())}]',
            style: base.copyWith(color: AppColors.inkMuted),
          ),
        );
        index += image.end;
        continue;
      }
      final RegExpMatch? link = RegExp(r'^\[([^\]]+)\]\(([^)\s]+)\)')
          .firstMatch(rest);
      if (link != null) {
        final String target = _plainText(link.group(2)!);
        if (!_isWebLink(target)) {
          // Only http(s) targets are presented as links. Other schemes
          // (javascript:, file:, intent:, ...) stay literal text: the update
          // surface never turns a release note into something actionable.
          literal.write(link.group(0));
          index += link.end;
          continue;
        }
        flushLiteral();
        final String label = _plainText(link.group(1)!);
        final TextStyle labelStyle = base.copyWith(
          color: AppColors.accentDeep,
          fontWeight: FontWeight.w600,
        );
        final TextStyle? targetStyle = text.bodySmall;
        final void Function(String url)? opener = onOpenLink;
        if (opener == null) {
          spans.add(TextSpan(text: label, style: labelStyle));
          if (target != label) {
            spans.add(TextSpan(text: '（$target）', style: targetStyle));
          }
        } else {
          // Only an explicit tap reaches the host, which confirms the exact
          // target before opening it in the browser.
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: InkWell(
                onTap: () => opener(target),
                overlayColor: AppControlState.overlay(AppColors.accentDeep),
                borderRadius: BorderRadius.circular(AppRadius.micro),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.micro,
                  ),
                  child: Text.rich(
                    TextSpan(
                      children: <InlineSpan>[
                        TextSpan(text: label, style: labelStyle),
                        if (target != label)
                          TextSpan(text: '（$target）', style: targetStyle),
                      ],
                    ),
                    style: base,
                  ),
                ),
              ),
            ),
          );
        }
        index += link.end;
        continue;
      }
      literal.write(source[index]);
      index += 1;
    }
    flushLiteral();
    return spans;
  }

  bool _isWebLink(String target) {
    final Uri? uri = Uri.tryParse(target);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// Drops control characters that would break layout; everything else,
  /// including HTML tags, is returned as-is so it is displayed literally.
  String _plainText(String value) {
    return value.replaceAll(
      RegExp(r'[\u0000-\u0008\u000B\u000C\u000E-\u001F]'),
      '',
    );
  }
}

class _ReleaseHistory extends StatefulWidget {
  const _ReleaseHistory({
    required this.shape,
    required this.label,
    required this.bodyBuilder,
  });

  final ShapeBorder shape;
  final String label;
  final WidgetBuilder bodyBuilder;

  @override
  State<_ReleaseHistory> createState() => _ReleaseHistoryState();
}

class _ReleaseHistoryState extends State<_ReleaseHistory>
    with SingleTickerProviderStateMixin {
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: AppMotion.local,
  );
  bool _expanded = false;
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = AppMotion.isReduced(context);
    if (_reduceMotion) _reveal.value = _expanded ? 1 : 0;
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    if (_reduceMotion) {
      _reveal.value = _expanded ? 1 : 0;
    } else if (_expanded) {
      _reveal.animateTo(1, curve: AppMotion.out);
    } else {
      _reveal.animateBack(0, curve: AppMotion.out);
    }
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      shape: widget.shape,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Semantics(
            expanded: _expanded,
            child: TextButton(
              onPressed: _toggle,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
              ),
              child: AppListRow(
                main: Text(widget.label),
                trailing: RotationTransition(
                  turns: _reveal.drive(Tween<double>(begin: 0, end: 0.5)),
                  child: const Icon(Icons.expand_more, size: AppSpacing.lgPlus),
                ),
              ),
            ),
          ),
          if (_expanded || !_reveal.isDismissed)
            AnimatedBuilder(
              animation: _reveal,
              builder: (context, child) => !_expanded && _reveal.isDismissed
                  ? const SizedBox.shrink()
                  : child!,
              child: SizeTransition(
                sizeFactor: _reveal,
                alignment: Alignment.topCenter,
                child: ExcludeFocus(
                  excluding: !_expanded,
                  child: IgnorePointer(
                    ignoring: !_expanded,
                    child: ExcludeSemantics(
                      excluding: !_expanded,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.md,
                          0,
                          AppSpacing.md,
                          AppSpacing.sm,
                        ),
                        child: widget.bodyBuilder(context),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ListItem extends StatelessWidget {
  const _ListItem({required this.marker, required this.spans, this.style});

  final String marker;
  final List<InlineSpan> spans;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(
        bottom: AppSpacing.xs,
        left: AppSpacing.xs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: MediaQuery.textScalerOf(context).scale(AppSpacing.xl),
            child: Text(marker, style: style),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(style: style, children: spans),
              style: style,
            ),
          ),
        ],
      ),
    );
  }
}
