/// Pure-Dart DTOs for BB Stage 3 federated group chat and bilateral DMs.
///
/// Mirrors `server/contract/src/bb_auth_contract/federation_chat.py`.
library;

import 'conversation_models.dart';
import 'federation_directory_models.dart';

const int maxFederatedChatTextLength = 1600;
const int maxFederatedGroupMentions = 12;
const int federationMediaChunkBytes = 256 * 1024;
const int maxFederationMediaBytes = 32 * 1024 * 1024;

int _requireNonNegInt(Object? value, String label) {
  if (value is! int || value < 0) {
    throw FormatException('$label must be a non-negative integer');
  }
  return value;
}

int? _optionalNonNegInt(Object? value, String label) {
  if (value == null) {
    return null;
  }
  return _requireNonNegInt(value, label);
}

String _requireNonEmptyString(Object? value, String label) {
  if (value is! String || value.isEmpty) {
    throw FormatException('$label must be a non-empty string');
  }
  return value;
}

String? _optionalNonEmptyString(Object? value, String label) {
  if (value == null) {
    return null;
  }
  return _requireNonEmptyString(value, label);
}

enum FederatedEnrollmentState {
  accepted('accepted'),
  rejected('rejected');

  const FederatedEnrollmentState(this.wire);
  final String wire;

  static FederatedEnrollmentState fromWire(Object? raw) {
    if (raw == 'accepted') return FederatedEnrollmentState.accepted;
    if (raw == 'rejected') return FederatedEnrollmentState.rejected;
    throw const FormatException(
      'enrollment state must be accepted or rejected',
    );
  }
}

class FederatedEnrollmentResult {
  const FederatedEnrollmentResult({required this.request, required this.state});

  final FederatedGroupRequest request;
  final FederatedEnrollmentState state;

  factory FederatedEnrollmentResult.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('enrollment result must be an object');
    }
    return FederatedEnrollmentResult(
      request: FederatedGroupRequest.fromJson(json['request']),
      state: FederatedEnrollmentState.fromWire(json['state']),
    );
  }
}

class FederatedGroupGrant {
  const FederatedGroupGrant({
    required this.active,
    required this.revision,
    required this.visibleAfter,
  });

  final bool active;
  final int revision;
  final int visibleAfter;

  factory FederatedGroupGrant.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('group grant must be an object');
    }
    final Object? active = json['active'];
    if (active is! bool) {
      throw const FormatException('group grant active must be a bool');
    }
    return FederatedGroupGrant(
      active: active,
      revision: _requireNonNegInt(json['revision'], 'revision'),
      visibleAfter: _requireNonNegInt(json['visible_after'], 'visible_after'),
    );
  }
}

enum FederatedGroupMessageKind {
  text('text'),
  system('system'),
  attachment('attachment');

  const FederatedGroupMessageKind(this.wire);
  final String wire;

  static FederatedGroupMessageKind fromWire(Object? raw) {
    return switch (raw) {
      'text' => FederatedGroupMessageKind.text,
      'system' => FederatedGroupMessageKind.system,
      'attachment' => FederatedGroupMessageKind.attachment,
      _ => throw const FormatException('federated message kind invalid'),
    };
  }
}

class FederatedMediaInfo {
  const FederatedMediaInfo({
    required this.mediaId,
    required this.mediaType,
    required this.filename,
    required this.mimeType,
    required this.byteSize,
    this.coverMediaId,
  });

  final String mediaId;
  final String mediaType;
  final String filename;
  final String mimeType;
  final int byteSize;
  final String? coverMediaId;

  bool get isImage => mediaType == 'image';
  bool get isVideo => mediaType == 'video';

  factory FederatedMediaInfo.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated media info must be an object');
    }
    final String mediaId = _requireNonEmptyString(json['media_id'], 'media_id');
    final String mediaType = _requireNonEmptyString(
      json['media_type'],
      'media_type',
    );
    if (mediaType != 'image' &&
        mediaType != 'video' &&
        mediaType != 'audio' &&
        mediaType != 'document' &&
        mediaType != 'other') {
      throw const FormatException('federated media_type invalid');
    }
    return FederatedMediaInfo(
      mediaId: mediaId,
      mediaType: mediaType,
      filename: _requireNonEmptyString(json['filename'], 'filename'),
      mimeType: _requireNonEmptyString(json['mime_type'], 'mime_type'),
      byteSize: _requireNonNegInt(json['byte_size'], 'byte_size'),
      coverMediaId: _optionalNonEmptyString(
        json['cover_media_id'],
        'cover_media_id',
      ),
    );
  }
}

