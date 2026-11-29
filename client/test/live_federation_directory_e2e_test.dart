import 'dart:io';

import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/group_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/live_application_chat.dart';

void main() {
  final env = Platform.environment;
  final String? urlA = env['BB_LIVE_FEDERATION_A_URL'];
  final String? urlB = env['BB_LIVE_FEDERATION_B_URL'];
  final String account = env['BB_LIVE_FEDERATION_SAME_ACCOUNT'] ?? '10000401';
  final String password =
      env['BB_LIVE_FEDERATION_PASSWORD'] ?? 'SyntheticUser123';

  test('shared directory distinguishes equal public numbers and invitation is an ordinary notice', () async {
    final a = await LiveApplicationChat.connect(urlA!, account, password);
    addTearDown(a.close);
    final b = await LiveApplicationChat.connect(urlB!, account, password);
    addTearDown(b.close);
    final String aid = await a.chat.applicationUserId();
    final String bid = await b.chat.applicationUserId();
    final List<ChatUser> search = await a.search(account);
    final ChatUser aResult = (await b.search(account))
        .singleWhere((user) => user.userId == aid);
    final ChatUser bResult = search.singleWhere((user) => user.userId == bid);
    expect(aResult.account, bResult.account);
    expect(
      search
          .where((user) => user.userId == aid)
          .every((user) => user.conversation == null),
      isTrue,
    );
    expect(bResult.conversation?.isDirect, isTrue);
    final String? sameGroup = env['BB_LIVE_FEDERATION_COLLIDING_GROUP'];
    if (sameGroup != null) {
      final List<GroupProfile> matches = await a.groups.searchGroups(sameGroup);
      expect(matches.length, greaterThanOrEqualTo(2));
      expect(
        matches.map((g) => g.conversation.id).toSet(),
        hasLength(matches.length),
      );
    }

    final GroupProfile created = await a.groups.createGroup(
      operationId: 'dea546-invite-${DateTime.now().microsecondsSinceEpoch}',
      name: 'DEA-546 invitation test',
    );
    await a.groups.inviteToGroup(
      conversation: created.conversation,
      accounts: [bid],
    );
    final Notice invitation = await b.waitForNotice(
      'group_invitation',
      created,
    );
    final GroupProfile found = (await b.groups.searchGroups(
      created.groupNumber,
    )).single;
    expect(invitation.link?.conversation, found.conversation);
    final NoticeAction accept = invitation.actions.firstWhere(
      (action) => action.available,
    );
    await b.groups.executeNoticeAction(
      notificationId: invitation.id,
      actionId: accept.id,
    );
    await waitFor(
      () async =>
          (await b.groups.groupProfile(
            found.conversation,
            groupNumber: found.groupNumber,
          )).isMember
          ? true
          : null,
    );
  }, skip: urlA == null || urlB == null);
}
