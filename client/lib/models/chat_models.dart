/// Shared pure-Dart chat models for STEP-3.
///
/// These mirror `server/contract/chat-local-schema.json` (R2) plus the R3
/// presentation/event additions. The client never invents server fields: every
/// parser rejects malformed payloads with a [FormatException] that the service
/// layer maps to `upstream_unavailable`.
library;

import 'conversation_models.dart';
import 'federation_refs.dart';
import 'send_capability.dart';
import 'voice_call.dart';

export 'conversation_models.dart';
export 'federation_refs.dart';

/// Who may read a message pair. Accounts are the eight-digit social identity.
const int chatMaxMessageBytes = 64 * 1024;

/// Server-side cap for one uploaded file.
const int chatMaxUploadBytes = 32 * 1024 * 1024;

/// Local event schema version for the durable client feed.
const int localEventVersion = 1;

final RegExp messageIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,200}$');

bool isValidMessageId(String value) => messageIdPattern.hasMatch(value);

enum ChatMessageKind {
  body,
  attachment,
  system;

  static ChatMessageKind? tryParse(Object? value) {
    return switch (value) {
      'body' => ChatMessageKind.body,
      'attachment' => ChatMessageKind.attachment,
      'system' => ChatMessageKind.system,
      _ => null,
    };
  }

  String get wire => name;
}

/// Structured system event carried inside a [ChatMessageKind.system] entry.
sealed class SystemMessageEvent {
  const SystemMessageEvent();

  String get type;

  Map<String, dynamic> toJson();

  static SystemMessageEvent fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('system event must be an object');
    }
    return switch (json['type']) {
      'member.joined' => _parseMemberJoined(json),
      'text' => const PlainSystemMessageEvent(),
      'group.renamed' => _parseGroupRenamed(json),
      'group.announcement_published' => GroupAnnouncementPublishedSystemEvent(
        json['announcement_id'] as String,
      ),
      _ => throw const FormatException('unsupported system event type'),
    };
  }

  static MemberJoinedSystemEvent _parseMemberJoined(Map<String, dynamic> json) {
    final Object? account = json['account'];
    final Object? username = json['username'];
    if (account is! String || !isValidAccount(account) || username is! String) {
      throw const FormatException('member.joined has invalid fields');
    }
    return MemberJoinedSystemEvent(account: account, username: username);
  }

  static GroupRenamedSystemEvent _parseGroupRenamed(Map<String, dynamic> json) {
    final Object? oldName = json['old_name'];
    final Object? newName = json['new_name'];
    if (oldName is! String || newName is! String) {
      throw const FormatException('group.renamed has invalid fields');
    }
    return GroupRenamedSystemEvent(oldName: oldName, newName: newName);
  }
}

class GroupAnnouncementPublishedSystemEvent extends SystemMessageEvent {
  const GroupAnnouncementPublishedSystemEvent(this.announcementId);

  final String announcementId;

  @override
  String get type => 'group.announcement_published';

  @override
  Map<String, dynamic> toJson() => {
    'type': type,
    'announcement_id': announcementId,
  };
}

class PlainSystemMessageEvent extends SystemMessageEvent {
  const PlainSystemMessageEvent();

  @override
  String get type => 'text';

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'type': type};
}

class MemberJoinedSystemEvent extends SystemMessageEvent {
  const MemberJoinedSystemEvent({
    required this.account,
    required this.username,
  });

  final String account;
  final String username;

  @override
  String get type => 'member.joined';

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': type,
    'account': account,
    'username': username,
  };
}

class GroupRenamedSystemEvent extends SystemMessageEvent {
  const GroupRenamedSystemEvent({required this.oldName, required this.newName});

  final String oldName;
  final String newName;

  @override
  String get type => 'group.renamed';

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': type,
    'old_name': oldName,
    'new_name': newName,
  };
}

enum AttachmentKind {
  image,
  video,
  audio,
  document,
  other;

  static AttachmentKind? tryParse(Object? value) {
    return switch (value) {
      'image' => AttachmentKind.image,
      'video' => AttachmentKind.video,
      'audio' => AttachmentKind.audio,
      'document' => AttachmentKind.document,
      'other' => AttachmentKind.other,
      _ => null,
    };
  }

  String get wire => name;

  /// Cache subdirectory and download classification.
  String get cacheDirectory => switch (this) {
    AttachmentKind.image => 'images',
    AttachmentKind.video => 'videos',
    AttachmentKind.audio => 'audio',
    AttachmentKind.document => 'documents',
    AttachmentKind.other => 'other',
  };

  /// Short list-preview placeholder from the contract.
  String get previewLabel => switch (this) {
    AttachmentKind.image => '[图片]',
    AttachmentKind.video => '[视频]',
    AttachmentKind.audio => '[音频]',
    AttachmentKind.image ||
    AttachmentKind.document ||
    AttachmentKind.other => '[文件]',
  };
}

enum Presence {
  online,
  offline,
  unknown;

  static Presence tryParse(Object? value) {
    return switch (value) {
      'online' => Presence.online,
      'offline' => Presence.offline,
      _ => Presence.unknown,
    };
  }

  String get wire => name;
}

sealed class BodySendPart {
  const BodySendPart();
  Map<String, dynamic> toJson();
}

/// An account selection in a send request. History contains its rendered text.
class MentionSendPart extends BodySendPart {
  const MentionSendPart(this.account, {this.userId});

  final String account;
  final String? userId;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'mention',
    'account': account,
    'user_id': ?userId,
  };
}

/// Editor selections indexed within one original text part.
class MentionedTextSendPart extends BodySendPart {
  const MentionedTextSendPart(this.text, this.mentions);

  final String text;
  final List<MessageMention> mentions;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'text',
    'text': text,
    'mentions': mentions.map((mention) => mention.toJson()).toList(),
  };
}

/// One ordered body segment. STEP-3 keeps text and image positions intact.
sealed class MessagePart extends BodySendPart {
  const MessagePart();

  /// Deterministic identity used by presentation receipts.
  String get digestKey;

  static MessagePart? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      return null;
    }
    return switch (json['type']) {
      'text' =>
        json['text'] is String ? TextPart(json['text'] as String) : null,
      'image' =>
        json['media_id'] is String &&
                (json['markdown_source'] == null ||
                    json['markdown_source'] is String)
            ? ImagePart(
                json['media_id'] as String,
                markdownSource: json['markdown_source'] as String?,
                filename: json['filename'] is String
                    ? json['filename'] as String
                    : null,
                byteSize: _positiveImageInt(json['byte_size']),
                width: _positiveImageInt(json['width']),
                height: _positiveImageInt(json['height']),
              )
            : null,
      'mention' => switch ((json['account'], json['text'])) {
        (final String account, final String text)
            when isValidAccount(account) && text.startsWith('@') =>
          MentionPart(account, text),
        _ => null,
      },
      _ => null,
    };
  }

  static String digestOf(Iterable<MessagePart> parts) =>
      parts.map((MessagePart part) => part.digestKey).join('\u0001');
}

/// A bound account and its visible range in a [TextPart], in Dart string units.
///
class MessageMention {
  const MessageMention({
    required this.account,
    required this.start,
    required this.end,
  });

  final String account;
  final int start;
  final int end;

  Map<String, dynamic> toJson() => {
    'account': account,
    'start': start,
    'end': end,
  };
}

class TextPart extends MessagePart {
  const TextPart(this.text, {this.mentions = const <MessageMention>[]});

  final String text;
  final List<MessageMention> mentions;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'text',
    'text': text,
  };

  @override
  String get digestKey => 'text:$text';
}

class MentionPart extends TextPart {
  const MentionPart(this.account, super.text);

  final String account;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'mention',
    'account': account,
    'text': text,
  };

  @override
  String get digestKey => 'mention:$account:$text';
}