sealed class FederatedGroupSegment {
  const FederatedGroupSegment();

  factory FederatedGroupSegment.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated segment must be an object');
    }
    final Object? type = json['type'];
    if (type == 'text') {
      final Object? text = json['text'];
      if (text is! String) {
        throw const FormatException('text segment requires string text');
      }
      return FederatedTextSegment(text: text);
    }
    if (type == 'media') {
      return FederatedMediaSegment(
        media: FederatedMediaInfo.fromJson(json['media']),
      );
    }
    throw const FormatException('federated segment type invalid');
  }
}

class FederatedTextSegment extends FederatedGroupSegment {
  const FederatedTextSegment({required this.text});

  final String text;
}

class FederatedMediaSegment extends FederatedGroupSegment {
  const FederatedMediaSegment({required this.media});

  final FederatedMediaInfo media;
}

class FederatedGroupMessage {
  const FederatedGroupMessage({
    required this.id,
    required this.position,
    required this.createdAt,
    this.author,
    required this.kind,
    required this.text,
    this.replyTo,
    this.mentions = const <FederatedUserRef>[],
    this.segments,
  });

  final String id;
  final int position;
  final String createdAt;
  final FederatedUserRef? author;
  final FederatedGroupMessageKind kind;
  final String text;
  final String? replyTo;
  final List<FederatedUserRef> mentions;
  final List<FederatedGroupSegment>? segments;

  factory FederatedGroupMessage.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group message must be an object');
    }
    final Object? rawText = json['text'];
    if (rawText is! String) {
      throw const FormatException(
        'federated group message text must be string',
      );
    }
    final Object? rawMentions = json['mentions'];
    final List<FederatedUserRef> mentions = rawMentions == null
        ? const <FederatedUserRef>[]
        : rawMentions is List<dynamic>
        ? List<FederatedUserRef>.unmodifiable(
            rawMentions.map(FederatedUserRef.fromJson),
          )
        : throw const FormatException('mentions must be a list');
    final Object? rawSegments = json['segments'];
    final List<FederatedGroupSegment>? segments = rawSegments == null
        ? null
        : rawSegments is List<dynamic>
        ? List<FederatedGroupSegment>.unmodifiable(
            rawSegments.map(FederatedGroupSegment.fromJson),
          )
        : throw const FormatException('segments must be a list');
    return FederatedGroupMessage(
      id: _requireNonEmptyString(json['id'], 'id'),
      position: _requireNonNegInt(json['position'], 'position'),
      createdAt: _requireNonEmptyString(json['created_at'], 'created_at'),
      author: json['author'] == null
          ? null
          : FederatedUserRef.fromJson(json['author']),
      kind: FederatedGroupMessageKind.fromWire(json['kind']),
      text: rawText,
      replyTo: _optionalNonEmptyString(json['reply_to'], 'reply_to'),
      mentions: mentions,
      segments: segments,
    );
  }
}

class FederatedGroupHistoryPage {
  const FederatedGroupHistoryPage({
    required this.grant,
    required this.items,
    required this.nextPosition,
    required this.hasMore,
  });

  final FederatedGroupGrant grant;
  final List<FederatedGroupMessage> items;
  final int nextPosition;
  final bool hasMore;

  factory FederatedGroupHistoryPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['has_more'] is! bool) {
      throw const FormatException('group history page has invalid fields');
    }
    return FederatedGroupHistoryPage(
      grant: FederatedGroupGrant.fromJson(json['grant']),
      items: List<FederatedGroupMessage>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedGroupMessage.fromJson),
      ),
      nextPosition: _requireNonNegInt(json['next_position'], 'next_position'),
      hasMore: json['has_more'] as bool,
    );
  }
}

enum FederatedGroupMemberRole {
  owner('owner'),
  member('member');

  const FederatedGroupMemberRole(this.wire);
  final String wire;

