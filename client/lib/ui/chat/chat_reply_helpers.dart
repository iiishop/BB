import 'package:dart_markdown/dart_markdown.dart' as md;

import '../../services/chat_markdown_syntax.dart';
import '../../models/chat_models.dart';

/// Display label for the original author in a reply quote or composer bar.
String replyQuoteAuthorLabel(
  ReplyQuote quote,
  String selfAccount, {
  String? selfUserId,
  String? senderId,
}) {
  final String? account = quote.senderAccount;
  if (selfUserId != null
      ? (senderId ?? quote.senderId) == selfUserId
      : account != null && account.isNotEmpty && account == selfAccount) {
    return '我';
  }
  final String? username = quote.senderUsername;
  if (username != null && username.isNotEmpty) {
    return username;
  }
  if (account != null && account.isNotEmpty) {
    return account;
  }
  return '系统消息';
}

/// Compact single-line preview summary for a message being quoted or previewed
/// in a menu / action sheet.
String messageQuotePreview(ChatMessage message) {
  if (message.isSystem) {
    final String text = (message.systemText ?? '').trim();
    return text.isEmpty ? '系统消息' : text.replaceAll(RegExp(r'\s+'), ' ');
  }
  if (message.kind == ChatMessageKind.attachment) {
    final Attachment? attachment = message.attachment;
    if (attachment == null) {
      return '[附件]';
    }
    return '${attachment.kind.previewLabel} ${attachment.filename}'.trim();
  }
  if (message.bodyFormat == 'markdown') {
    return markdownMessageSummary(message.parts);
  }
  final List<String> segments = <String>[];
  bool hasImage = false;
  for (final MessagePart part in message.parts) {
    if (part is TextPart) {
      final String normalized = part.text
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (normalized.isNotEmpty) {
        segments.add(normalized);
      }
    } else if (part is ImagePart) {
      hasImage = true;
    }
  }
  if (segments.isEmpty) {
    return hasImage ? '[图片]' : '';
  }
  final String joined = segments.join(' ');
  return hasImage ? '$joined [图片]' : joined;
}

/// Builds a [ReplyQuote] snapshot from a committed timeline [ChatMessage].
ReplyQuote replyQuoteFromMessage(
  ChatMessage message, {
  required String fallbackAuthor,
}) {
  final bool system = message.isSystem;
  final String? account = system || message.senderAccount.isEmpty
      ? null
      : message.senderAccount;
  final String? username = system
      ? null
      : (message.senderUsername?.isNotEmpty == true
            ? message.senderUsername
            : (fallbackAuthor.isNotEmpty ? fallbackAuthor : account));
  return ReplyQuote(
    messageId: message.id,
    senderAccount: account,
    senderId: message.senderId,
    senderUsername: username,
    preview: messageQuotePreview(message),
  );
}

/// Plain body text eligible for "复制整条" (body text only; excludes quotes,
/// sender headers, and timestamps). Returns null when there is no body text.
String? copyableMessageBodyText(ChatMessage message) {
  if (message.isSystem || message.kind != ChatMessageKind.body) {
    return null;
  }
  if (message.bodyFormat == 'markdown') {
    final text = message.parts
        .map(
          (part) => switch (part) {
            TextPart() => part.text,
            ImagePart() => part.markdownSource ?? '',
          },
        )
        .join();
    return text.isEmpty ? null : text;
  }
  final List<String> texts = <String>[
    for (final MessagePart part in message.parts)
      if (part is TextPart && part.text.isNotEmpty) part.text,
  ];
  if (texts.isEmpty) {
    return null;
  }
  return texts.join('\n');
}

String markdownMessageSummary(Iterable<MessagePart> parts) {
  final source = parts
      .map(
        (part) => switch (part) {
          TextPart() => part.text,
          ImagePart() =>
            part.markdownSource == null ? '\n\n[图片]\n\n' : ' [图片] ',
        },
      )
      .join();
  String plain(md.Node node) {
    if (node is! md.Element) return node.textContent;
    return switch (node.type) {
      'image' => node.attributes['description'] ?? '[图片]',
      'inlineMath' || 'displayMath' => node.attributes['tex'] ?? '',
      'linkReferenceDefinition' => '',
      _ =>
        node.children.isEmpty
            ? node.attributes['text'] ?? node.textContent
            : node.children
                  .map(plain)
                  .join(
                    node.isBlock &&
                            node.children.first is md.Element &&
                            (node.children.first as md.Element).isBlock
                        ? ' '
                        : '',
                  ),
    };
  }

  return chatMarkdown()
      .parse(source)
      .map(plain)
      .join(' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