class ImagePart extends MessagePart {
  const ImagePart(
    this.mediaId, {
    this.markdownSource,
    this.filename,
    this.byteSize,
    this.width,
    this.height,
  });

  final String mediaId;
  final String? markdownSource;
  final String? filename;
  final int? byteSize;
  final int? width;
  final int? height;

  double? get aspectRatio {
    final w = width;
    final h = height;
    return w != null && h != null && w > 0 && h > 0 ? w / h : null;
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    ...toSendJson(),
    'filename': ?filename,
    'byte_size': ?byteSize,
    'width': ?width,
    'height': ?height,
  };

  Map<String, dynamic> toSendJson() => <String, dynamic>{
    'type': 'image',
    'media_id': mediaId,
    'markdown_source': ?markdownSource,
  };

  @override
  String get digestKey => markdownSource == null
      ? 'image:$mediaId'
      : 'image:$mediaId:$markdownSource';
}

int? _positiveImageInt(Object? value) =>
    value is int && value > 0 ? value : null;

/// Metadata for an independent attachment message.
class Attachment {
  const Attachment({
    required this.mediaId,
    required this.kind,
    required this.filename,
    required this.mimeType,
    required this.byteSize,
    this.coverMediaId,
    this.width,
    this.height,
  });

  final String mediaId;
  final AttachmentKind kind;
  final String filename;
  final String mimeType;
  final int byteSize;
  final String? coverMediaId;
  final int? width;
  final int? height;

  bool get opensExternally =>
      kind == AttachmentKind.document || kind == AttachmentKind.other;

  bool get isPdf {
    final String mime = mimeType.toLowerCase();
    return mime == 'application/pdf' ||
        (mime == 'application/octet-stream' &&
            filename.toLowerCase().endsWith('.pdf'));
  }

  factory Attachment.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('attachment must be an object');
    }
    final AttachmentKind? kind = AttachmentKind.tryParse(json['media_type']);
    final Object? mediaId = json['media_id'];
    final Object? filename = json['filename'];
    final Object? mime = json['mime_type'];
    final Object? size = json['byte_size'];
    final Object? cover = json['cover_media_id'];
    if (kind == null ||
        mediaId is! String ||
        filename is! String ||
        mime is! String ||
        size is! int) {
      throw const FormatException('attachment has invalid fields');
    }
    return Attachment(
      mediaId: mediaId,
      kind: kind,
      filename: filename,
      mimeType: mime,
      byteSize: size,
      coverMediaId: cover is String ? cover : null,
      width: _positiveImageInt(json['width']),
      height: _positiveImageInt(json['height']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'media_id': mediaId,
    'media_type': kind.wire,
    'filename': filename,
    'mime_type': mimeType,
    'byte_size': byteSize,
    'cover_media_id': coverMediaId,
    'width': ?width,
    'height': ?height,
  };
}

/// Quoted original message metadata attached to a reply message (`reply_to`).
class ReplyQuote {
  const ReplyQuote({
    required this.messageId,
    required this.senderAccount,
    this.senderId,
    required this.senderUsername,
    required this.preview,
    this.recalled = false,
  });

  final String messageId;
  final String? senderAccount;
  final String? senderId;
  final String? senderUsername;
  final String preview;
  final bool recalled;

  factory ReplyQuote.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('reply_to must be an object');
    }
    if (json['recalled'] == true) {
      final id = json['message_id'];
      if (id is! String || !isValidMessageId(id)) {
        throw const FormatException('invalid reply id');
      }
      return ReplyQuote(
        messageId: id,
        senderAccount: null,
        senderUsername: null,
        preview: '引用消息已撤回',
        recalled: true,
      );
    }
    final Object? messageId = json['message_id'];
    final Object? senderAccount = json['sender_account'];
    final Object? senderUsername = json['sender_username'];
    final Object? preview = json['preview'];
    if (messageId is! String ||
        !isValidMessageId(messageId) ||
        !json.containsKey('sender_account') ||
        (senderAccount != null &&
            (senderAccount is! String || !isValidAccount(senderAccount))) ||
        !json.containsKey('sender_username') ||
        (senderUsername != null && senderUsername is! String) ||
        preview is! String) {
      throw const FormatException('reply_to has invalid fields');
    }
    return ReplyQuote(
      messageId: messageId,
      senderAccount: senderAccount as String?,
      senderId: json['sender_id'] as String?,
      senderUsername: senderUsername as String?,
      preview: preview,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'message_id': messageId,
    'sender_account': senderAccount,
    'sender_id': ?senderId,
    'sender_username': senderUsername,
    'preview': preview,
    if (recalled) 'recalled': true,
  };
}

({List<MessagePart> parts, Attachment? attachment})
parseMessageContentAndAttachment(
  Map<String, dynamic> json,
  ChatMessageKind kind,
) {
  final List<MessagePart> parts = <MessagePart>[];
  final Object? rawContent = json['content'];
  if (rawContent != null) {
    if (rawContent is! List) {
      throw const FormatException('content must be a list');
    }
    for (final Object? raw in rawContent) {
      final MessagePart? part = MessagePart.fromJson(raw);
      if (part == null) {
        throw const FormatException('invalid content part');
      }
      if (part is TextPart && part.text.isEmpty) {
        throw const FormatException('empty text part');
      }
      parts.add(part);
    }
  }
  final Attachment? attachment = json['attachment'] == null
      ? null
      : Attachment.fromJson(json['attachment']);
  if (kind == ChatMessageKind.body && parts.isEmpty) {
    throw const FormatException('body message without content');
  }
  if (kind == ChatMessageKind.attachment && attachment == null) {
    throw const FormatException('attachment message without attachment');
  }
  final spans = json['mention_spans'];
  if (spans != null) {
    if (kind != ChatMessageKind.body) {
      throw const FormatException('mentions require a body message');
    }
    _bindMessageMentions(parts, spans);
  }
  return (parts: List<MessagePart>.unmodifiable(parts), attachment: attachment);
}

String? parseBodyFormat(Map<String, dynamic> json, ChatMessageKind kind) {
  final Object? value = json['body_format'];
  if (value != null && (value != 'markdown' || kind != ChatMessageKind.body)) {
    throw const FormatException('invalid body format');
  }
  return value as String?;
}

void _bindMessageMentions(List<MessagePart> parts, Object raw) {
  if (raw is! List || raw.isEmpty) {
    throw const FormatException('invalid message mention spans');
  }
  final byPart = <int, List<MessageMention>>{};
  int previousPart = -1;
  int previousEnd = 0;
  for (final Object? span in raw) {
    if (span is! Map<String, dynamic>) {
      throw const FormatException('invalid message mention span');
    }
    final Object? index = span['part_index'];
    final Object? start = span['start'];
    final Object? end = span['end'];
    final Object? account = span['account'];
    if (index is! int ||
        index < 0 ||
        index < previousPart ||
        index >= parts.length ||
        start is! int ||
        start < 0 ||
        end is! int ||
        end <= start ||
        (index == previousPart && start < previousEnd) ||
        account is! String ||
        !isValidAccount(account)) {
      throw const FormatException('invalid message mention span');
    }
    final MessagePart part = parts[index];
    if (part is! TextPart ||
        part is MentionPart ||
        end > part.text.length ||
        part.text.codeUnitAt(start) != 0x40 ||
        (end < part.text.length &&
            (part.text.codeUnitAt(end) & 0xFC00) == 0xDC00)) {
      throw const FormatException('invalid message mention text range');
    }
    byPart
        .putIfAbsent(index, () => <MessageMention>[])
        .add(MessageMention(account: account, start: start, end: end));
    previousPart = index;
    previousEnd = end;
  }
  for (final entry in byPart.entries) {
    final TextPart part = parts[entry.key] as TextPart;
    parts[entry.key] = TextPart(
      part.text,
      mentions: List<MessageMention>.unmodifiable(entry.value),
    );
  }
}

