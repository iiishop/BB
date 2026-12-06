/// Shared conversation addressing and shared conversation list models.
///
/// Mirrors `server/contract/src/bb_auth_contract/conversation.py` and the
/// shared conversation summary types in `chat_query.py`.
library;

import 'chat_models.dart';
import 'send_capability.dart';

final RegExp accountPattern = RegExp(r'^[1-9][0-9]{7}$');
final RegExp groupNumberPattern = RegExp(r'^[1-9][0-9]{7}$');
final RegExp groupConversationIdPattern = RegExp(r'^group:[a-f0-9]{32}$');
final RegExp directConversationIdPattern = RegExp(
  r'^dm:([1-9][0-9]{7}):([1-9][0-9]{7})$',
);
final RegExp opaqueDirectConversationIdPattern = RegExp(r'^dm:[a-f0-9]{64}$');

bool isValidAccount(String value) => accountPattern.hasMatch(value);

bool isValidGroupNumber(String value) => groupNumberPattern.hasMatch(value);

bool isValidGroupConversationId(String value) =>
    groupConversationIdPattern.hasMatch(value);

enum ConversationType {
  direct,
  group;

  static ConversationType? tryParse(Object? value) {
    return switch (value) {
      'direct' => ConversationType.direct,
      'group' => ConversationType.group,
      _ => null,
    };
  }

  String get wire => name;
}

/// Canonical address of either a 1:1 direct conversation (`dm:<low>:<high>`)
/// or a group conversation (`group:<32 lowercase hex>`).
class ConversationRef {
  const ConversationRef._({required this.type, required this.id});

  factory ConversationRef.direct(String first, String second) {
    if (!isValidAccount(first) || !isValidAccount(second) || first == second) {
      throw const FormatException(
        'direct conversation requires two distinct 8-digit accounts',
      );
    }
    final List<String> pair = <String>[first, second]..sort();
    return ConversationRef._(
      type: ConversationType.direct,
      id: 'dm:${pair[0]}:${pair[1]}',
    );
  }

  factory ConversationRef.group(String id) {
    if (!isValidGroupConversationId(id)) {
      throw const FormatException('invalid group conversation id');
    }
    return ConversationRef._(type: ConversationType.group, id: id);
  }

  factory ConversationRef.parseId(String id) {
    if (id.startsWith('group:')) {
      return ConversationRef.group(id);
    }
    if (opaqueDirectConversationIdPattern.hasMatch(id)) {
      return ConversationRef._(type: ConversationType.direct, id: id);
    }
    final Match? match = directConversationIdPattern.firstMatch(id);
    if (match != null) {
      final String low = match.group(1)!;
      final String high = match.group(2)!;
      if (low.compareTo(high) >= 0) {
        throw const FormatException(
          'direct conversation requires sorted distinct accounts',
        );
      }
      return ConversationRef._(type: ConversationType.direct, id: id);
    }
    throw const FormatException('invalid conversation id');
  }

  factory ConversationRef.fromJson(Object? json, {bool requireGroup = false}) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('conversation must be an object');
    }
    final ConversationType? type = ConversationType.tryParse(json['type']);
    final Object? rawId = json['id'];
    if (type == null || rawId is! String) {
      throw const FormatException('conversation has invalid fields');
    }
    final ConversationRef parsed = ConversationRef.parseId(rawId);
    if (parsed.type != type) {
      throw const FormatException('conversation type does not match id');
    }
    if (requireGroup && parsed.type != ConversationType.group) {
      throw const FormatException('group conversation required');
    }
    return parsed;
  }

  final ConversationType type;
  final String id;

  bool get isGroup => type == ConversationType.group;

  bool get isDirect => type == ConversationType.direct;

  /// Returns the other participant for a direct conversation, or null.
  String? directPeerFor(String selfAccount) {
    if (!isDirect) {
      return null;
    }
    final Match? match = directConversationIdPattern.firstMatch(id);
    if (match == null) {
      return null;
    }
    final String low = match.group(1)!;
    final String high = match.group(2)!;
    if (low == selfAccount) {
      return high;
    }
    if (high == selfAccount) {
      return low;
    }
    return null;
  }

  bool containsDirectAccount(String account) {
    if (!isDirect) {
      return false;
    }
    final Match? match = directConversationIdPattern.firstMatch(id);
    if (match == null) {
      return false;
    }
    return match.group(1) == account || match.group(2) == account;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'type': type.wire,
    'id': id,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConversationRef && type == other.type && id == other.id;

  @override
  int get hashCode => Object.hash(type, id);

  @override
  String toString() => 'ConversationRef(${type.wire}:$id)';
}

