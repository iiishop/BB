import 'conversation_models.dart';

enum NotifyCategory {
  direct('私聊消息', '收到一条新消息'),
  group('群聊消息', '收到一条群消息'),
  call('语音来电', '收到语音来电'),
  spaceComment('评论与回复', '收到一条空间评论'),
  spaceFollow('关注', '收到一条空间关注通知'),
  spaceLike('点赞', '收到一条空间点赞通知'),
  spaceRepost('转发', '收到一条空间转发通知'),
  enrollment('加群通知', '收到一条加群通知');

  const NotifyCategory(this.label, this.summary);
  final String label;
  final String summary;

  bool get isSpace => switch (this) {
    spaceComment || spaceFollow || spaceLike || spaceRepost => true,
    _ => false,
  };
}

typedef NotificationAccount = ({Uri homeServer, String stableUserId});
typedef NotificationKey = ({
  NotificationAccount account,
  NotifyCategory category,
  String entityId,
});
typedef NotificationTarget = ({NotifyEvent event, bool mayShowDetails});

class NotifyEvent {
  const NotifyEvent({
    required this.category,
    required this.entityId,
    required this.revision,
    required this.occurredAt,
    this.conversation,
    this.detail,
    this.cancel = false,
    this.mentionsMe = false,
    this.expiresAt,
    this.targetId,
    this.spacePostKey,
    this.spaceCommentKey,
    this.silentUpdate = false,
    this.cancelConversation = false,
  });

  final NotifyCategory category;
  final String entityId;
  final int revision;
  final DateTime occurredAt;
  final ConversationRef? conversation;
  final String? detail;
  final bool cancel;
  final bool mentionsMe;
  final DateTime? expiresAt;
  final String? targetId;
  final String? spacePostKey;
  final String? spaceCommentKey;
  final bool silentUpdate;
  final bool cancelConversation;

  bool get urgent => category == NotifyCategory.call;

  NotificationKey key(NotificationAccount account) =>
      (account: account, category: category, entityId: entityId);
}

class NotificationSettings {
  const NotificationSettings({
    this.enabled = true,
    this.hideDetails = false,
    this.spaceEnabled = true,
    this.disabled = const {},
  });

  final bool enabled;
  final bool hideDetails;
  final bool spaceEnabled;
  final Set<NotifyCategory> disabled;

  factory NotificationSettings.fromJson(Map<String, dynamic> json) =>
      NotificationSettings(
        enabled: json['enabled'] != false,
        hideDetails: json['hide_details'] == true,
        spaceEnabled: json['space_enabled'] != false,
        disabled: {
          if (json['disabled'] case final List<Object?> names)
            for (final category in NotifyCategory.values)
              if (names.contains(category.name)) category,
        },
      );

  Map<String, Object> toJson() => {
    'enabled': enabled,
    'hide_details': hideDetails,
    'space_enabled': spaceEnabled,
    'disabled': disabled.map((category) => category.name).toList(),
  };
}

typedef PresentedNotification = ({
  String id,
  String body,
  bool urgent,
  bool silent,
  DateTime? expiresAt,
});