/// The message wire stores selections next to the original ordered content.
Map<String, dynamic> messageMentionFields(List<MessagePart> parts) {
  final spans = <Map<String, dynamic>>[
    for (final (index, part) in parts.indexed)
      if (part is TextPart)
        for (final mention in part.mentions)
          <String, dynamic>{'part_index': index, ...mention.toJson()},
  ];
  return <String, dynamic>{if (spans.isNotEmpty) 'mention_spans': spans};
}

/// A committed server message (direct, group, or system entry).
class ChatRecallInfo {
  const ChatRecallInfo({
    required this.by,
    required this.byName,
    required this.at,
  });

  final String by;
  final String byName;
  final DateTime at;

  factory ChatRecallInfo.fromJson(Object? raw) {
    if (raw is! Map<String, dynamic> ||
        raw['recalled_by'] is! String ||
        raw['recalled_by_name'] is! String ||
        raw['recalled_at'] is! String) {
      throw const FormatException('invalid recall metadata');
    }
    return ChatRecallInfo(
      by: raw['recalled_by'] as String,
      byName: raw['recalled_by_name'] as String,
      at: DateTime.parse(raw['recalled_at'] as String).toUtc(),
    );
  }

  Map<String, dynamic> toJson() => {
    'recalled_by': by,
    'recalled_by_name': byName,
    'recalled_at': at.toIso8601String(),
  };
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.position,
    this.senderAccount = '',
    this.targetAccount = '',
    this.senderId,
    this.targetUserId,
    required this.createdAt,
    required this.kind,
    this.parts = const <MessagePart>[],
    this.bodyFormat,
    this.attachment,
    this.replyTo,
    this.operationId,
    this.senderUsername,
    this.conversation,
    this.system,
    this.systemText,
    this.recall,
    this.recallState,
    this.recallError,
    this.callRecord,
  });

  final String id;
  final int position;
  final String senderAccount;
  final String targetAccount;
  final String? senderId;
  final String? targetUserId;
  String get senderKey => senderId ?? senderAccount;
  final DateTime createdAt;
  final ChatMessageKind kind;
  final List<MessagePart> parts;
  final String? bodyFormat;
  final Attachment? attachment;
  final ReplyQuote? replyTo;

  /// Sender display name supplied on group messages.
  final String? senderUsername;

  /// Stable conversation reference for group and system messages.
  final ConversationRef? conversation;

  /// Structured payload for `kind == ChatMessageKind.system`.
  final SystemMessageEvent? system;

  /// Directly displayable server text for `kind == ChatMessageKind.system`.
  final String? systemText;
  final ChatRecallInfo? recall;
  final String? recallState;
  final String? recallError;
  final VoiceCallRecord? callRecord;

  bool get isRecalled => recall != null;

  ChatMessage recalledCopy(ChatRecallInfo info, {required bool pending}) =>
      ChatMessage(
        id: id,
        position: position,
        createdAt: createdAt,
        kind: kind,
        senderAccount: senderAccount,
        targetAccount: targetAccount,
        senderId: senderId,
        targetUserId: targetUserId,
        senderUsername: senderUsername,
        conversation: conversation,
        recall: info,
        recallState: pending ? 'pending' : null,
      );

  ChatMessage withoutRecalledQuote() {
    final quote = replyTo;
    if (quote == null || quote.recalled) return this;
    return ChatMessage.fromJson({
      ...messageToJson(this, includeAssociation: true),
      'reply_to': {'message_id': quote.messageId, 'recalled': true},
    }, scope: conversation);
  }

  /// Account-private association supplied by the negotiated server protocol
  /// or a verified send/operation response. Null is unknown, never a safe miss.
  final String? operationId;

  bool get isSystem => kind == ChatMessageKind.system;

  bool get isGroup => conversation?.isGroup ?? false;

  ConversationRef resolveConversation(String selfAccount) =>
      conversation ?? ConversationRef.direct(senderAccount, targetAccount);

  bool matchesSendTarget(String target) {
    if (isGroup || target.startsWith('dm:')) {
      if (conversation != null) return conversation!.id == target;
      return isValidAccount(senderAccount) &&
          isValidAccount(targetAccount) &&
          senderAccount != targetAccount &&
          ConversationRef.direct(senderAccount, targetAccount).id == target;
    }
    return targetAccount == target;
  }

  void validateReader(
    String account, {
    String? peerAccount,
    ConversationRef? conversationRef,
  }) {
    if (conversationRef != null &&
        conversation != null &&
        conversation != conversationRef) {
      throw const FormatException('message association scope mismatch');
    }
    if (isSystem) {
      if (operationId != null ||
          (conversation?.isDirect == true &&
              !conversation!.containsDirectAccount(account))) {
        throw const FormatException('message association scope mismatch');
      }
      return;
    }
    if (conversation?.isGroup == true) {
      if (operationId != null && senderAccount != account) {
        throw const FormatException('message association scope mismatch');
      }
      return;
    }
    if ((senderAccount != account && targetAccount != account) ||
        (operationId != null && senderAccount != account) ||
        (peerAccount != null &&
            !((senderAccount == account && targetAccount == peerAccount) ||
                (targetAccount == account && senderAccount == peerAccount)))) {
      throw const FormatException('message association scope mismatch');
    }
  }

  ChatMessage withOperationId(String value) {
    if (isSystem ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(value) ||
        (operationId != null && operationId != value)) {
      throw const FormatException('conflicting message association');
    }
    return ChatMessage(
      id: id,
      position: position,
      senderAccount: senderAccount,
      targetAccount: targetAccount,
      senderId: senderId,
      targetUserId: targetUserId,
      createdAt: createdAt,
      kind: kind,
      parts: parts,
      bodyFormat: bodyFormat,
      attachment: attachment,
      replyTo: replyTo,
      operationId: value,
      senderUsername: senderUsername,
      conversation: conversation,
      system: system,
      systemText: systemText,
      recall: recall,
      recallState: recallState,
      recallError: recallError,
      callRecord: callRecord,
    );
  }

  bool isMine(String selfAccount, {String? selfUserId}) =>
      !isSystem &&
      (selfUserId != null && senderId != null
          ? senderId == selfUserId
          : senderAccount == selfAccount);

  bool isAttachmentKind(AttachmentKind kind) =>
      this.kind == ChatMessageKind.attachment && attachment?.kind == kind;

  factory ChatMessage.fromJson(Object? json, {ConversationRef? scope}) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('message must be an object');
    }
    final Object? id = json['id'];
    final Object? position = json['position'];
    final Object? createdAt = json['created_at'];
    final Object? operationId = json['operation_id'];
    if (operationId != null &&
        (operationId is! String ||
            !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(operationId))) {
      throw const FormatException('invalid message association');
    }
    final isCall = json['kind'] == 'call_record';
    final ChatMessageKind? kind = isCall
        ? ChatMessageKind.body
        : ChatMessageKind.tryParse(json['kind']);
    if (id is! String ||
        position is! int ||
        createdAt is! String ||
        kind == null) {
      throw const FormatException('message has invalid fields');
    }
    final DateTime? parsedTime = DateTime.tryParse(createdAt);
    if (parsedTime == null) {
      throw const FormatException('invalid created_at');
    }
    final DateTime timestamp = parsedTime.toUtc();

    final bool recalled =
        json['status'] == 'recalled' || json['recall_state'] == 'pending';
    final String? bodyFormat = recalled ? null : parseBodyFormat(json, kind);
    final Object? rawConversation = json['conversation'];
    final ConversationRef? conversation = rawConversation == null
        ? scope
        : ConversationRef.fromJson(rawConversation);
    if (scope != null && conversation != scope) {
      throw const FormatException('message outside requested conversation');
    }

    if (kind == ChatMessageKind.system) {
      if (json['mention_spans'] != null) {
        throw const FormatException('system message cannot carry mentions');
      }
      if (operationId != null) {
        throw const FormatException('system message cannot carry operation_id');
      }
      if (json['reply_to'] != null) {
        throw const FormatException('system message cannot carry reply_to');
      }
      if (conversation == null) {
        throw const FormatException('system message missing conversation');
      }
      final SystemMessageEvent system = SystemMessageEvent.fromJson(
        json['system'],
      );
      final Object? text = json['text'];
      if (text is! String) {
        throw const FormatException('system message missing text');
      }
      return ChatMessage(
        id: id,
        position: position,
        createdAt: timestamp,
        kind: ChatMessageKind.system,
        conversation: conversation,
        system: system,
        systemText: text,
      );
    }

    final Object? sender = json['sender_account'];
    final Object? senderUsername = json['sender_username'];
    final Object? target = json['target_account'];
    if (sender is! String) {
      throw const FormatException('message missing sender_account');
    }
    if (conversation?.isGroup == true) {
      if (senderUsername is! String && json['sender_id'] == null) {
        throw const FormatException('group message missing sender_username');
      }
    } else if (target is! String && conversation == null) {
      throw const FormatException('message missing target_account');
    } else if (json['mention_spans'] != null) {
      throw const FormatException('direct message cannot carry mentions');
    }

    final ({List<MessagePart> parts, Attachment? attachment}) body = recalled
        ? (parts: const <MessagePart>[], attachment: null)
        : parseMessageContentAndAttachment(json, kind);
    final ReplyQuote? replyTo = recalled || json['reply_to'] == null
        ? null
        : ReplyQuote.fromJson(json['reply_to']);
    return ChatMessage(
      id: id,
      position: position,
      senderAccount: sender,
      targetAccount: target as String? ?? '',
      senderId: json['sender_id'] as String?,
      targetUserId: json['target_user_id'] as String?,
      createdAt: timestamp,
      kind: kind,
      parts: body.parts,
      bodyFormat: bodyFormat,
      attachment: body.attachment,
      replyTo: replyTo,
      operationId: operationId as String?,
      senderUsername: senderUsername as String?,
      conversation: conversation,
      recall: recalled ? ChatRecallInfo.fromJson(json['recall']) : null,
      recallState: json['recall_state'] as String?,
      recallError: json['recall_error'] as String?,
      callRecord: isCall
          ? VoiceCallRecord.fromJson(
              json['call_record'] as Map<String, dynamic>,
            )
          : null,
    );
  }

  /// Identity used by the client to deduplicate list results and events.
  String get identity => '$id@$position';
}