  static FederatedGroupMemberRole fromWire(Object? raw) {
    if (raw == 'owner') return FederatedGroupMemberRole.owner;
    if (raw == 'member') return FederatedGroupMemberRole.member;
    throw const FormatException('group member role must be owner or member');
  }
}

class FederatedGroupMember {
  const FederatedGroupMember({
    required this.user,
    required this.account,
    required this.username,
    required this.role,
  });

  final FederatedUserRef user;
  final String account;
  final String username;
  final FederatedGroupMemberRole role;

  bool get isOwner => role == FederatedGroupMemberRole.owner;

  factory FederatedGroupMember.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group member must be an object');
    }
    final Object? account = json['account'];
    final Object? username = json['username'];
    if (account is! String ||
        !isValidAccount(account) ||
        username is! String ||
        username.trim().isEmpty) {
      throw const FormatException('federated group member has invalid fields');
    }
    return FederatedGroupMember(
      user: FederatedUserRef.fromJson(json['user']),
      account: account,
      username: username,
      role: FederatedGroupMemberRole.fromWire(json['role']),
    );
  }
}

class FederatedGroupRoster {
  const FederatedGroupRoster({required this.items, this.nextUser});

  final List<FederatedGroupMember> items;
  final FederatedUserRef? nextUser;

  factory FederatedGroupRoster.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('group roster has invalid fields');
    }
    return FederatedGroupRoster(
      items: List<FederatedGroupMember>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedGroupMember.fromJson),
      ),
      nextUser: json['next_user'] == null
          ? null
          : FederatedUserRef.fromJson(json['next_user']),
    );
  }
}

class FederatedDirectMessage {
  const FederatedDirectMessage({
    required this.id,
    required this.conversationId,
    required this.position,
    required this.createdAt,
    required this.sender,
    required this.recipient,
    required this.text,
  });

  final String id;
  final String conversationId;
  final int position;
  final String createdAt;
  final FederatedUserRef sender;
  final FederatedUserRef recipient;
  final String text;

  factory FederatedDirectMessage.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated direct message must be an object');
    }
    final Object? convId = json['conversation_id'];
    if (convId is! String || !isValidFederationHex32(convId)) {
      throw const FormatException('direct message conversation_id invalid');
    }
    return FederatedDirectMessage(
      id: _requireNonEmptyString(json['id'], 'id'),
      conversationId: convId,
      position: _requireNonNegInt(json['position'], 'position'),
      createdAt: _requireNonEmptyString(json['created_at'], 'created_at'),
      sender: FederatedUserRef.fromJson(json['sender']),
      recipient: FederatedUserRef.fromJson(json['recipient']),
      text: _requireNonEmptyString(json['text'], 'text'),
    );
  }
}

class FederatedDirectHistoryPage {
  const FederatedDirectHistoryPage({
    required this.peer,
    required this.conversationId,
    required this.items,
    this.nextBeforePosition,
  });

  final FederatedUserRef peer;
  final String conversationId;
  final List<FederatedDirectMessage> items;
  final int? nextBeforePosition;

  factory FederatedDirectHistoryPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('direct history page has invalid fields');
    }
    final Object? convId = json['conversation_id'];
    if (convId is! String || !isValidFederationHex32(convId)) {
      throw const FormatException('direct history conversation_id invalid');
    }
    return FederatedDirectHistoryPage(
      peer: FederatedUserRef.fromJson(json['peer']),
      conversationId: convId,
      items: List<FederatedDirectMessage>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedDirectMessage.fromJson),
      ),
      nextBeforePosition: _optionalNonNegInt(
        json['next_before_position'],
        'next_before_position',
      ),
    );
  }
}

class FederatedDirectSession {
  const FederatedDirectSession({
    required this.peer,
    required this.conversationId,
    required this.lastPosition,
  });

  final FederatedUserRef peer;
  final String conversationId;
  final int lastPosition;

  factory FederatedDirectSession.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated direct session must be an object');
    }
    final Object? convId = json['conversation_id'];
    if (convId is! String || !isValidFederationHex32(convId)) {
      throw const FormatException('direct session conversation_id invalid');
    }
    return FederatedDirectSession(
      peer: FederatedUserRef.fromJson(json['peer']),
      conversationId: convId,
      lastPosition: _requireNonNegInt(json['last_position'], 'last_position'),
    );
  }
}

