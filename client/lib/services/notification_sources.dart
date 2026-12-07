import '../models/chat_models.dart' show isValidMessageId;
import '../models/conversation_models.dart';
import '../models/federation_refs.dart';
import '../models/os_notification.dart';
import '../models/voice_call.dart';
import 'chat_api_client.dart';
import 'notification_event_bus.dart';

final notificationSources = <SourceAdapter>[
  (fact) => _message(fact, group: false),
  (fact) => _message(fact, group: true),
  _call,
  _space,
  _enrollment,
];

NotifyEvent? _message(NotificationFact fact, {required bool group}) {
  final cancel = const {
    'message.deleted',
    'message.recalled',
  }.contains(fact.type);
  final accessRevoked =
      group &&
      fact.type == 'conversation.access_changed' &&
      fact.data['active'] == false;
  if (!cancel &&
      !accessRevoked &&
      fact.type != 'message.available' &&
      fact.type != 'federation.message_available') {
    return null;
  }
  if (!cancel && !accessRevoked && fact.data['direction'] != 'incoming') {
    return null;
  }
  final event = ServerEvent.fromJson(fact.data);
  final conversation =
      event.conversation ??
      ConversationRef.direct(fact.account, event.peerAccount);
  if (conversation.isGroup != group) return null;
  return NotifyEvent(
    category: group ? NotifyCategory.group : NotifyCategory.direct,
    entityId: '${conversation.id}/${event.messageId}',
    revision: fact.eventId,
    conversation: conversation,
    occurredAt: fact.occurredAt,
    cancel: cancel || accessRevoked,
    cancelConversation: accessRevoked,
    mentionsMe: group && fact.data['mention'] == 'self',
    detail: fact.data['preview'] is String
        ? fact.data['preview'] as String
        : null,
    targetId: event.messageId,
  );
}

NotifyEvent? _call(NotificationFact fact) {
  if (fact.type != 'call.incoming' && fact.type != 'call.changed') return null;
  final event = ServerEvent.fromJson(fact.data);
  final call = event.call!;
  // A changed event while the invitation still rings isn't a new invitation.
  if (fact.type == 'call.changed' && call.state == VoiceCallState.ringing) {
    return null;
  }
  return NotifyEvent(
    category: NotifyCategory.call,
    entityId: call.id,
    revision: call.version,
    conversation: event.conversation,
    occurredAt: fact.occurredAt,
    expiresAt: DateTime.fromMillisecondsSinceEpoch(
      (call.expiresAt * 1000).round(),
    ),
    cancel: call.state != VoiceCallState.ringing,
    targetId: call.id,
  );
}

// Only the recipient-addressed projections can generate OS notices.
NotifyEvent? _space(NotificationFact fact) {
  if (fact.type != 'space.interaction_notice') return null;
  final data = fact.data;
  final id = data['notice_id'];
  final action = data['action'];
  final revision = data['revision'];
  final category = switch (data['interaction_kind']) {
    'comment' || 'reply' => NotifyCategory.spaceComment,
    'follow' => NotifyCategory.spaceFollow,
    'like' => NotifyCategory.spaceLike,
    'repost' => NotifyCategory.spaceRepost,
    _ => null,
  };
  if (category == null ||
      id is! String ||
      !isValidMessageId(id) ||
      revision is! int ||
      revision < 1 ||
      !const {'show', 'update', 'cancel'}.contains(action)) {
    return null;
  }
  final cancelled = action == 'cancel';
  final post = data['post_ref'];
  final comment = data['comment_ref'];
  final actor = data['actor_ref'];
  String? postKey;
  String? commentKey;
  if (!cancelled) {
    if (category == NotifyCategory.spaceFollow) {
      if (FederationRef.fromJson(actor).type != ConversationType.direct) {
        return null;
      }
    } else {
      postKey = _resourceKey(post, 'post_id');
      if (comment != null) commentKey = _resourceKey(comment, 'comment_id');
    }
  }
  return NotifyEvent(
    category: category,
    entityId: id,
    revision: revision,
    occurredAt: fact.occurredAt,
    cancel: cancelled,
    silentUpdate: action == 'update',
    targetId: id,
    spacePostKey: postKey,
    spaceCommentKey: commentKey,
  );
}

String _resourceKey(Object? ref, String idField) {
  if (ref is! Map<String, dynamic> ||
      ref['instance_id'] is! String ||
      !federationInstancePattern.hasMatch(ref['instance_id'] as String) ||
      ref[idField] is! String ||
      !isValidMessageId(ref[idField] as String)) {
    throw const FormatException('Invalid Space notification reference');
  }
  return '${ref['instance_id']}_${ref[idField]}';
}

NotifyEvent? _enrollment(NotificationFact fact) {
  if (fact.type != 'group.enrollment_notice') return null;
  final data = fact.data;
  final id = data['notice_id'];
  final kind = data['kind'];
  final state = data['state'];
  final request = data['request_id'];
  final revision = data['revision'];
  final action = data['action'];
  if (id is! String ||
      !isValidMessageId(id) ||
      request is! String ||
      !isValidMessageId(request) ||
      revision is! int ||
      revision < 1 ||
      !const {'show', 'update', 'cancel'}.contains(action) ||
      (action != 'cancel' &&
          !((kind == 'group_application' && state == 'pending') ||
              (kind == 'group_join_result' &&
                  (state == 'accepted' || state == 'rejected'))))) {
    return null;
  }
  final target = ConversationRef.fromJson(data['target'], requireGroup: true);
  return NotifyEvent(
    category: NotifyCategory.enrollment,
    entityId: '${target.id}/$request',
    revision: revision,
    occurredAt: fact.occurredAt,
    targetId: id,
    silentUpdate: action == 'update',
    cancel: action == 'cancel',
  );
}