({int position, String? messageId})? parseMissedCallMarker(Object? marker) {
  if (marker == null) return null;
  if (marker case final Map fields && {'position': final int position}
      when position > 0 && position <= 9007199254740991) {
    final Object? messageId = fields['message_id'];
    if (messageId != null && messageId is! String) {
      throw const FormatException('invalid missed call message id');
    }
    return (position: position, messageId: messageId as String?);
  }
  throw const FormatException('invalid missed call position');
}

/// Preview embedded in the registered-user list.
class UserPreview {
  const UserPreview({
    required this.id,
    required this.senderAccount,
    this.senderId,
    required this.senderUsername,
    required this.previewBody,
  });

  final String id;
  final String senderAccount;
  final String? senderId;
  final String senderUsername;
  final String previewBody;

  factory UserPreview.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('preview must be an object');
    }
    final Object? id = json['id'];
    final Object? sender = json['sender_account'];
    final Object? name = json['sender_username'];
    final Object? body = json['preview_body'];
    if (id is! String ||
        sender is! String ||
        name is! String ||
        body is! String) {
      throw const FormatException('preview has invalid fields');
    }
    return UserPreview(
      id: id,
      senderAccount: sender,
      senderId: json['sender_id'] as String?,
      senderUsername: name,
      previewBody: body,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'sender_account': senderAccount,
    'sender_id': ?senderId,
    'sender_username': senderUsername,
    'preview_body': previewBody,
  };
}

/// One registered user shown on the default home page.
class ChatUser {
  const ChatUser({
    required this.account,
    required this.username,
    required this.avatarUrl,
    required this.avatarVersion,
    required this.presence,
    this.presenceTtlSeconds,
    this.userId,
    this.userRef,
    this.conversation,
    this.lastContactAt,
    this.lastMessage,
    this.previewMessage,
    this.hasPreviewMessage = false,
    this.fallbackPreview,
    this.hasFallbackPreview = false,
    this.missedCallPosition,
    this.missedCallMessageId,
  });

  final String account;
  final String? userId;
  final FederationRef? userRef;
  final ConversationRef? conversation;
  String get identityKey => userId ?? account;
  final String username;
  final String avatarUrl;
  final String avatarVersion;
  final Presence presence;
  final int? presenceTtlSeconds;
  Presence get observablePresence =>
      opaqueDirectConversationIdPattern.hasMatch(conversation?.id ?? '')
      ? Presence.unknown
      : presence;
  final DateTime? lastContactAt;
  final UserPreview? lastMessage;
  final UserPreview? previewMessage;
  final bool hasPreviewMessage;
  final UserPreview? fallbackPreview;
  final bool hasFallbackPreview;
  final int? missedCallPosition;
  final String? missedCallMessageId;

  UserPreview? get displayPreview =>
      hasPreviewMessage ? previewMessage : lastMessage;

  factory ChatUser.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('user must be an object');
    }
    final Object? account = json['account'];
    final Object? username = json['username'];
    final Object? avatarUrl = json['avatar_url'];
    final Object? avatarVersion = json['avatar_version'];
    if (account is! String ||
        username is! String ||
        avatarUrl is! String ||
        avatarVersion is! String) {
      throw const FormatException('user has invalid fields');
    }
    final Object? contact = json['last_contact_at'];
    final DateTime? lastContactAt = contact is String
        ? DateTime.tryParse(contact)?.toUtc()
        : null;
    final missedCall = parseMissedCallMarker(json['missed_call_unread']);
    return ChatUser(
      account: account,
      userId: json['user_id'] as String?,
      userRef: json['user_ref'] == null
          ? null
          : FederationRef.fromJson(json['user_ref']),
      conversation: json['conversation'] == null
          ? null
          : ConversationRef.fromJson(json['conversation']),
      username: username,
      avatarUrl: avatarUrl,
      avatarVersion: avatarVersion,
      presence: Presence.tryParse(json['presence']),
      presenceTtlSeconds: json['presence_ttl_seconds'] as int?,
      lastContactAt: lastContactAt,
      lastMessage: json['last_message'] == null
          ? null
          : UserPreview.fromJson(json['last_message']),
      previewMessage: json['preview_message'] == null
          ? null
          : UserPreview.fromJson(json['preview_message']),
      hasPreviewMessage: json.containsKey('preview_message'),
      fallbackPreview: json['fallback_preview'] == null
          ? null
          : UserPreview.fromJson(json['fallback_preview']),
      hasFallbackPreview: json.containsKey('fallback_preview'),
      missedCallPosition: missedCall?.position,
      missedCallMessageId: missedCall?.messageId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'account': account,
    'user_id': ?userId,
    if (userRef != null) 'user_ref': userRef!.toJson(),
    if (conversation != null) 'conversation': conversation!.toJson(),
    'username': username,
    'avatar_url': avatarUrl,
    'avatar_version': avatarVersion,
    'presence': presence.wire,
    'presence_ttl_seconds': ?presenceTtlSeconds,
    'last_contact_at': lastContactAt?.toIso8601String(),
    'last_message': lastMessage?.toJson(),
    if (hasPreviewMessage) 'preview_message': previewMessage?.toJson(),
    if (hasFallbackPreview) 'fallback_preview': fallbackPreview?.toJson(),
    if (missedCallPosition case final position?)
      'missed_call_unread': {
        'position': position,
        'message_id': ?missedCallMessageId,
      },
  };
}

