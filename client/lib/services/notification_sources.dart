import '../models/conversation_models.dart';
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

// Stage 3 fixture DTOs. Stage 4 maps the server's final projection into these
// recipient facts. Generic Space invalidations never count as notifications.
NotifyEvent? _space(NotificationFact fact) {
  if (fact.type != 'space.notification') return null;
  final data = fact.data;
  final category = switch (data['interaction_kind']) {
    'comment' || 'reply' => NotifyCategory.spaceComment,
    'follow' => NotifyCategory.spaceFollow,
    'like' => NotifyCategory.spaceLike,
    _ => null,
  };
  final id = data['notification_id'];
  final revision = data['revision'];
  final instance = data['instance_id'];
  if (category == null ||
      id is! String ||
      id.isEmpty ||
      revision is! int ||
      revision < 1 ||
      instance is! String ||
      instance.isEmpty ||
      !const {'available', 'read', 'revoked'}.contains(data['state'])) {
    return null;
  }
  return NotifyEvent(
    category: category,
    entityId: '$instance/$id',
    revision: revision,
    occurredAt: fact.occurredAt,
    cancel: data['state'] != 'available',
    targetId: id,
    detail: data['preview'] is String ? data['preview'] as String : null,
  );
}

NotifyEvent? _enrollment(NotificationFact fact) {
  if (fact.type != 'notification.available' &&
      fact.type != 'notification.changed') {
    return null;
  }
  final data = fact.data;
  final id = data['notification_id'];
  final kind = data['kind'];
  final state = data['state'];
  final request = data['request_id'];
  final revision = data['revision'];
  if (id is! String ||
      id.isEmpty ||
      !const {'group_application', 'group_join_result'}.contains(kind) ||
      request is! String ||
      request.isEmpty ||
      revision is! int ||
      revision < 1 ||
      !const {
        'pending',
        'approved',
        'rejected',
        'read',
        'revoked',
      }.contains(state)) {
    return null;
  }
  return NotifyEvent(
    category: NotifyCategory.enrollment,
    entityId: request,
    revision: revision,
    occurredAt: fact.occurredAt,
    targetId: id,
    detail: data['preview'] is String ? data['preview'] as String : null,
    cancel: state == 'read' || state == 'revoked',
  );
}
