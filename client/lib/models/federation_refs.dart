import 'package:crypto/crypto.dart';

import 'conversation_models.dart';

final _hex32 = RegExp(r'^[0-9a-f]{32}$');
final federationInstancePattern = RegExp(r'^[0-9a-f]{64}$');

/// An identity on its owning instance. A display number is never an ID.
class FederationRef {
  const FederationRef._(this.instanceId, this.type, this.id);

  final String instanceId;
  final ConversationType type;
  final String id;

  factory FederationRef.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json.length != 2 ||
        json['instance_id'] is! String) {
      throw const FormatException('Invalid federation reference');
    }
    final instance = json['instance_id'] as String;
    final user = json['user_id'];
    final group = json['group_id'];
    if (federationInstancePattern.hasMatch(instance)) {
      if (user is String && _hex32.hasMatch(user)) {
        return FederationRef._(instance, ConversationType.direct, user);
      }
      if (group is String && isValidGroupConversationId(group)) {
        return FederationRef._(instance, ConversationType.group, group);
      }
    }
    throw const FormatException('Invalid federation reference');
  }

  Map<String, dynamic> toJson() => {
    'instance_id': instanceId,
    (type == ConversationType.direct ? 'user_id' : 'group_id'): id,
  };

  @override
  bool operator ==(Object other) =>
      other is FederationRef &&
      instanceId == other.instanceId &&
      type == other.type &&
      id == other.id;

  @override
  int get hashCode => Object.hash(instanceId, type, id);
}

class DirectoryResolution {
  const DirectoryResolution(
    this.labels, {
    required this.incomplete,
    this.conversationRefs = const {},
    this.candidateRefs = const {},
  });

  final Map<FederationRef, String> labels;
  final bool incomplete;
  final Map<ConversationRef, FederationRef> conversationRefs;
  final Set<FederationRef> candidateRefs;

  String? sourceForSender(String senderId) {
    for (final MapEntry(:key, :value) in labels.entries) {
      // Match the sender ID from the application projection, including stale
      // directory candidates that no longer expose a conversation address.
      if (key.type == ConversationType.direct &&
          sha256.convert('${key.instanceId}/${key.id}'.codeUnits).toString() ==
              senderId) {
        return value;
      }
    }
    return null;
  }

  factory DirectoryResolution.fromJson(Map<String, dynamic> json) {
    final labels = <FederationRef, String>{};
    final conversations = <ConversationRef, FederationRef>{};
    for (final candidate in json['candidates'] as List) {
      final row = candidate as Map<String, dynamic>;
      final ref = FederationRef.fromJson(row['ref']);
      labels[ref] = row['source_label'] as String;
      if (row['conversation'] != null && row['stale'] == false) {
        conversations[ConversationRef.fromJson(row['conversation'])] = ref;
      }
    }
    return DirectoryResolution(
      json['multiple'] == true ? Map.unmodifiable(labels) : const {},
      incomplete: json['incomplete'] as bool,
      conversationRefs: Map.unmodifiable(conversations),
      candidateRefs: Set.unmodifiable(labels.keys),
    );
  }
}

class MediaResourceRef {
  const MediaResourceRef._(
    this.instanceId,
    this.conversation,
    this.messageId,
    this.mediaId,
  );

  final String instanceId;
  final ConversationRef conversation;
  final String messageId;
  final String mediaId;

  factory MediaResourceRef.fromJson(Object? json) {
    final opaque = RegExp(r'^[A-Za-z0-9_-]{1,200}$');
    if (json is! Map<String, dynamic> ||
        json.length != 4 ||
        json['instance_id'] is! String ||
        json['message_id'] is! String ||
        json['media_id'] is! String ||
        !federationInstancePattern.hasMatch(json['instance_id'] as String) ||
        !opaque.hasMatch(json['message_id'] as String) ||
        !opaque.hasMatch(json['media_id'] as String)) {
      throw const FormatException('Invalid media resource reference');
    }
    return MediaResourceRef._(
      json['instance_id'] as String,
      ConversationRef.fromJson(json['conversation']),
      json['message_id'] as String,
      json['media_id'] as String,
    );
  }

  Map<String, dynamic> toJson() => {
    'instance_id': instanceId,
    'conversation': conversation.toJson(),
    'message_id': messageId,
    'media_id': mediaId,
  };

  @override
  bool operator ==(Object other) =>
      other is MediaResourceRef &&
      instanceId == other.instanceId &&
      conversation == other.conversation &&
      messageId == other.messageId &&
      mediaId == other.mediaId;

  @override
  int get hashCode => Object.hash(instanceId, conversation, messageId, mediaId);
}
