/// Pure-Dart DTOs for BB federated directory and cross-server group requests.
///
/// Mirrors `server/contract/src/bb_auth_contract/federation_directory.py`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'conversation_models.dart';

final RegExp federationHex32Pattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp federationLocalIdPattern = RegExp(r'^[0-9a-f]{32}$');
final RegExp federationAvatarVersionPattern = RegExp(
  r'^(identicon-v1|sha256)-[0-9a-f]{64}$',
);

bool isValidFederationHex32(String value) =>
    federationHex32Pattern.hasMatch(value);

bool isValidFederationLocalId(String value) =>
    federationLocalIdPattern.hasMatch(value);

/// Stable user reference scoped to an instance's persistent identity.
class FederatedUserRef {
  const FederatedUserRef({required this.instanceId, required this.userId});

  final String instanceId;
  final String userId;

  String get stableKey => '$instanceId:$userId';

  factory FederatedUserRef.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated user ref must be an object');
    }
    final Object? instanceId = json['instance_id'];
    final Object? userId = json['user_id'];
    if (instanceId is! String ||
        !isValidFederationHex32(instanceId) ||
        userId is! String ||
        !isValidFederationLocalId(userId)) {
      throw const FormatException('federated user ref has invalid fields');
    }
    return FederatedUserRef(instanceId: instanceId, userId: userId);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'instance_id': instanceId,
    'user_id': userId,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FederatedUserRef &&
          other.instanceId == instanceId &&
          other.userId == userId;

  @override
  int get hashCode => Object.hash(instanceId, userId);
}

/// Stable group reference scoped to its owner instance's persistent identity.
class FederatedGroupRef {
  const FederatedGroupRef({required this.instanceId, required this.groupId});

  final String instanceId;
  final String groupId;

  String get stableKey => '$instanceId:$groupId';

  factory FederatedGroupRef.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group ref must be an object');
    }
    final Object? instanceId = json['instance_id'];
    final Object? groupId = json['group_id'];
    if (instanceId is! String ||
        !isValidFederationHex32(instanceId) ||
        groupId is! String ||
        !isValidGroupConversationId(groupId)) {
      throw const FormatException('federated group ref has invalid fields');
    }
    return FederatedGroupRef(instanceId: instanceId, groupId: groupId);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'instance_id': instanceId,
    'group_id': groupId,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FederatedGroupRef &&
          other.instanceId == instanceId &&
          other.groupId == groupId;

  @override
  int get hashCode => Object.hash(instanceId, groupId);
}

/// Origin instance metadata attached to directory search and inbox responses.
class FederatedOrigin {
  const FederatedOrigin({required this.instanceId, this.domain});

  final String instanceId;
  final String? domain;

  String shortInstanceId() =>
      instanceId.length >= 8 ? instanceId.substring(0, 8) : instanceId;

  String displayLabel(String localInstanceId) {
    if (instanceId == localInstanceId) {
      return '本站';
    }
    final String? value = domain;
    if (value != null && value.isNotEmpty) {
      return value;
    }
    return '实例 ${shortInstanceId()}';
  }

  factory FederatedOrigin.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated origin must be an object');
    }
    final Object? instanceId = json['instance_id'];
    final Object? domain = json['domain'];
    if (instanceId is! String ||
        !isValidFederationHex32(instanceId) ||
        (domain != null && domain is! String)) {
      throw const FormatException('federated origin has invalid fields');
    }
    return FederatedOrigin(instanceId: instanceId, domain: domain as String?);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'instance_id': instanceId,
    'domain': domain,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FederatedOrigin &&
          other.instanceId == instanceId &&
          other.domain == domain;

  @override
  int get hashCode => Object.hash(instanceId, domain);
}

class FederatedUserCard {
  const FederatedUserCard({
    required this.user,
    required this.account,
    required this.username,
  });

  final FederatedUserRef user;
  final String account;
  final String username;

