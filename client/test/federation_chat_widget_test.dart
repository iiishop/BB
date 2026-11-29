import 'dart:typed_data';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/outgoing_part.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_header.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/profile/profile_artwork.dart';
import 'package:bb_client/ui/profile/profile_details.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';

import 'support/application_chat_fixture.dart';
import 'support/avatar_fixtures.dart';
import 'support/fake_profile_gateway.dart';

void main() {
  late ApplicationChatFixture fixture;
  late FakeProfileGateway profile;

  setUp(() {
    profile = FakeProfileGateway();
  });

  tearDown(() async {
    await fixture.chat.dispose();
  });

  Future<void> mountList(
    WidgetTester tester, {
    void Function(List<ChatMessage>)? onGroupMessagesChanged,
    bool withProfileService = false,
  }) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: UsersListView(
              chat: fixture.chat,
              groups: fixture.groups,
              shared: fixture.shared,
              profile: withProfileService ? fixture.profile : profile,
              onOpenChat: (user) => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChatPage(
                    peer: user,
                    chat: fixture.chat,
                    shared: fixture.shared,
                    profile: withProfileService ? fixture.profile : profile,
                  ),
                ),
              ),
              onOpenGroup: (group) => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChatPage(
                    group: group,
                    onMessagesChanged: onGroupMessagesChanged,
                    chat: fixture.chat,
                    groups: fixture.groups,
                    shared: fixture.shared,
                    profile: profile,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  bool composerEnabled(WidgetTester tester) =>
      tester.widget<ChatComposer>(find.byType(ChatComposer)).enabled;

  for (final bool mine in [false, true]) {
    testWidgets(
      'full-screen context uses sender identity when numbers match (mine=$mine)',
      (tester) async {
        fixture = ApplicationChatFixture(latestDirectMine: mine);
        await mountList(tester);
        await tester.tap(find.byKey(UsersListView.rowKey(appOtherUser)));
        await tester.pumpAndSettle();
        expect(
          tester.widget<MessageBubble>(find.byType(MessageBubble)).mine,
          mine,
        );
        await tester.tap(find.byKey(ChatComposer.expandKey));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ChatComposer.contextKey));
        await tester.pumpAndSettle();
        expect(find.text(mine ? '我\n今晚七点见' : '林麦\n今晚七点见'), findsOneWidget);
      },
    );
  }

  testWidgets('chat header opens the selected same-number profile and cover', (
    tester,
  ) async {
    fixture = ApplicationChatFixture(includeSameNumberLocal: true);
    await mountList(tester, withProfileService: true);

    for (final String userId in [appLocalUser, appOtherUser, appLocalUser]) {
      final bool local = userId == appLocalUser;
      await tester.tap(find.byKey(UsersListView.rowKey(userId)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ChatHeader.headerProfileKey));
      await tester.pumpAndSettle();

      final Finder panel = find.byType(PersonProfilePanel);
      expect(panel, findsOneWidget);
      expect(find.text('BB号 10000002'), findsOneWidget);
      expect(
        find.descendant(
          of: panel,
          matching: find.text(local ? '本机联系人' : '同号联系人'),
        ),
        findsOneWidget,
      );
      expect(find.text('我是二号成员'), local ? findsOneWidget : findsNothing);
      final ProfileSeaCover cover = tester.widget(
        find.descendant(of: panel, matching: find.byType(ProfileSeaCover)),
      );
      expect(cover.imageBytes, local ? peerReplacedAvatar : peerIdenticon);
      expect(
        fixture.requests
            .where((r) => r.url.path.startsWith('/chat/app/users/$userId/'))
            .map((r) => r.url.pathSegments.last),
        containsAll(['profile', 'cover']),
      );

      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'read-only group reason stays below the header while history scrolls',
    (tester) async {
      fixture = ApplicationChatFixture();
      fixture.disabled[appOtherGroup] = 'unpaired';
      fixture.historySize = 24;
      await mountList(tester);
      final Finder local = find.byKey(UsersListView.groupRowKey(appLocalGroup));
      final Finder other = find.byKey(UsersListView.groupRowKey(appOtherGroup));
      expect(
        tester.widget(local).runtimeType,
        tester.widget(other).runtimeType,
      );
      expect(find.text(appStatusText), findsNothing);
      await tester.tap(other);
      await tester.pumpAndSettle();
      expect(find.text('今晚七点见'), findsWidgets);
      expect(find.text(appStatusText), findsOneWidget);
      expect(composerEnabled(tester), isFalse);
      final Finder banner = find.byKey(ChatPage.sendDisabledReasonKey);
      final Finder history = find.byKey(ChatPage.listKey);
      final Finder input = find.byKey(ChatComposer.inputKey);
      final Finder attach = find.byKey(ChatComposer.attachMenuKey);
      final Finder send = find.byKey(ChatComposer.sendKey);
      final TextField field = tester.widget(input);
      expect(field.enabled, isFalse);
      expect(field.decoration?.hintText, '无法发送消息');
      expect(field.focusNode?.canRequestFocus, isFalse);
      final Rect bannerRect = tester.getRect(banner);
      expect(bannerRect.top, tester.getBottomLeft(find.byType(ChatHeader)).dy);
      expect(
        bannerRect.bottom,
        lessThanOrEqualTo(tester.getTopLeft(history).dy),
      );
      final ScrollableState scroll = tester.state(
        find.descendant(of: history, matching: find.byType(Scrollable)).first,
      );
      final double offset = scroll.position.pixels;
      await tester.drag(history, const Offset(0, 350));
      await tester.pumpAndSettle();
      expect(scroll.position.pixels, lessThan(offset));
      expect(tester.getRect(banner), bannerRect);
      await tester.tap(input);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(field.focusNode?.hasFocus, isFalse);
      for (final Finder button in [attach, send]) {
        final InkWell ink = tester.widget(
          find.descendant(of: button, matching: find.byType(InkWell)),
        );
        final Icon icon = tester.widget(
          find.descendant(of: button, matching: find.byType(Icon)),
        );
        expect(ink.onTap, isNull);
        expect(ink.canRequestFocus, isFalse);
        expect(icon.color, Theme.of(tester.element(button)).disabledColor);
      }
      await tester.tap(attach, warnIfMissed: false);
      await tester.tap(send, warnIfMissed: false);
      expect(find.byKey(ChatComposer.attachSheetKey), findsNothing);
      expect(
        fixture.requests.where((r) => r.url.path == '/chat/app/messages'),
        isEmpty,
      );

      fixture.disabled[appOtherGroup] = 'not_member';
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('你已不在群内，暂时无法发送消息。'), findsOneWidget);
      expect(find.text('今晚七点见'), findsWidgets);
      expect(composerEnabled(tester), isFalse);

      fixture.disabled[appOtherGroup] = 'an_unknown_future_reason';
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('该会话暂时无法发送消息。'), findsOneWidget);
      expect(composerEnabled(tester), isFalse);

      fixture.disabled.remove(appOtherGroup);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(composerEnabled(tester), isTrue);
      expect(find.text('该会话暂时无法发送消息。'), findsNothing);

      await tester.enterText(input, '状态变化前的草稿');
      expect(tester.widget<TextField>(input).focusNode?.hasFocus, isTrue);
      fixture.disabled[appOtherGroup] = 'unpaired';
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(input).focusNode?.hasFocus, isFalse);
      expect(tester.widget<TextField>(input).controller?.text, isEmpty);
      expect(find.text('无法发送消息'), findsOneWidget);
      fixture.disabled.remove(appOtherGroup);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(input).controller?.text, '状态变化前的草稿');

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(other, findsOneWidget);
      await tester.tap(local);
      await tester.pumpAndSettle();
      expect(find.text('今晚七点见'), findsWidgets);
      expect(composerEnabled(tester), isTrue);
    },
  );

  testWidgets(
    'unavailable group sends retry normally with the original nonce',
    (tester) async {
      fixture = ApplicationChatFixture();
      fixture.unavailable.add(appOtherGroup);
      await mountList(tester);
      await tester.tap(find.byKey(UsersListView.groupRowKey(appOtherGroup)));
      await tester.pumpAndSettle();
      final Finder input = find.byKey(ChatComposer.inputKey);
      expect(tester.widget<TextField>(input).enabled, isTrue);
      expect(find.byKey(ChatPage.sendDisabledReasonKey), findsNothing);
      const String original = '断线时的消息';
      await tester.enterText(input, original);
      await tester.tap(find.byKey(ChatComposer.sendKey));
      await tester.pumpAndSettle();
      final Finder retry = find.text('未发送 · 点按重试');
      expect(retry, findsOneWidget);
      expect(find.text(original), findsOneWidget);
      expect(tester.widget<TextField>(input).enabled, isTrue);
      expect(find.byKey(ChatPage.sendDisabledReasonKey), findsNothing);
      await tester.enterText(input, '下一条草稿');

      fixture.unavailable.remove(appOtherGroup);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      final Iterable<Map<String, dynamic>> attempts = fixture.requests
          .where((r) => r.url.path == '/chat/app/messages')
          .map((r) => r.body);
      expect(attempts, hasLength(2));
      expect(attempts.last, attempts.first);
      expect(attempts.first['client_nonce'], isA<String>());
      expect(attempts.first['conversation'], fixture.reference(appOtherGroup));
      expect(retry, findsNothing);
      expect(find.text(original), findsOneWidget);
      expect(tester.widget<TextField>(input).controller?.text, '下一条草稿');
    },
  );

  testWidgets(
    'same-number direct contact keeps returned address and sender identity',
    (tester) async {
      fixture = ApplicationChatFixture();
      await mountList(tester);
      await tester.tap(find.byKey(UsersListView.rowKey(appOtherUser)));
      await tester.pumpAndSettle();
      expect(find.text('同号联系人'), findsOneWidget);
      final MessageBubble bubble = tester.widget(find.byType(MessageBubble));
      expect(bubble.mine, isFalse);
      expect(bubble.message.conversation?.id, appDirect);

      fixture.denyNextSend = true;
      await tester.enterText(find.byKey(ChatComposer.inputKey), '保留发送内容');
      await tester.pump();
      await tester.tap(find.byKey(ChatComposer.sendKey));
      for (int i = 0; i < 12; i += 1) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final List<String> rendered = tester
          .widgetList<Text>(find.byType(Text))
          .map((text) => text.data ?? '')
          .toList();
      expect(
        find.text(appStatusText),
        findsOneWidget,
        reason:
            'Requests: ${fixture.requests.map((r) => '${r.method} ${r.url.path}').join(', ')}. Rendered: $rendered',
      );
      expect(composerEnabled(tester), isFalse);
      final Iterator<({String method, Uri url, Map<String, dynamic> body})>
      sends = fixture.requests
          .where((r) => r.url.path == '/chat/app/messages')
          .iterator;
      expect(sends.moveNext(), isTrue);
      expect(sends.current.body['conversation'], {
        'type': 'direct',
        'id': appDirect,
      });
      final Object? nonce = sends.current.body['client_nonce'];

      fixture.disabled.remove(appDirect);
      await tester.pump(const Duration(seconds: 3));
      for (int i = 0; i < 12; i += 1) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(composerEnabled(tester), isTrue);
      await tester.tap(find.text('未发送 · 点按重试'));
      for (int i = 0; i < 12; i += 1) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final Iterable<Map<String, dynamic>> attempts = fixture.requests
          .where((r) => r.url.path == '/chat/app/messages')
          .map((r) => r.body);
      expect(attempts.map((r) => r['client_nonce']), [nonce, nonce]);
      expect(find.text('已发送'), findsOneWidget);
    },
  );

  testWidgets(
    'server-capped catch-up consumes every position and de-duplicates after reopen',
    (tester) async {
      fixture = ApplicationChatFixture();
      List<ChatMessage> messages = const <ChatMessage>[];
      await mountList(
        tester,
        onGroupMessagesChanged: (items) => messages = items,
      );
      final Finder row = find.byKey(UsersListView.groupRowKey(appOtherGroup));
      await tester.tap(row);
      await tester.pumpAndSettle();
      fixture.historySize = 523;
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      final Iterable<String?> cursors = fixture.requests
          .where((r) => r.url.pathSegments.contains(appOtherGroup))
          .map((r) => r.url.queryParameters['after_position']);
      expect(
        cursors,
        containsAllInOrder([
          '1',
          '64',
          '127',
          '190',
          '253',
          '316',
          '379',
          '442',
          '505',
        ]),
      );
      expect(
        messages.map((m) => m.position),
        List<int>.generate(523, (i) => i + 1),
      );
      expect(messages.map((m) => m.id).toSet(), hasLength(messages.length));
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<MessageBubble>(find.byType(MessageBubble))
            .map((bubble) => bubble.message.id),
        contains('other-523'),
      );
    },
  );

  testWidgets(
    'group access revocation clears protected history through the existing controller',
    (tester) async {
      fixture = ApplicationChatFixture();
      await mountList(tester);
      await tester.tap(find.byKey(UsersListView.groupRowKey(appLocalGroup)));
      await tester.pumpAndSettle();
      expect(find.text('今晚七点见'), findsOneWidget);
      await fixture.shared.access.revoke(appSelfAccount, appLocalGroup);
      await tester.pumpAndSettle();
      expect(find.byType(ChatPage), findsNothing);
      expect(
        find.byKey(UsersListView.groupRowKey(appOtherGroup)),
        findsOneWidget,
      );
      expect(find.byType(MessageBubble), findsNothing);
    },
  );

  testWidgets(
    'deleted direct chat clears cached display and draft in the open page',
    (tester) async {
      fixture = ApplicationChatFixture();
      await mountList(tester);
      await tester.tap(find.byKey(UsersListView.rowKey(appOtherUser)));
      await tester.pumpAndSettle();
      expect(find.byType(MessageBubble), findsOneWidget);
      await tester.enterText(find.byKey(ChatComposer.inputKey), '准备发送的草稿');
      fixture.gone.add(appDirect);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byType(MessageBubble), findsNothing);
      expect(find.text('准备发送的草稿'), findsNothing);
      expect(find.text('会话已删除'), findsOneWidget);
      expect(composerEnabled(tester), isFalse);
    },
  );

  test('app media uploads are scoped and cached bytes stay within the reader account', () async {
    fixture = ApplicationChatFixture();
    final ConversationRef scope = ConversationRef.group(appOtherGroup);
    final String token = fixture.chat.session.identity!.token;
    final Attachment upload = await fixture.chat.api.uploadConversationMedia(
      token: token,
      conversation: scope,
      bytes: Uint8List.fromList(ApplicationChatFixture.mediaBytes),
      filename: 'sample.bin',
      mimeType: 'application/octet-stream',
    );
    expect(upload.mediaId, ApplicationChatFixture.mediaId);
    expect(
      fixture.mediaUploads.single,
      contains('name="conversation_id"\r\n\r\n$appOtherGroup'),
    );
    Future<Uint8List> read() => fixture.shared.loadScopedMediaBytes(
      conversation: scope,
      mediaId: upload.mediaId,
    );
    expect(await read(), ApplicationChatFixture.mediaBytes);
    fixture.mediaUnavailable = true;
    expect(await read(), ApplicationChatFixture.mediaBytes);
    fixture.chat.session.establish(
      token: 'second',
      user: const AuthUser(account: '10000002', username: 'Second'),
    );
    await expectLater(
      read(),
      throwsA(isA<AuthFailure>().having((e) => e.status, 'status', 502)),
    );
    expect(
      fixture.requests.where(
        (r) => r.url.path == '/chat/app/media/${upload.mediaId}',
      ),
      hasLength(2),
    );
  });

  test(
    'send rejection exposes extensible capability as received over HTTP',
    () async {
      fixture = ApplicationChatFixture();
      fixture.disabled[appOtherGroup] = 'an_unknown_future_reason';
      final outcome = await fixture.shared.sendGroupBodyOutcome(
        conversation: ConversationRef.group(appOtherGroup),
        content: [const OutgoingText('draft')],
        operationId: 'app-denial',
        markdown: true,
      );
      expect(outcome.failure?.code, 'send_unavailable');
      expect(
        outcome.failure?.sendCapability?.reason,
        'an_unknown_future_reason',
      );
      expect(outcome.failure?.sendCapability?.canSend, isFalse);
      expect(
        fixture.requests.where((r) => r.url.path == '/chat/app/messages'),
        hasLength(1),
      );
    },
  );
}