/// Shared conversation item returned by `GET /chat/conversations`.
sealed class SharedConversation {
  const SharedConversation();

  ConversationRef get conversation;

  String get displayName;

  ChatMessage? get lastMessage;

  ChatMessage? get previewMessage;
  bool get hasPreviewMessage;
  bool get previewPending => false;
  ChatMessage? get displayPreview => previewPending
      ? null
      : (hasPreviewMessage ? previewMessage : lastMessage);

  DateTime get lastActivityAt;

  int get latestPosition;

  SendCapability? get sendCapability;

  factory SharedConversation.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('shared conversation must be an object');
    }
    final ConversationRef ref = ConversationRef.fromJson(json['conversation']);
    if (ref.isGroup) {
      return GroupConversationItem.fromJson(json);
    }
    return DirectConversationItem.fromJson(json);
  }
}

ChatMessage? _readPreview(Map<String, dynamic> json) =>
    json['preview_message'] == null
    ? null
    : ChatMessage.fromJson(json['preview_message']);

class DirectConversationItem extends SharedConversation {
  const DirectConversationItem({
    required this.conversation,
    this.sendCapability,
    required this.peerAccount,
    required this.lastMessage,
    required this.lastActivityAt,
    required this.latestPosition,
    this.rawDisplayName,
    this.peerUserId,
    this.peerRef,
    this.previewMessage,
    this.hasPreviewMessage = false,
    this.fallbackPreview,
    this.hasFallbackPreview = false,
    this.missedCallPosition,
    this.missedCallMessageId,
  });

  @override
  final ConversationRef conversation;
  @override
  final SendCapability? sendCapability;
  final String peerAccount;
  final String? rawDisplayName;
  final String? peerUserId;
  final FederationRef? peerRef;

  @override
  final ChatMessage lastMessage;
  @override
  final ChatMessage? previewMessage;
  @override
  final bool hasPreviewMessage;
  final ChatMessage? fallbackPreview;
  final bool hasFallbackPreview;
  final int? missedCallPosition;
  final String? missedCallMessageId;

  @override
  final DateTime lastActivityAt;

  @override
  final int latestPosition;

  @override
  String get displayName =>
      (rawDisplayName != null && rawDisplayName!.isNotEmpty)
      ? rawDisplayName!
      : peerAccount;