  factory FederatedUserCard.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated user card must be an object');
    }
    final FederatedUserRef user = FederatedUserRef.fromJson(json['user']);
    final Object? account = json['account'];
    final Object? username = json['username'];
    if (account is! String ||
        !isValidAccount(account) ||
        username is! String ||
        username.isEmpty) {
      throw const FormatException('federated user card has invalid fields');
    }
    return FederatedUserCard(user: user, account: account, username: username);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'user': user.toJson(),
    'account': account,
    'username': username,
  };
}

class FederatedUserOriginPage {
  const FederatedUserOriginPage({
    required this.origin,
    required this.items,
    this.nextAfterAccount,
  });

  final FederatedOrigin origin;
  final List<FederatedUserCard> items;
  final String? nextAfterAccount;

  factory FederatedUserOriginPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('origin users page has invalid fields');
    }
    final Object? next = json['next_after_account'];
    if (next != null && (next is! String || !isValidAccount(next))) {
      throw const FormatException('origin users page has invalid cursor');
    }
    return FederatedUserOriginPage(
      origin: FederatedOrigin.fromJson(json['origin']),
      items: List<FederatedUserCard>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedUserCard.fromJson),
      ),
      nextAfterAccount: next as String?,
    );
  }
}

class FederatedUserSearchResult {
  const FederatedUserSearchResult({
    required this.localInstanceId,
    required this.pages,
    required this.unavailable,
  });

  final String localInstanceId;
  final List<FederatedUserOriginPage> pages;
  final List<FederatedOrigin> unavailable;

  factory FederatedUserSearchResult.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['pages'] is! List ||
        json['unavailable'] is! List) {
      throw const FormatException('user search result has invalid fields');
    }
    final Object? localId = json['local_instance_id'];
    if (localId is! String || !isValidFederationHex32(localId)) {
      throw const FormatException('user search result has invalid instance_id');
    }
    return FederatedUserSearchResult(
      localInstanceId: localId,
      pages: List<FederatedUserOriginPage>.unmodifiable(
        (json['pages'] as List<dynamic>).map(FederatedUserOriginPage.fromJson),
      ),
      unavailable: List<FederatedOrigin>.unmodifiable(
        (json['unavailable'] as List<dynamic>).map(FederatedOrigin.fromJson),
      ),
    );
  }
}

class FederatedGroupHit {
  const FederatedGroupHit({
    required this.group,
    required this.groupNumber,
    required this.name,
    required this.avatarVersion,
    required this.origin,
  });

  final FederatedGroupRef group;
  final String groupNumber;
  final String name;
  final String avatarVersion;
  final FederatedOrigin origin;

  factory FederatedGroupHit.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group hit must be an object');
    }
    final FederatedGroupRef group = FederatedGroupRef.fromJson(json['group']);
    final Object? groupNumber = json['group_number'];
    final Object? name = json['name'];
    final Object? avatarVersion = json['avatar_version'];
    if (groupNumber is! String ||
        !isValidGroupNumber(groupNumber) ||
        name is! String ||
        name.trim().isEmpty ||
        avatarVersion is! String ||
        !federationAvatarVersionPattern.hasMatch(avatarVersion)) {
      throw const FormatException('federated group hit has invalid fields');
    }
    return FederatedGroupHit(
      group: group,
      groupNumber: groupNumber,
      name: name,
      avatarVersion: avatarVersion,
      origin: FederatedOrigin.fromJson(json['origin']),
    );
  }
}

class FederatedLocatedGroup {
  const FederatedLocatedGroup({
    required this.group,
    required this.groupNumber,
    required this.name,
    required this.description,
    required this.avatarVersion,
    required this.origin,
  });

  final FederatedGroupRef group;
  final String groupNumber;
  final String name;
  final String description;
  final String avatarVersion;
  final FederatedOrigin origin;