class FederatedDirectSessionPage {
  const FederatedDirectSessionPage({
    required this.items,
    this.nextAfterConversationId,
  });

  final List<FederatedDirectSession> items;
  final String? nextAfterConversationId;

  factory FederatedDirectSessionPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('direct session page has invalid fields');
    }
    final Object? next = json['next_after_conversation_id'];
    if (next != null && (next is! String || !isValidFederationHex32(next))) {
      throw const FormatException('direct session cursor invalid');
    }
    return FederatedDirectSessionPage(
      items: List<FederatedDirectSession>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedDirectSession.fromJson),
      ),
      nextAfterConversationId: next as String?,
    );
  }
}

/// Client-known joined or inspected federated group bookmark (since Stage 3 does
/// not expose a `/chat/federation/groups/sessions` server listing endpoint).
class FederatedGroupBookmark {
  const FederatedGroupBookmark({
    required this.group,
    required this.name,
    this.groupNumber,
    this.origin,
    this.avatarVersion,
  });

  final FederatedGroupRef group;
  final String name;
  final String? groupNumber;
  final FederatedOrigin? origin;
  final String? avatarVersion;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'group': group.toJson(),
    'name': name,
    if (groupNumber != null) 'group_number': groupNumber,
    if (origin != null) 'origin': origin!.toJson(),
    if (avatarVersion != null) 'avatar_version': avatarVersion,
  };

  factory FederatedGroupBookmark.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group bookmark must be object');
    }
    final FederatedGroupRef group = FederatedGroupRef.fromJson(json['group']);
    final Object? name = json['name'];
    if (name is! String || name.trim().isEmpty) {
      throw const FormatException('federated group bookmark name invalid');
    }
    return FederatedGroupBookmark(
      group: group,
      name: name,
      groupNumber: json['group_number'] is String
          ? json['group_number'] as String
          : null,
      origin: json['origin'] == null
          ? null
          : FederatedOrigin.fromJson(json['origin']),
      avatarVersion: json['avatar_version'] is String
          ? json['avatar_version'] as String
          : null,
    );
  }
}

enum FederatedDeliveryState {
  pending('pending'),
  sending('sending'),
  uncertain('uncertain'),
  confirmed('confirmed'),
  cancelled('cancelled'),
  failed('failed');

  const FederatedDeliveryState(this.wire);
  final String wire;

  bool get isInFlight =>
      this == FederatedDeliveryState.pending ||
      this == FederatedDeliveryState.sending ||
      this == FederatedDeliveryState.uncertain;

  static FederatedDeliveryState fromWire(Object? raw) {
    return switch (raw) {
      'pending' => FederatedDeliveryState.pending,
      'sending' => FederatedDeliveryState.sending,
      'uncertain' => FederatedDeliveryState.uncertain,
      'confirmed' => FederatedDeliveryState.confirmed,
      'cancelled' => FederatedDeliveryState.cancelled,
      'failed' => FederatedDeliveryState.failed,
      _ => throw const FormatException('outbox state invalid'),
    };
  }
}

enum FederatedSendAccess {
  available('available'),
  offline('offline'),
  checking('checking'),
  unpaired('unpaired'),
  notMember('not_member');

  const FederatedSendAccess(this.wire);
  final String wire;

  bool get allowsInput =>
      this == FederatedSendAccess.available ||
      this == FederatedSendAccess.offline;

  static FederatedSendAccess fromWire(Object? raw) {
    return switch (raw) {
      'available' => FederatedSendAccess.available,
      'offline' => FederatedSendAccess.offline,
      'checking' => FederatedSendAccess.checking,
      'unpaired' => FederatedSendAccess.unpaired,
      'not_member' => FederatedSendAccess.notMember,
      _ => throw const FormatException('send_access invalid'),
    };
  }
}

class FederatedOutboxDraft {
  const FederatedOutboxDraft({
    required this.text,
    this.replyTo,
    this.mentions = const <FederatedUserRef>[],
  });

  final String text;
  final String? replyTo;
  final List<FederatedUserRef> mentions;