/// Keyset page of registered users.
class UserPage {
  const UserPage({required this.items, this.nextCursor});

  final List<ChatUser> items;
  final String? nextCursor;

  factory UserPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('user page must be an object');
    }
    final Object? cursor = json['next_cursor'];
    return UserPage(
      items: List<ChatUser>.unmodifiable(
        (json['items'] as List).map(ChatUser.fromJson),
      ),
      nextCursor: cursor is String && cursor.isNotEmpty ? cursor : null,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'items': items.map((ChatUser user) => user.toJson()).toList(),
    'next_cursor': nextCursor,
  };
}

/// Ascending page of a pair's messages.
class MessagePage {
  const MessagePage({
    required this.items,
    required this.nextPosition,
    required this.hasMore,
    this.sendCapability,
  });

  final List<ChatMessage> items;
  final int nextPosition;
  final bool hasMore;
  final SendCapability? sendCapability;

  factory MessagePage.fromJson(Object? json, {ConversationRef? scope}) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['next_position'] is! int ||
        json['has_more'] is! bool) {
      throw const FormatException('message page must be an object');
    }
    return MessagePage(
      items: List<ChatMessage>.unmodifiable(
        (json['items'] as List).map(
          (item) => ChatMessage.fromJson(item, scope: scope),
        ),
      ),
      nextPosition: json['next_position'] as int,
      hasMore: json['has_more'] as bool,
      sendCapability: SendCapability.parseOptional(json['send_capability']),
    );
  }
}

/// Server conversation row for the shared query contract.
///
/// Positions are in the complete bidirectional message stream. The client adds
/// the consumer watermark fields after owner/consumer/binding validation.
class ConversationRecord {
  const ConversationRecord({
    required this.peerAccount,
    required this.lastMessage,
    required this.lastActivityAt,
    required this.latestPosition,
    this.displayName,
    this.previewMessage,
    this.hasPreviewMessage = false,
    this.fallbackPreview,
    this.hasFallbackPreview = false,
    this.missedCallPosition,
    this.missedCallMessageId,
  });

  final String peerAccount;
  final String? displayName;
  final ChatMessage lastMessage;
  final DateTime lastActivityAt;
  final int latestPosition;
  final ChatMessage? previewMessage;
  final bool hasPreviewMessage;
  final ChatMessage? fallbackPreview;
  final bool hasFallbackPreview;
  final int? missedCallPosition;
  final String? missedCallMessageId;

  factory ConversationRecord.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('conversation must be an object');
    }
    final Object? peer = json['peer_account'];
    final Object? last = json['last_message'];
    final Object? activity = json['last_activity_at'];
    final Object? latest = json['latest_position'];
    if (peer is! String ||
        last is! Map<String, dynamic> ||
        activity is! String ||
        latest is! int) {
      throw const FormatException('conversation has invalid fields');
    }
    final DateTime? at = DateTime.tryParse(activity);
    if (at == null) {
      throw const FormatException('conversation time is invalid');
    }
    final missedCall = parseMissedCallMarker(json['missed_call_unread']);
    return ConversationRecord(
      peerAccount: peer,
      displayName: json['display_name'] as String?,
      lastMessage: ChatMessage.fromJson(last),
      previewMessage: json['preview_message'] == null
          ? null
          : ChatMessage.fromJson(json['preview_message']),
      hasPreviewMessage: json.containsKey('preview_message'),
      fallbackPreview: json['fallback_preview'] == null
          ? null
          : ChatMessage.fromJson(json['fallback_preview']),
      hasFallbackPreview: json.containsKey('fallback_preview'),
      missedCallPosition: missedCall?.position,
      missedCallMessageId: missedCall?.messageId,
      lastActivityAt: at.toUtc(),
      latestPosition: latest,
    );
  }
}

class ConversationRecordPage {
  const ConversationRecordPage({required this.items, required this.nextCursor});

  final List<ConversationRecord> items;
  final String? nextCursor;

  factory ConversationRecordPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        (json['next_cursor'] != null && json['next_cursor'] is! String)) {
      throw const FormatException('conversation page has invalid fields');
    }
    return ConversationRecordPage(
      items: List<ConversationRecord>.unmodifiable(
        (json['items'] as List).map(ConversationRecord.fromJson),
      ),
      nextCursor: json['next_cursor'] as String?,
    );
  }
}

/// Server-side context answer: anchor, ordered items and explicit range facts.
class MessageContextRecord {
  const MessageContextRecord({
    required this.items,
    required this.anchorMessageId,
    required this.peerAccount,
    this.conversation,
    required this.startPosition,
    required this.endPosition,
    required this.beforeHasMore,
    required this.afterHasMore,
    required this.missingPositions,
    required this.missingTruncated,
    required this.replyRelations,
  });

  final List<ChatMessage> items;
  final String anchorMessageId;
  final String peerAccount;
  final ConversationRef? conversation;
  final int startPosition;
  final int endPosition;
  final bool beforeHasMore;
  final bool afterHasMore;
  final List<int> missingPositions;
  final bool missingTruncated;
  final String replyRelations;

  factory MessageContextRecord.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['anchor_message_id'] is! String ||
        json['range'] is! Map<String, dynamic> ||
        json['before_has_more'] is! bool ||
        json['after_has_more'] is! bool ||
        json['missing_positions'] is! List ||
        json['missing_truncated'] is! bool ||
        json['reply_relations'] is! String) {
      throw const FormatException('context has invalid fields');
    }
    final Object? rawPeer = json['peer_account'];
    final Object? rawConversation = json['conversation'];
    final ConversationRef? conversation = rawConversation == null
        ? null
        : ConversationRef.fromJson(rawConversation);
    if ((rawPeer == null && conversation == null) ||
        (rawPeer != null && rawPeer is! String)) {
      throw const FormatException('context target is invalid');
    }
    final Map<String, dynamic> range = json['range'] as Map<String, dynamic>;
    if (range['start_position'] is! int || range['end_position'] is! int) {
      throw const FormatException('context range is invalid');
    }
    return MessageContextRecord(
      items: List<ChatMessage>.unmodifiable(
        (json['items'] as List).map(
          (item) => ChatMessage.fromJson(item, scope: conversation),
        ),
      ),
      anchorMessageId: json['anchor_message_id'] as String,
      peerAccount: rawPeer is String ? rawPeer : '',
      conversation: conversation,
      startPosition: range['start_position'] as int,
      endPosition: range['end_position'] as int,
      beforeHasMore: json['before_has_more'] as bool,
      afterHasMore: json['after_has_more'] as bool,
      missingPositions: <int>[
        for (final Object? value in json['missing_positions'] as List)
          if (value is int) value,
      ],
      missingTruncated: json['missing_truncated'] as bool,
      replyRelations: json['reply_relations'] as String,
    );
  }
}

enum OperationStatus {
  pending,
  uncertain,
  succeeded,
  failed;

  static OperationStatus tryParse(Object? value) {
    return switch (value) {
      'pending' => OperationStatus.pending,
      'uncertain' => OperationStatus.uncertain,
      'succeeded' => OperationStatus.succeeded,
      'failed' => OperationStatus.failed,
      _ => OperationStatus.pending,
    };
  }

  String get wire => name;
}

/// Result of an idempotent client operation (`GET /operations/{id}`).
class OperationResult {
  const OperationResult({
    required this.operationId,
    required this.kind,
    required this.status,
    this.message,
    this.taskId,
    this.errorCode,
  });

  final String operationId;
  final String kind;
  final OperationStatus status;
  final ChatMessage? message;
  final String? taskId;
  final String? errorCode;