  factory FederatedLocatedGroup.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('located group must be an object');
    }
    final FederatedGroupHit base = FederatedGroupHit.fromJson(json);
    final Object? description = json['description'];
    if (description is! String) {
      throw const FormatException('located group has invalid description');
    }
    return FederatedLocatedGroup(
      group: base.group,
      groupNumber: base.groupNumber,
      name: base.name,
      description: description,
      avatarVersion: base.avatarVersion,
      origin: base.origin,
    );
  }
}

enum FederatedGroupSearchMatch {
  none,
  unique,
  multiple,
  incomplete;

  static FederatedGroupSearchMatch? tryParse(Object? value) => switch (value) {
    'none' => FederatedGroupSearchMatch.none,
    'unique' => FederatedGroupSearchMatch.unique,
    'multiple' => FederatedGroupSearchMatch.multiple,
    'incomplete' => FederatedGroupSearchMatch.incomplete,
    _ => null,
  };
}

class FederatedGroupSearchResult {
  const FederatedGroupSearchResult({
    required this.localInstanceId,
    required this.match,
    this.profile,
    required this.matches,
    required this.unavailable,
  });

  final String localInstanceId;
  final FederatedGroupSearchMatch match;
  final FederatedLocatedGroup? profile;
  final List<FederatedGroupHit> matches;
  final List<FederatedOrigin> unavailable;

  factory FederatedGroupSearchResult.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['matches'] is! List ||
        json['unavailable'] is! List) {
      throw const FormatException('group search result has invalid fields');
    }
    final Object? localId = json['local_instance_id'];
    final FederatedGroupSearchMatch? match = FederatedGroupSearchMatch.tryParse(
      json['match'],
    );
    if (localId is! String ||
        !isValidFederationHex32(localId) ||
        match == null) {
      throw const FormatException('group search result has invalid header');
    }
    final Object? rawProfile = json['profile'];
    return FederatedGroupSearchResult(
      localInstanceId: localId,
      match: match,
      profile: rawProfile == null
          ? null
          : FederatedLocatedGroup.fromJson(rawProfile),
      matches: List<FederatedGroupHit>.unmodifiable(
        (json['matches'] as List<dynamic>).map(FederatedGroupHit.fromJson),
      ),
      unavailable: List<FederatedOrigin>.unmodifiable(
        (json['unavailable'] as List<dynamic>).map(FederatedOrigin.fromJson),
      ),
    );
  }
}

class FederatedGroupAvatar {
  const FederatedGroupAvatar({
    required this.mimeType,
    required this.base64Data,
    required this.avatarVersion,
  });

  final String mimeType;
  final String base64Data;
  final String avatarVersion;

  Uint8List decodeBytes() {
    final Uint8List bytes = base64Decode(base64Data);
    if (bytes.isEmpty) {
      throw const FormatException('group avatar bytes must not be empty');
    }
    return bytes;
  }

  factory FederatedGroupAvatar.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group avatar must be an object');
    }
    final Object? mime = json['mime_type'];
    final Object? base64Data = json['base64'];
    final Object? avatarVersion = json['avatar_version'];
    if ((mime != 'image/png' && mime != 'image/jpeg') ||
        base64Data is! String ||
        base64Data.isEmpty ||
        avatarVersion is! String ||
        !federationAvatarVersionPattern.hasMatch(avatarVersion)) {
      throw const FormatException('federated group avatar has invalid fields');
    }
    return FederatedGroupAvatar(
      mimeType: mime as String,
      base64Data: base64Data,
      avatarVersion: avatarVersion,
    );
  }
}

enum FederatedGroupRequestKind {
  invitation,
  application;

  static FederatedGroupRequestKind? tryParse(Object? value) => switch (value) {
    'invitation' => FederatedGroupRequestKind.invitation,
    'application' => FederatedGroupRequestKind.application,
    _ => null,
  };
}

class FederatedGroupRequest {
  const FederatedGroupRequest({
    required this.requestId,
    required this.group,
    required this.user,
    required this.actor,
    required this.kind,
    required this.groupName,
    required this.createdAt,
  });