  factory FederatedOutboxDraft.fromJson(
    Object? json, {
    required String kind,
    required String clientNonce,
    required String targetStableKey,
  }) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('outbox draft must be an object');
    }
    final String draftTarget = kind == 'direct'
        ? FederatedUserRef.fromJson(json['peer']).stableKey
        : FederatedGroupRef.fromJson(json['group']).stableKey;
    if (json['client_nonce'] != clientNonce || draftTarget != targetStableKey) {
      throw const FormatException('outbox draft does not match its job');
    }
    final String text = _requireNonEmptyString(json['text'], 'text');
    if (kind == 'direct') {
      return FederatedOutboxDraft(text: text);
    }
    final Object? rawMentions = json['mentions'];
    if (rawMentions is! List<dynamic>) {
      throw const FormatException('outbox group mentions must be a list');
    }
    return FederatedOutboxDraft(
      text: text,
      replyTo: _optionalNonEmptyString(json['reply_to'], 'reply_to'),
      mentions: List<FederatedUserRef>.unmodifiable(
        rawMentions.map(FederatedUserRef.fromJson),
      ),
    );
  }
}

class FederatedQueuedSend {
  const FederatedQueuedSend({
    required this.id,
    required this.kind,
    required this.clientNonce,
    required this.targetStableKey,
    required this.state,
    this.draft,
    this.errorCode,
    this.resultDirectMessage,
    this.resultGroupMessage,
  });

  final String id;
  final String kind; // 'group' | 'direct'
  final String clientNonce;
  final String targetStableKey;
  final FederatedOutboxDraft? draft;
  final FederatedDeliveryState state;
  final String? errorCode;
  final FederatedDirectMessage? resultDirectMessage;
  final FederatedGroupMessage? resultGroupMessage;

  bool matchesTarget({required String kind, required String targetStableKey}) =>
      this.kind == kind && this.targetStableKey == targetStableKey;

  factory FederatedQueuedSend.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('queued send must be an object');
    }
    final String id = _requireNonEmptyString(json['id'], 'id');
    if (!isValidFederationLocalId(id)) {
      throw const FormatException('queued send id invalid');
    }
    final String kind = _requireNonEmptyString(json['kind'], 'kind');
    if (kind != 'group' && kind != 'direct') {
      throw const FormatException('queued send kind invalid');
    }
    final String targetKey = kind == 'direct'
        ? FederatedUserRef.fromJson(json['target']).stableKey
        : FederatedGroupRef.fromJson(json['target']).stableKey;
    final String nonce = _requireNonEmptyString(
      json['client_nonce'],
      'client_nonce',
    );
    final Object? rawDraft = json['draft'];
    final FederatedOutboxDraft? draft = rawDraft == null
        ? null
        : FederatedOutboxDraft.fromJson(
            rawDraft,
            kind: kind,
            clientNonce: nonce,
            targetStableKey: targetKey,
          );
    final Object? rawResult = json['result'];
    FederatedDirectMessage? directResult;
    FederatedGroupMessage? groupResult;
    if (rawResult != null) {
      if (rawResult is! Map<String, dynamic>) {
        throw const FormatException('queued send result must be an object');
      }
      if (kind == 'direct') {
        directResult = FederatedDirectMessage.fromJson(rawResult['message']);
      } else {
        groupResult = FederatedGroupMessage.fromJson(rawResult);
      }
    }
    return FederatedQueuedSend(
      id: id,
      kind: kind,
      clientNonce: nonce,
      targetStableKey: targetKey,
      draft: draft,
      state: FederatedDeliveryState.fromWire(json['state']),
      errorCode: json['error_code'] is String
          ? json['error_code'] as String
          : null,
      resultDirectMessage: directResult,
      resultGroupMessage: groupResult,
    );
  }
}

class FederatedTrackedOutboxEntry {
  const FederatedTrackedOutboxEntry({
    required this.id,
    required this.kind,
    required this.targetStableKey,
    required this.clientNonce,
    required this.text,
    required this.state,
    this.replyTo,
    this.mentions = const <FederatedUserRef>[],
    this.errorCode,
  });

  final String id;
  final String kind;
  final String targetStableKey;
  final String clientNonce;
  final String text;
  final String? replyTo;
  final List<FederatedUserRef> mentions;
  final FederatedDeliveryState state;
  final String? errorCode;
}