  factory OperationResult.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('operation must be an object');
    }
    final Object? id = json['operation_id'];
    final Object? kind = json['kind'];
    if (id is! String || kind is! String) {
      throw const FormatException('operation has invalid fields');
    }
    return OperationResult(
      operationId: id,
      kind: kind,
      status: OperationStatus.tryParse(json['status']),
      message: json['message'] == null
          ? null
          : ChatMessage.fromJson(json['message']),
      taskId: json['task_id'] is String ? json['task_id'] as String : null,
      errorCode: json['error_code'] is String
          ? json['error_code'] as String
          : null,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'operation_id': operationId,
    'kind': kind,
    'status': status.wire,
    'message': message == null ? null : messageToJson(message!),
    'task_id': taskId,
    'error_code': errorCode,
  };
}

enum DownloadStatus {
  pending,
  running,
  uncertain,
  succeeded,
  failed;

  static DownloadStatus tryParse(Object? value) {
    return switch (value) {
      'running' => DownloadStatus.running,
      'uncertain' => DownloadStatus.uncertain,
      'succeeded' => DownloadStatus.succeeded,
      'failed' => DownloadStatus.failed,
      _ => DownloadStatus.pending,
    };
  }

  String get wire => name;

  bool get terminal => this == succeeded || this == failed;
}

/// Async attachment download task owned by the client.
class DownloadTask {
  const DownloadTask({
    required this.taskId,
    required this.operationId,
    required this.consumerSession,
    required this.status,
    required this.plannedPath,
    this.actualPath,
    this.errorCode,
    this.mediaId,
    this.kind,
    this.filename,
    this.originIdentity,
    this.privateCache,
    this.sourceRef,
  });

  final String taskId;
  final String operationId;
  final String consumerSession;
  final DownloadStatus status;
  final String plannedPath;
  final String? actualPath;
  final String? errorCode;
  final String? mediaId;
  final AttachmentKind? kind;
  final String? filename;
  final MediaResourceRef? sourceRef;

  /// Null marks records written before the private cache partition.
  final bool? privateCache;

  /// ExpectedIdentity JSON snapshot of the identity that started the download.
  /// v2 callbacks must never be rewritten to a newer binding.
  final Map<String, dynamic>? originIdentity;

  DownloadTask copyWith({
    DownloadStatus? status,
    String? plannedPath,
    String? actualPath,
    String? errorCode,
  }) {
    return DownloadTask(
      taskId: taskId,
      operationId: operationId,
      consumerSession: consumerSession,
      status: status ?? this.status,
      plannedPath: plannedPath ?? this.plannedPath,
      actualPath: actualPath ?? this.actualPath,
      errorCode: errorCode ?? this.errorCode,
      mediaId: mediaId,
      kind: kind,
      filename: filename,
      originIdentity: originIdentity,
      privateCache: privateCache,
      sourceRef: sourceRef,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'task_id': taskId,
    'operation_id': operationId,
    'consumer_session': consumerSession,
    'status': status.wire,
    'planned_path': plannedPath,
    'actual_path': actualPath,
    'error_code': errorCode,
    'media_id': mediaId,
    'media_type': kind?.wire,
    'filename': filename,
    'origin_identity': originIdentity,
    if (privateCache != null) 'private_cache': privateCache,
    if (sourceRef != null) 'source_ref': sourceRef!.toJson(),
  };

  factory DownloadTask.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('download must be an object');
    }
    final Object? taskId = json['task_id'];
    final Object? operationId = json['operation_id'];
    final Object? consumer = json['consumer_session'];
    final Object? planned = json['planned_path'];
    if (taskId is! String ||
        operationId is! String ||
        consumer is! String ||
        planned is! String) {
      throw const FormatException('download has invalid fields');
    }
    return DownloadTask(
      taskId: taskId,
      operationId: operationId,
      consumerSession: consumer,
      status: DownloadStatus.tryParse(json['status']),
      plannedPath: planned,
      actualPath: json['actual_path'] is String
          ? json['actual_path'] as String
          : null,
      errorCode: json['error_code'] is String
          ? json['error_code'] as String
          : null,
      originIdentity: json['origin_identity'] is Map<String, dynamic>
          ? Map<String, dynamic>.from(
              json['origin_identity'] as Map<String, dynamic>,
            )
          : null,
      privateCache: json['private_cache'] as bool?,
      sourceRef: json['source_ref'] == null
          ? null
          : MediaResourceRef.fromJson(json['source_ref']),
      mediaId: json['media_id'] is String ? json['media_id'] as String : null,
      kind: AttachmentKind.tryParse(json['media_type']),
      filename: json['filename'] is String ? json['filename'] as String : null,
    );
  }

  /// Wire shape returned by the local control API (no internal extras).
  Map<String, dynamic> toWire() => <String, dynamic>{
    'task_id': taskId,
    'operation_id': operationId,
    'consumer_session': consumerSession,
    'status': status.wire,
    'planned_path': plannedPath,
    'actual_path': actualPath,
    'error_code': errorCode,
  };
}

enum LocalEventType {
  messageAvailable,
  messageRecalled,
  messageRecallPending,
  messageRecallFailed,
  announcementChanged,
  conversationAccessChanged,
  notificationAvailable,
  downloadSucceeded,
  downloadFailed,
  callIncoming,
  callChanged,
  federatedMessageAvailable,
  profileChanged,
  profileAccessRevoked,
  spaceChanged,
  spaceAccessRevoked,
  spaceFollowChanged,
  mediaRevoked;

  bool get isVoice => this == callIncoming || this == callChanged;

  bool get federated => switch (this) {
    federatedMessageAvailable ||
    profileChanged ||
    profileAccessRevoked ||
    spaceChanged ||
    spaceAccessRevoked ||
    spaceFollowChanged ||
    mediaRevoked => true,
    _ => false,
  };

  static LocalEventType? tryParse(Object? value) {
    return switch (value) {
      'message.available' => messageAvailable,
      'message.recalled' => messageRecalled,
      'message.recall_pending' => messageRecallPending,
      'message.recall_failed' => messageRecallFailed,
      'group.announcement_changed' => announcementChanged,
      'conversation.access_changed' => conversationAccessChanged,
      'notification.available' => notificationAvailable,
      'download.succeeded' => downloadSucceeded,
      'download.failed' => downloadFailed,
      'call.incoming' => callIncoming,
      'call.changed' => callChanged,
      'federation.message_available' => federatedMessageAvailable,
      'profile.changed' => profileChanged,
      'profile.access_revoked' => profileAccessRevoked,
      'space.changed' => spaceChanged,
      'space.access_revoked' => spaceAccessRevoked,
      'space.follow_changed' => spaceFollowChanged,
      'media.revoked' => mediaRevoked,
      _ => null,
    };
  }

  String get wire => switch (this) {
    messageAvailable => 'message.available',
    messageRecalled => 'message.recalled',
    messageRecallPending => 'message.recall_pending',
    messageRecallFailed => 'message.recall_failed',
    announcementChanged => 'group.announcement_changed',
    conversationAccessChanged => 'conversation.access_changed',
    notificationAvailable => 'notification.available',
    downloadSucceeded => 'download.succeeded',
    downloadFailed => 'download.failed',
    callIncoming => 'call.incoming',
    callChanged => 'call.changed',
    federatedMessageAvailable => 'federation.message_available',
    profileChanged => 'profile.changed',
    profileAccessRevoked => 'profile.access_revoked',
    spaceChanged => 'space.changed',
    spaceAccessRevoked => 'space.access_revoked',
    spaceFollowChanged => 'space.follow_changed',
    mediaRevoked => 'media.revoked',
  };
}

/// Durable client event handed to the DSH plugin.
class LocalEvent {
  const LocalEvent({
    required this.eventId,
    required this.account,
    required this.consumerSession,
    required this.type,
    this.peerAccount,
    this.groupId,
    this.membershipRevision,
    this.historyThrough,
    this.active,
    this.notificationId,
    this.position,
    this.messageId,
    this.taskId,
    this.operationId,
    this.actualPath,
    this.errorCode,
    this.originIdentity,
    this.conversation,
    this.announcementId,
    this.action,
    this.call,
    this.voiceAddress,
    this.targetRef,
    this.resource,
    this.resourceRevision,
  });

