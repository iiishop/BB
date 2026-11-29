import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/live_application_chat.dart';

void main() {
  final env = Platform.environment;
  final String? url = env['BB_LIVE_STAGE4_A_URL'];
  final String? controller = env['BB_LIVE_STAGE4_CTRL_URL'];
  final String account = env['BB_LIVE_STAGE4_ACCOUNT'] ?? '10000001';
  final String password = env['BB_LIVE_STAGE4_PASSWORD'] ?? 'SyntheticUser123';

  test('partition and unpair preserve cached history and media; retry catches up once', () async {
    final client = await LiveApplicationChat.connect(url!, account, password);
    addTearDown(client.close);
    final Map<String, dynamic> fixture =
        env['BB_LIVE_STAGE4_FIXTURE_JSON'] == null
        ? await control(controller!, '/setup_group_and_media')
        : jsonDecode(env['BB_LIVE_STAGE4_FIXTURE_JSON']!)
              as Map<String, dynamic>;

    final String expectedDigest = fixture['bin_sha256'] as String;
    final int expectedSize = fixture['bin_byte_size'] as int;
    final candidates = (await client.conversations())
        .whereType<GroupConversationItem>();
    ConversationRef? group;
    Attachment? media;
    for (final item in candidates) {
      for (final message in await client.history(item.conversation)) {
        if (message.attachment?.byteSize == expectedSize) {
          group = item.conversation;
          media = message.attachment;
          break;
        }
      }
      if (media != null) break;
    }
    expect(group, isNotNull);
    expect(media, isNotNull);
    final ConversationRef address = group!;
    final Attachment attachment = media!;
    final original = await client.shared.loadScopedMediaBytes(
      conversation: address,
      mediaId: attachment.mediaId,
    );
    expect(sha256.convert(original).toString(), expectedDigest);
    final before = await client.history(address);
    expect(before, isNotEmpty);

    final String nonce = newOperationId('app-retry');
    Future<ChatMessage> send() => client.chat.api.sendConversationMessage(
      token: client.token,
      conversation: address,
      clientNonce: nonce,
      content: const [TextPart('resumed after offline')],
    );
    Future<MessagePage> read() =>
        client.shared.loadConversationHistory(conversation: address);

    await control(controller!, '/partition_b', {'down': true});
    try {
      final MessagePage offline = await read();
      expect(offline.sendCapability?.canSend, isTrue);
      expect(offline.sendCapability?.reason, isNull);
      expect(
        offline.items.map((m) => m.id),
        containsAll(before.map((m) => m.id)),
      );
      expect(
        (await client.conversations()).map((item) => item.conversation),
        contains(address),
      );
      await expectLater(
        send(),
        throwsA(
          isA<AuthFailure>()
              .having((e) => e.status, 'status', 503)
              .having((e) => e.code, 'code', 'upstream_unavailable')
              .having((e) => e.sendCapability, 'send capability', isNull),
        ),
      );
      final cached = await client.shared.loadScopedMediaBytes(
        conversation: address,
        mediaId: attachment.mediaId,
      );
      expect(sha256.convert(cached).toString(), expectedDigest);
      final reopened = await LiveApplicationChat.connect(
        url,
        account,
        password,
      );
      addTearDown(reopened.close);
      final reopenedHistory = await reopened.history(address);
      expect(
        reopenedHistory.map((m) => m.id),
        containsAll(before.map((m) => m.id)),
      );
    } finally {
      await control(controller, '/partition_b', {'down': false});
    }

    final ChatMessage committed = await send();
    final ChatMessage replay = await send();
    expect(replay.id, committed.id);
    final newHistory = await client.history(address);
    expect(
      newHistory.where((message) => message.id == committed.id),
      hasLength(1),
    );
    expect(newHistory.map((m) => m.id), containsAll(before.map((m) => m.id)));

    await control(controller, '/unpair_ab');
    try {
      final MessagePage unpaired = await read();
      expect(unpaired.sendCapability?.reason, 'unpaired');
      expect(unpaired.items, isNotEmpty);
      await expectLater(
        client.chat.api.sendConversationMessage(
          token: client.token,
          conversation: address,
          clientNonce: newOperationId('app-unpaired'),
          content: const [TextPart('must not send')],
        ),
        throwsA(
          isA<AuthFailure>()
              .having((e) => e.status, 'status', 409)
              .having((e) => e.code, 'code', 'send_unavailable')
              .having((e) => e.sendCapability?.reason, 'reason', 'unpaired'),
        ),
      );
    } finally {
      await control(controller, '/repair_ab');
    }
    final MessagePage repaired = await read();
    expect(repaired.sendCapability?.canSend, isTrue);
    expect(repaired.items.map((m) => m.id), contains(committed.id));
  }, skip: url == null || controller == null);

  final String? lifecycle = env['BB_LIVE_LIFECYCLE_FIXTURE_JSON'];
  test(
    'deletion sync invalidates open conversations and fresh local copies',
    () async {
      final fixture = jsonDecode(lifecycle!) as Map<String, dynamic>;
      final String a = fixture['a_url'] as String;
      final String user = fixture['account'] as String;
      final String pass = fixture['password'] as String;
      final String ctrl = fixture['control_url'] as String;
      final client = await LiveApplicationChat.connect(a, user, pass);
      addTearDown(client.close);
      // Fixture identifies the tracked pair by the same public values used by the directory.
      final groups = (await client.conversations())
          .whereType<GroupConversationItem>();
      final direct = (await client.conversations())
          .whereType<DirectConversationItem>();
      final String? groupAddress = fixture['group_address'] as String?;
      final String? directAddress = fixture['direct_address'] as String?;
      final String? groupNumber = fixture['group_number'] as String?;
      final String? peerAccount = fixture['peer_account'] as String?;
      final ConversationRef group =
          (groupAddress != null
                  ? groups.singleWhere(
                      (item) => item.conversation.id == groupAddress,
                    )
                  : groupNumber == null
                  ? groups.single
                  : groups.singleWhere(
                      (item) => item.groupNumber == groupNumber,
                    ))
              .conversation;
      final ConversationRef peer =
          (directAddress != null
                  ? direct.singleWhere(
                      (item) => item.conversation.id == directAddress,
                    )
                  : peerAccount == null
                  ? direct.single
                  : direct.singleWhere(
                      (item) => item.peerAccount == peerAccount,
                    ))
              .conversation;
      expect(await client.history(group), isNotEmpty);
      expect(await client.history(peer), isNotEmpty);

      await control(ctrl, '/retire');
      expect(await client.history(group), isNotEmpty);
      expect(await client.history(peer), isNotEmpty);
      await control(ctrl, '/restore');
      await waitFor(() async {
        final rows = (await client.conversations()).map(
          (item) => item.conversation,
        );
        return !rows.contains(group) && !rows.contains(peer) ? true : null;
      });
      final reopened = await LiveApplicationChat.connect(a, user, pass);
      addTearDown(reopened.close);
      expect(
        (await reopened.conversations()).map((item) => item.conversation),
        isNot(contains(peer)),
      );
      for (final ref in [group, peer]) {
        await expectLater(
          reopened.history(ref),
          throwsA(
            isA<AuthFailure>().having(
              (e) => e.status,
              'status',
              anyOf(403, 404),
            ),
          ),
        );
      }
    },
    skip: lifecycle == null,
  );
}