class FederatedOutboxSyncOutcome {
  const FederatedOutboxSyncOutcome({
    required this.activeEntries,
    required this.confirmedJobs,
    required this.failedEntries,
  });

  final List<FederatedTrackedOutboxEntry> activeEntries;
  final List<FederatedQueuedSend> confirmedJobs;
  final List<FederatedTrackedOutboxEntry> failedEntries;
}

class FederatedQueuePage {
  const FederatedQueuePage({
    required this.items,
    required this.nextAfterSequence,
    required this.hasMore,
  });

  final List<FederatedQueuedSend> items;
  final int nextAfterSequence;
  final bool hasMore;

  factory FederatedQueuePage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['items'] is! List ||
        json['has_more'] is! bool) {
      throw const FormatException('outbox queue page has invalid fields');
    }
    return FederatedQueuePage(
      items: List<FederatedQueuedSend>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedQueuedSend.fromJson),
      ),
      nextAfterSequence: _requireNonNegInt(
        json['next_after_sequence'],
        'next_after_sequence',
      ),
      hasMore: json['has_more'] as bool,
    );
  }
}

class FederatedRemoteGroupSession {
  const FederatedRemoteGroupSession({
    required this.group,
    this.name,
    required this.grant,
    required this.cachedThrough,
    required this.sendAccess,
  });

  final FederatedGroupRef group;
  final String? name;
  final FederatedGroupGrant grant;
  final int cachedThrough;
  final FederatedSendAccess sendAccess;

  factory FederatedRemoteGroupSession.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('remote group session must be an object');
    }
    return FederatedRemoteGroupSession(
      group: FederatedGroupRef.fromJson(json['group']),
      name: json['name'] is String ? json['name'] as String : null,
      grant: FederatedGroupGrant.fromJson(json['grant']),
      cachedThrough: _requireNonNegInt(
        json['cached_through'],
        'cached_through',
      ),
      sendAccess: FederatedSendAccess.fromWire(json['send_access']),
    );
  }
}

class FederatedRemoteGroupPage {
  const FederatedRemoteGroupPage({required this.items, this.nextAfterGroup});

  final List<FederatedRemoteGroupSession> items;
  final FederatedGroupRef? nextAfterGroup;

  factory FederatedRemoteGroupPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('remote group page has invalid fields');
    }
    return FederatedRemoteGroupPage(
      items: List<FederatedRemoteGroupSession>.unmodifiable(
        (json['items'] as List<dynamic>).map(
          FederatedRemoteGroupSession.fromJson,
        ),
      ),
      nextAfterGroup: json['next_after_group'] == null
          ? null
          : FederatedGroupRef.fromJson(json['next_after_group']),
    );
  }
}

class FederatedPeerAccess {
  const FederatedPeerAccess({required this.instanceId, required this.paired});

  final String instanceId;
  final bool paired;

  factory FederatedPeerAccess.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['paired'] is! bool) {
      throw const FormatException('peer access response invalid');
    }
    final String instanceId = _requireNonEmptyString(
      json['instance_id'],
      'instance_id',
    );
    if (!isValidFederationHex32(instanceId)) {
      throw const FormatException('peer access instance_id invalid');
    }
    return FederatedPeerAccess(
      instanceId: instanceId,
      paired: json['paired'] as bool,
    );
  }
}

class FederatedGroupMediaChunk {
  const FederatedGroupMediaChunk({
    required this.media,
    required this.offset,
    required this.base64,
    required this.sha256Hex,
    required this.complete,
  });

  final FederatedMediaInfo media;
  final int offset;
  final String base64;
  final String sha256Hex;
  final bool complete;

  factory FederatedGroupMediaChunk.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['complete'] is! bool) {
      throw const FormatException('group media chunk has invalid fields');
    }
    final String sha = _requireNonEmptyString(json['sha256'], 'sha256');
    if (!isValidFederationHex32(sha)) {
      throw const FormatException('media chunk sha256 invalid');
    }
    return FederatedGroupMediaChunk(
      media: FederatedMediaInfo.fromJson(json['media']),
      offset: _requireNonNegInt(json['offset'], 'offset'),
      base64: _requireNonEmptyString(json['base64'], 'base64'),
      sha256Hex: sha,
      complete: json['complete'] as bool,
    );
  }
}