  final String requestId;
  final FederatedGroupRef group;
  final FederatedUserRef user;
  final FederatedUserRef actor;
  final FederatedGroupRequestKind kind;
  final String groupName;
  final String createdAt;

  factory FederatedGroupRequest.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const FormatException('federated group request must be an object');
    }
    final Object? requestId = json['request_id'];
    final FederatedGroupRequestKind? kind = FederatedGroupRequestKind.tryParse(
      json['kind'],
    );
    final Object? groupName = json['group_name'];
    final Object? createdAt = json['created_at'];
    if (requestId is! String ||
        !isValidFederationLocalId(requestId) ||
        kind == null ||
        groupName is! String ||
        groupName.trim().isEmpty ||
        createdAt is! String ||
        createdAt.isEmpty) {
      throw const FormatException('federated group request has invalid fields');
    }
    return FederatedGroupRequest(
      requestId: requestId,
      group: FederatedGroupRef.fromJson(json['group']),
      user: FederatedUserRef.fromJson(json['user']),
      actor: FederatedUserRef.fromJson(json['actor']),
      kind: kind,
      groupName: groupName,
      createdAt: createdAt,
    );
  }
}

class FederatedOriginRequestsPage {
  const FederatedOriginRequestsPage({
    required this.origin,
    required this.items,
    this.nextBeforeRequestId,
  });

  final FederatedOrigin origin;
  final List<FederatedGroupRequest> items;
  final String? nextBeforeRequestId;

  factory FederatedOriginRequestsPage.fromJson(Object? json) {
    if (json is! Map<String, dynamic> || json['items'] is! List) {
      throw const FormatException('origin requests page has invalid fields');
    }
    final Object? next = json['next_before_request_id'];
    if (next != null && (next is! String || !isValidFederationLocalId(next))) {
      throw const FormatException('origin requests page has invalid cursor');
    }
    return FederatedOriginRequestsPage(
      origin: FederatedOrigin.fromJson(json['origin']),
      items: List<FederatedGroupRequest>.unmodifiable(
        (json['items'] as List<dynamic>).map(FederatedGroupRequest.fromJson),
      ),
      nextBeforeRequestId: next as String?,
    );
  }
}

class FederatedInboxResult {
  const FederatedInboxResult({
    required this.localInstanceId,
    required this.pages,
    required this.unavailable,
  });

  final String localInstanceId;
  final List<FederatedOriginRequestsPage> pages;
  final List<FederatedOrigin> unavailable;

  factory FederatedInboxResult.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['pages'] is! List ||
        json['unavailable'] is! List) {
      throw const FormatException('inbox result has invalid fields');
    }
    final Object? localId = json['local_instance_id'];
    if (localId is! String || !isValidFederationHex32(localId)) {
      throw const FormatException('inbox result has invalid local_instance_id');
    }
    return FederatedInboxResult(
      localInstanceId: localId,
      pages: List<FederatedOriginRequestsPage>.unmodifiable(
        (json['pages'] as List<dynamic>).map(
          FederatedOriginRequestsPage.fromJson,
        ),
      ),
      unavailable: List<FederatedOrigin>.unmodifiable(
        (json['unavailable'] as List<dynamic>).map(FederatedOrigin.fromJson),
      ),
    );
  }
}

/// Preserved federated user selection pending Stage 3 cross-server DM API.
class FederatedDirectChatSelection {
  const FederatedDirectChatSelection({
    required this.card,
    required this.origin,
  });

  final FederatedUserCard card;
  final FederatedOrigin origin;

  FederatedUserRef get user => card.user;
}

/// Preserved federated group request decision pending Stage 3 approval API.
class FederatedPendingDecisionSelection {
  const FederatedPendingDecisionSelection({
    required this.request,
    required this.origin,
    required this.action,
  });

  final FederatedGroupRequest request;
  final FederatedOrigin origin;
  final String action;
}
