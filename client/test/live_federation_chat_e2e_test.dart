import 'dart:io';

import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/live_application_chat.dart';

void main() {
  final env = Platform.environment;
  final String? urlA = env['BB_LIVE_FEDERATION_A_URL'];
  final String? urlB = env['BB_LIVE_FEDERATION_B_URL'];
  final String account = env['BB_LIVE_FEDERATION_SAME_ACCOUNT'] ?? '10000401';
  final String password =
      env['BB_LIVE_FEDERATION_PASSWORD'] ?? 'SyntheticUser123';

  test('paired instances exchange direct and group messages through the application API', () async {
    final a = await LiveApplicationChat.connect(urlA!, account, password);
    addTearDown(a.close);
    final b = await LiveApplicationChat.connect(urlB!, account, password);
    addTearDown(b.close);
    final String aid = await a.chat.applicationUserId();
    final String bid = await b.chat.applicationUserId();
    expect(aid, isNot(bid));

    final ChatUser bOnA = (await a.search(account))
        .singleWhere((user) => user.userId == bid);
    final ChatUser aOnB = (await b.search(account))
        .singleWhere((user) => user.userId == aid);
    expect(bOnA.account, aOnB.account);
    final ChatMessage direct = await a.chat.api.sendConversationMessage(
      token: a.token,
      conversation: bOnA.conversation!,
      clientNonce: newOperationId('app-dm'),
      content: const [TextPart('A to B')],
    );
    final ChatMessage received = await waitFor(() async {
      for (final message in await b.history(aOnB.conversation!)) {
        if (message.id == direct.id) return message;
      }
      return null;
    });
    expect(received.senderId, aid);
    final ChatMessage response = await b.chat.api.sendConversationMessage(
      token: b.token,
      conversation: aOnB.conversation!,
      clientNonce: newOperationId('app-dm'),
      content: const [TextPart('B to A')],
      replyToMessageId: received.id,
    );
    await waitFor(
      () async =>
          (await a.history(bOnA.conversation!))
              .any((message) => message.id == response.id)
          ? true
          : null,
    );
    expect(response.replyTo?.messageId, received.id);
    final MessageContextRecord? quote = await a.shared.loadMessageContext(
      conversation: bOnA.conversation!,
      peerUserId: bid,
      messageId: response.id,
    );
    expect(
      quote?.items.map((item) => item.id),
      containsAll([direct.id, response.id]),
    );

    expect(
      (await a.conversations()).map((item) => item.conversation),
      contains(bOnA.conversation),
    );

    final GroupProfile created = await b.groups.createGroup(
      operationId: newOperationId('app-group'),
      name: 'DEA-546 live group',
    );
    final GroupProfile found = (await a.groups.searchGroups(
      created.groupNumber,
    )).single;
    await a.groups.applyToGroup(conversation: found.conversation);
    final Notice notice = await b.waitForNotice('group_application', created);
    final NoticeAction approve = notice.actions.firstWhere(
      (action) => action.available,
    );
    await b.groups.executeNoticeAction(
      notificationId: notice.id,
      actionId: approve.id,
    );

    await waitFor(
      () async =>
          (await a.conversations()).any(
            (item) =>
                item.conversation == found.conversation &&
                item.sendCapability?.canSend == true,
          )
          ? true
          : null,
    );
    final GroupMemberPage roster = await b.groups.listGroupMembers(
      conversation: created.conversation,
    );
    expect(roster.items.map((m) => m.userId), containsAll([aid, bid]));
    final ChatMessage sent = await a.chat.api.sendConversationMessage(
      token: a.token,
      conversation: found.conversation,
      clientNonce: newOperationId('app-group-msg'),
      content: [
        const TextPart('group text '),
        MentionSendPart(bOnA.account, userId: bid),
      ],
    );
    final alerts = await b.shared.listConversationAlerts(
      conversation: created.conversation,
    );
    expect(alerts.items.map((alert) => alert.messageId), contains(sent.id));
    final updated = await b.shared.markConversationAlertsSeen(
      conversation: created.conversation,
      messageIds: [sent.id],
    );
    expect(updated.unreadMentionCount, 0);
    final ChatMessage reply = await b.chat.api.sendConversationMessage(
      token: b.token,
      conversation: created.conversation,
      clientNonce: newOperationId('app-group-reply'),
      content: const [TextPart('group reply')],
      replyToMessageId: sent.id,
    );
    await waitFor(
      () async =>
          (await a.history(found.conversation))
              .any((message) => message.id == reply.id)
          ? true
          : null,
    );
    expect(reply.replyTo?.messageId, sent.id);
    expect(
      (await a.groups.groupProfile(
        found.conversation,
        groupNumber: found.groupNumber,
      )).isMember,
      isTrue,
    );
    await a.groups.leaveGroup(conversation: found.conversation);
    await waitFor(() async {
      final profile = await a.groups.api.loadGroupProfile(
        token: a.token,
        conversation: found.conversation,
      );
      return profile.sendCapability?.canSend == false ? true : null;
    });
  }, skip: urlA == null || urlB == null);
}
