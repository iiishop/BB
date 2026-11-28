/// Pure-Dart DTOs for BB Stage 3 federated group chat and bilateral DMs.
///
/// Mirrors `server/contract/src/bb_auth_contract/federation_chat.py`.
library;

import 'conversation_models.dart';
import 'federation_directory_models.dart';

const int maxFederatedChatTextLength = 1600;
const int maxFederatedGroupMentions = 12;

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
  });

  final String id;
  final int position;
  final String createdAt;
  final FederatedUserRef? author;
  final FederatedGroupMessageKind kind;
  final String text;
  final String? replyTo;
  final List<FederatedUserRef> mentions;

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