  final String eventId;
  final String account;
  final String consumerSession;
  final LocalEventType type;

  /// ExpectedIdentity JSON snapshot of the binding that admitted the event.
  final Map<String, dynamic>? originIdentity;
  final String? peerAccount;
  final String? groupId;
  final int? membershipRevision;
  final int? historyThrough;
  final bool? active;
  final String? notificationId;
  final int? position;
  final String? messageId;
  final String? taskId;
  final String? operationId;
  final String? actualPath;
  final String? errorCode;
  final ConversationRef? conversation;
  final String? announcementId;
  final String? action;
  final VoiceCall? call;
  final VoiceEventAddress? voiceAddress;
  final FederationRef? targetRef;
  final Map<String, dynamic>? resource;
  final int? resourceRevision;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': localEventVersion,
    'event_id': eventId,
    'account': account,
    'consumer_session': consumerSession,
    'type': type.wire,
    if (peerAccount != null) 'peer_account': peerAccount,
    if (position != null) 'position': position,
    if (messageId != null && (groupId != null || conversation != null))
      'message_id': messageId,
    if (conversation != null) 'conversation': conversation!.toJson(),
    'announcement_id': ?announcementId,
    'action': ?action,
    if (call != null) 'call': call!.toJson(),
    if (voiceAddress != null) 'voice_address': voiceAddress!.toJson(),
    if (groupId != null) 'group_id': groupId,
    if (membershipRevision != null) 'membership_revision': membershipRevision,
    if (historyThrough != null) 'history_through': historyThrough,
    if (active != null) 'active': active,
    if (notificationId != null) 'notification_id': notificationId,
    if (taskId != null) 'task_id': taskId,
    if (operationId != null) 'operation_id': operationId,
    if (actualPath != null) 'actual_path': actualPath,
    if (errorCode != null) 'error_code': errorCode,
    if (originIdentity != null) 'origin_identity': originIdentity,
    if (targetRef != null) 'target_ref': targetRef!.toJson(),
    'resource': ?resource,
    'resource_revision': ?resourceRevision,
  };

  factory LocalEvent.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('event must be an object');
    }
    final Object? eventId = json['event_id'];
    final Object? account = json['account'];
    final Object? consumer = json['consumer_session'];
    final LocalEventType? type = LocalEventType.tryParse(json['type']);
    if (eventId is! String ||
        account is! String ||
        consumer is! String ||
        type == null) {
      throw const FormatException('event has invalid fields');
    }
    return LocalEvent(
      eventId: eventId,
      account: account,
      consumerSession: consumer,
      type: type,
      conversation: json['conversation'] == null
          ? null
          : ConversationRef.fromJson(json['conversation']),
      announcementId: json['announcement_id'] as String?,
      action: json['action'] as String?,
      voiceAddress: json['voice_address'] == null
          ? null
          : VoiceEventAddress.fromJson(
              json['voice_address'] as Map<String, dynamic>,
            ),
      call: json['call'] == null
          ? null
          : VoiceCall.fromJson(json['call'] as Map<String, dynamic>),
      peerAccount: json['peer_account'] is String
          ? json['peer_account'] as String
          : null,
      groupId: json['group_id'] as String?,
      membershipRevision: json['membership_revision'] as int?,
      historyThrough: json['history_through'] as int?,
      active: json['active'] as bool?,
      notificationId: json['notification_id'] as String?,
      position: json['position'] is int ? json['position'] as int : null,
      messageId: json['message_id'] is String
          ? json['message_id'] as String
          : null,
      taskId: json['task_id'] is String ? json['task_id'] as String : null,
      operationId: json['operation_id'] is String
          ? json['operation_id'] as String
          : null,
      actualPath: json['actual_path'] is String
          ? json['actual_path'] as String
          : null,
      errorCode: json['error_code'] is String
          ? json['error_code'] as String
          : null,
      originIdentity: json['origin_identity'] is Map<String, dynamic>
          ? Map<String, dynamic>.from(
              json['origin_identity'] as Map<String, dynamic>,
            )
          : null,
      targetRef: json['target_ref'] == null
          ? null
          : FederationRef.fromJson(json['target_ref']),
      resource: json['resource'] as Map<String, dynamic>?,
      resourceRevision: json['resource_revision'] as int?,
    );
  }
}

class LocalEventEntry {
  const LocalEventEntry({required this.cursor, required this.event});

  final int cursor;
  final LocalEvent event;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'cursor': cursor,
    'event': event.toJson(),
  };

  factory LocalEventEntry.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['cursor'] is! int) {
      throw const FormatException('event entry has invalid fields');
    }
    return LocalEventEntry(
      cursor: json['cursor'] as int,
      event: LocalEvent.fromJson(json['event']),
    );
  }
}

class LocalEventPage {
  const LocalEventPage({
    required this.items,
    required this.nextCursor,
    required this.hasMore,
    this.reason,
  });

  final List<LocalEventEntry> items;
  final int nextCursor;
  final bool hasMore;
  final String? reason;

  factory LocalEventPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['next_cursor'] is! int ||
        json['has_more'] is! bool) {
      throw const FormatException('event page has invalid fields');
    }
    return LocalEventPage(
      items: List<LocalEventEntry>.unmodifiable(
        (json['items'] as List).map(LocalEventEntry.fromJson),
      ),
      nextCursor: json['next_cursor'] as int,
      hasMore: json['has_more'] as bool,
      reason: json['reason'] is String ? json['reason'] as String : null,
    );
  }

  Map<String, dynamic> toWire() => <String, dynamic>{
    'items': items.map((LocalEventEntry entry) => entry.toJson()).toList(),
    'next_cursor': nextCursor,
    'has_more': hasMore,
    if (reason != null) 'reason': reason,
  };
}

/// Display evidence for one message read by the DSH consumer.
///
/// The plugin confirms a receipt only after the actual model request completed
/// with a successful response. Presence of the receipt in a read result is not
/// confirmation.
class PresentationReceipt {
  const PresentationReceipt({
    required this.receiptId,
    required this.account,
    required this.consumerSession,
    required this.peerAccount,
    required this.messageId,
    required this.position,
    required this.contentDigest,
    this.confirmed = false,
    this.attemptId,
    this.consumerId,
  });

  final String receiptId;
  final String account;
  final String consumerSession;

  /// Stable client consumer that owns this display fact. Null only for
  /// receipts written before the consumer-scoped ledger existed.
  final String? consumerId;
  final String peerAccount;
  final String messageId;
  final int position;
  final String contentDigest;
  final bool confirmed;
  final String? attemptId;

  PresentationReceipt copyWith({
    bool? confirmed,
    String? attemptId,
    String? consumerId,
  }) {
    return PresentationReceipt(
      receiptId: receiptId,
      account: account,
      consumerSession: consumerSession,
      consumerId: consumerId ?? this.consumerId,
      peerAccount: peerAccount,
      messageId: messageId,
      position: position,
      contentDigest: contentDigest,
      confirmed: confirmed ?? this.confirmed,
      attemptId: attemptId ?? this.attemptId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'receipt_id': receiptId,
    'account': account,
    'consumer_session': consumerSession,
    'consumer_id': consumerId,
    'peer_account': peerAccount,
    'message_id': messageId,
    'position': position,
    'content_digest': contentDigest,
    'confirmed': confirmed,
    'attempt_id': attemptId,
  };

  factory PresentationReceipt.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('receipt must be an object');
    }
    final Object? id = json['receipt_id'];
    final Object? account = json['account'];
    final Object? consumer = json['consumer_session'];
    final Object? peer = json['peer_account'];
    final Object? message = json['message_id'];
    final Object? position = json['position'];
    final Object? digest = json['content_digest'];
    if (id is! String ||
        account is! String ||
        consumer is! String ||
        peer is! String ||
        message is! String ||
        position is! int ||
        digest is! String) {
      throw const FormatException('receipt has invalid fields');
    }
    return PresentationReceipt(
      receiptId: id,
      account: account,
      consumerSession: consumer,
      consumerId: json['consumer_id'] is String
          ? json['consumer_id'] as String
          : null,
      peerAccount: peer,
      messageId: message,
      position: position,
      contentDigest: digest,
      confirmed: json['confirmed'] == true,
      attemptId: json['attempt_id'] is String
          ? json['attempt_id'] as String
          : null,
    );
  }

  /// Public half attached to a VisibleMessage.
  Map<String, dynamic> toPresentation() => <String, dynamic>{
    'receipt_id': receiptId,
    'content_digest': contentDigest,
  };
}