  factory DirectConversationItem.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('direct conversation must be an object');
    }
    final ConversationRef conversation = ConversationRef.fromJson(
      json['conversation'],
    );
    if (!conversation.isDirect) {
      throw const FormatException('expected direct conversation');
    }
    final Object? peer = json['peer_account'];
    final Object? last = json['last_message'];
    final Object? activity = json['last_activity_at'];
    final Object? latest = json['latest_position'];
    final Object? displayName = json['display_name'];
    if (peer is! String ||
        !isValidAccount(peer) ||
        last is! Map<String, dynamic> ||
        activity is! String ||
        latest is! int ||
        latest < 0 ||
        (displayName != null && displayName is! String)) {
      throw const FormatException('direct conversation has invalid fields');
    }
    final DateTime? at = DateTime.tryParse(activity);
    if (at == null) {
      throw const FormatException('direct conversation time is invalid');
    }
    final missedCall = parseMissedCallMarker(json['missed_call_unread']);
    return DirectConversationItem(
      conversation: conversation,
      sendCapability: SendCapability.parseOptional(json['send_capability']),
      peerAccount: peer,
      peerUserId: json['peer_user_id'] as String?,
      peerRef: json['peer_ref'] == null
          ? null
          : FederationRef.fromJson(json['peer_ref']),
      rawDisplayName: displayName as String?,
      lastMessage: ChatMessage.fromJson(last),
      previewMessage: _readPreview(json),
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

class GroupConversationItem extends SharedConversation {
  const GroupConversationItem({
    required this.conversation,
    this.sendCapability,
    required this.groupNumber,
    required this.displayName,
    required this.lastMessage,
    required this.lastActivityAt,
    required this.latestPosition,
    required this.historyThrough,
    required this.membershipRevision,
    required this.avatarUrl,
    required this.avatarVersion,
    this.groupRef,
    this.previewMessage,
    this.hasPreviewMessage = false,
    this.previewPending = false,
  });

  @override
  final ConversationRef conversation;
  @override
  final SendCapability? sendCapability;
  final String groupNumber;

  @override
  final String displayName;

  @override
  final ChatMessage? lastMessage;
  @override
  final ChatMessage? previewMessage;
  @override
  final bool hasPreviewMessage;
  @override
  final bool previewPending;

  @override
  final DateTime lastActivityAt;

  @override
  final int latestPosition;
  final int historyThrough;
  final int membershipRevision;
  final String avatarUrl;
  final String avatarVersion;
  final FederationRef? groupRef;

  factory GroupConversationItem.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('group conversation must be an object');
    }
    final ConversationRef conversation = ConversationRef.fromJson(
      json['conversation'],
      requireGroup: true,
    );
    final Object? groupNumber = json['group_number'];
    final Object? displayName = json['display_name'];
    final Object? last = json['last_message'];
    final Object? activity = json['last_activity_at'];
    final Object? latest = json['latest_position'];
    final Object? historyThrough = json['history_through'];
    final Object? membershipRevision = json['membership_revision'];
    final Object? avatarUrl = json['avatar_url'];
    final Object? avatarVersion = json['avatar_version'];
    if (groupNumber is! String ||
        !isValidGroupNumber(groupNumber) ||
        displayName is! String ||
        activity is! String ||
        latest is! int ||
        latest < 0 ||
        historyThrough is! int ||
        historyThrough < 0 ||
        membershipRevision is! int ||
        membershipRevision < 1 ||
        avatarUrl is! String ||
        avatarVersion is! String ||
        (last != null && last is! Map<String, dynamic>)) {
      throw const FormatException('group conversation has invalid fields');
    }
    final DateTime? at = DateTime.tryParse(activity);
    if (at == null) {
      throw const FormatException('group conversation time is invalid');
    }
    return GroupConversationItem(
      conversation: conversation,
      sendCapability: SendCapability.parseOptional(json['send_capability']),
      groupNumber: groupNumber,
      displayName: displayName,
      lastMessage: last == null ? null : ChatMessage.fromJson(last),
      previewPending: json['preview_pending'] == true,
      hasPreviewMessage:
          json['preview_pending'] != true &&
          json.containsKey('preview_message'),
      previewMessage: json['preview_pending'] == true
          ? null
          : _readPreview(json),
      lastActivityAt: at.toUtc(),
      latestPosition: latest,
      historyThrough: historyThrough,
      membershipRevision: membershipRevision,
      avatarUrl: avatarUrl,
      avatarVersion: avatarVersion,
      groupRef: json['group_ref'] == null
          ? null
          : FederationRef.fromJson(json['group_ref']),
    );
  }
}

class SharedConversationPage {
  const SharedConversationPage({required this.items, required this.nextCursor});

  final List<SharedConversation> items;
  final String? nextCursor;

  factory SharedConversationPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        (json['next_cursor'] != null && json['next_cursor'] is! String)) {
      throw const FormatException(
        'shared conversation page has invalid fields',
      );
    }
    final String? cursor = json['next_cursor'] as String?;
    return SharedConversationPage(
      items: List<SharedConversation>.unmodifiable(
        (json['items'] as List<dynamic>).map(SharedConversation.fromJson),
      ),
      nextCursor: cursor == null || cursor.isEmpty ? null : cursor,
    );
  }
}