/// Ordered MCP block: real text or a real image payload.
sealed class VisibleBlock {
  const VisibleBlock();

  Map<String, dynamic> toJson();

  static VisibleBlock fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('block must be an object');
    }
    if (json['type'] == 'text' && json['text'] is String) {
      return VisibleTextBlock(json['text'] as String);
    }
    if (json['type'] == 'image' &&
        json['data'] is String &&
        json['mime_type'] is String) {
      return VisibleImageBlock(
        data: json['data'] as String,
        mimeType: json['mime_type'] as String,
      );
    }
    throw const FormatException('invalid block');
  }
}

class VisibleTextBlock extends VisibleBlock {
  const VisibleTextBlock(this.text);

  final String text;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'text',
    'text': text,
  };
}

class VisibleImageBlock extends VisibleBlock {
  const VisibleImageBlock({required this.data, required this.mimeType});

  final String data;
  final String mimeType;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': 'image',
    'data': data,
    'mime_type': mimeType,
  };
}

/// Message plus ordered blocks and display evidence.
class VisibleMessage {
  const VisibleMessage({
    required this.message,
    required this.blocks,
    this.presentation,
  });

  final ChatMessage message;
  final List<VisibleBlock> blocks;
  final PresentationReceipt? presentation;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'message': _messageToJson(message)
      ..removeWhere(
        (key, _) =>
            key == 'conversation' && !message.isGroup && !message.isSystem,
      ),
    'blocks': blocks.map((VisibleBlock block) => block.toJson()).toList(),
    if (presentation != null) 'presentation': presentation!.toPresentation(),
  };

  factory VisibleMessage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['blocks'] is! List) {
      throw const FormatException('visible message must be an object');
    }
    final ChatMessage message = ChatMessage.fromJson(json['message']);
    final Map<String, dynamic> rawMessage =
        json['message'] as Map<String, dynamic>;
    final String peerOrConversation = rawMessage['target_account'] is String
        ? rawMessage['target_account'] as String
        : (message.conversation?.id ?? '');
    return VisibleMessage(
      message: message,
      blocks: List<VisibleBlock>.unmodifiable(
        (json['blocks'] as List).map(VisibleBlock.fromJson),
      ),
      presentation: json['presentation'] == null
          ? null
          : PresentationReceipt.fromJson(<String, dynamic>{
              ...(json['presentation'] as Map<String, dynamic>),
              'account': rawMessage['sender_account'] is String
                  ? rawMessage['sender_account'] as String
                  : '',
              'consumer_session': '',
              'peer_account': peerOrConversation,
              'message_id': rawMessage['id'],
              'position': rawMessage['position'],
              'confirmed': false,
            }),
    );
  }
}

Map<String, dynamic> messageToJson(
  ChatMessage message, {
  bool includeAssociation = false,
  bool includeCallRecord = false,
}) => <String, dynamic>{
  ..._messageToJson(message),
  if ((includeCallRecord ? message.callRecord : null) case final record?) ...{
    'kind': 'call_record',
    'call_record': record.toJson(),
  },
  if (includeAssociation && message.operationId != null)
    'operation_id': message.operationId,
};

Map<String, dynamic> _messageToJson(ChatMessage message) {
  if (message.kind == ChatMessageKind.system) {
    return <String, dynamic>{
      'id': message.id,
      'position': message.position,
      'created_at': message.createdAt.toIso8601String(),
      'kind': message.kind.wire,
      'conversation': message.conversation?.toJson(),
      'system': message.system?.toJson(),
      'text': message.systemText ?? '',
    };
  }
  if (message.isRecalled) {
    return {
      'id': message.id,
      'position': message.position,
      'created_at': message.createdAt.toIso8601String(),
      'sender_account': message.senderAccount,
      'sender_id': ?message.senderId,
      'sender_username': ?message.senderUsername,
      if (message.isGroup)
        'conversation': message.conversation!.toJson()
      else
        'target_account': message.targetAccount,
      'target_user_id': ?message.targetUserId,
      'kind': message.kind.wire,
      'status': 'recalled',
      'recall': message.recall!.toJson(),
      'recall_state': ?message.recallState,
      'recall_error': ?message.recallError,
      'content': null,
      'attachment': null,
    };
  }
  final attempt = <String, dynamic>{
    'recall_state': ?message.recallState,
    'recall_error': ?message.recallError,
  };
  if (message.conversation != null && message.conversation!.isGroup) {
    return <String, dynamic>{
      ...attempt,
      'id': message.id,
      'position': message.position,
      'created_at': message.createdAt.toIso8601String(),
      'sender_account': message.senderAccount,
      'sender_id': ?message.senderId,
      'sender_username': message.senderUsername ?? '',
      'conversation': message.conversation!.toJson(),
      'kind': message.kind.wire,
      'body_format': ?message.bodyFormat,
      ...messageMentionFields(message.parts),
      if (message.kind == ChatMessageKind.body)
        'content': message.parts
            .map((MessagePart part) => part.toJson())
            .toList(),
      'attachment': message.attachment?.toJson(),
      if (message.replyTo != null) 'reply_to': message.replyTo!.toJson(),
    };
  }
  return <String, dynamic>{
    ...attempt,
    'id': message.id,
    'position': message.position,
    'sender_account': message.senderAccount,
    'target_account': message.targetAccount,
    'sender_id': ?message.senderId,
    'target_user_id': ?message.targetUserId,
    'sender_username': ?message.senderUsername,
    if (message.conversation != null)
      'conversation': message.conversation!.toJson(),
    'created_at': message.createdAt.toIso8601String(),
    'kind': message.kind.wire,
    'body_format': ?message.bodyFormat,
    if (message.kind == ChatMessageKind.body)
      'content': message.parts
          .map((MessagePart part) => part.toJson())
          .toList(),
    'attachment': message.attachment?.toJson(),
    if (message.replyTo != null) 'reply_to': message.replyTo!.toJson(),
  };
}

/// Read/wait result returned by the local control API.
class VisibleMessagePage {
  const VisibleMessagePage({
    required this.items,
    required this.nextPosition,
    required this.hasMore,
    this.reason,
  });

  final List<VisibleMessage> items;
  final int nextPosition;
  final bool hasMore;
  final String? reason;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'items': items.map((VisibleMessage message) => message.toJson()).toList(),
    'next_position': nextPosition,
    'has_more': hasMore,
    if (reason != null) 'reason': reason,
  };

  factory VisibleMessagePage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['next_position'] is! int ||
        json['has_more'] is! bool) {
      throw const FormatException('visible page has invalid fields');
    }
    return VisibleMessagePage(
      items: List<VisibleMessage>.unmodifiable(
        (json['items'] as List).map(VisibleMessage.fromJson),
      ),
      nextPosition: json['next_position'] as int,
      hasMore: json['has_more'] as bool,
      reason: json['reason'] is String ? json['reason'] as String : null,
    );
  }
}
