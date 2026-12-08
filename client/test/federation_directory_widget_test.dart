import 'package:bb_client/app.dart';
import 'package:bb_client/ui/chat/user_directory_picker.dart';
import 'package:bb_client/ui/chat/user_identity_row.dart';
import 'package:bb_client/ui/profile/group_profile_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/application_chat_fixture.dart';
import 'support/fake_profile_gateway.dart';

void main() {
  late ApplicationChatFixture fixture;
  late FakeProfileGateway profile;
  setUp(() {
    fixture = ApplicationChatFixture();
    profile = FakeProfileGateway();
  });
  tearDown(() => fixture.chat.dispose());

  Future<void> render(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(430, 880);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(theme: buildAppTheme(), home: child));
    await tester.pumpAndSettle();
  }

  testWidgets('one query renders ordinary rows and selects by user id', (
    tester,
  ) async {
    await render(
      tester,
      UserDirectoryPicker(chat: fixture.chat, profile: profile),
    );
    await tester.enterText(
      find.byKey(UserDirectoryPicker.searchKey),
      appSelfAccount,
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final Finder contact = find.byKey(UserIdentityRow.rowKey(appOtherUser));
    expect(contact, findsOneWidget);
    expect(find.byKey(UserIdentityRow.rowKey(appSelfId)), findsNothing);
    expect(
      fixture.requests.where((r) => r.url.path == '/chat/app/users/search'),
      hasLength(1),
    );
    await tester.tap(find.byType(Checkbox));
    await tester.pumpAndSettle();
    expect(find.text('确认选择（1）'), findsOneWidget);
  });

  testWidgets(
    'the ordinary notice flow approves an invitation and opens the group by conversation id',
    (tester) async {
      await render(
        tester,
        NotificationCenterHost(
          groups: fixture.groups,
          chat: fixture.chat,
          profile: profile,
        ),
      );
      expect(find.text('群聊邀请'), findsOneWidget);
      await tester.tap(find.text('接受邀请'));
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter);
      expect(fixture.noticeApproved, isFalse);
      await tester.tap(find.text('确认').hitTestable());
      await tester.pumpAndSettle();
      expect(fixture.noticeApproved, isTrue);
      expect(find.text('已处理'), findsOneWidget);
      final notice = (await fixture.groups.listNotices()).items.single;
      expect(notice.link?.conversation?.id, appOtherGroup);
      expect(
        fixture.requests.where(
          (r) => r.url.path == '/chat/notices/execute_action',
        ),
        hasLength(1),
      );
    },
  );

  testWidgets(
    'groups with the same public number open by the selected address',
    (tester) async {
      await render(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => openFindGroupDialog(
                context,
                groups: fixture.groups,
                chat: fixture.chat,
                profile: profile,
              ),
              child: const Text('查找'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('查找'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('find-group-number-input')),
        '83100461',
      );
      await tester.tap(find.byKey(const Key('find-group-submit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey(appLocalGroup)), findsOneWidget);
      expect(find.text('local.example'), findsOneWidget);
      expect(find.text('peer.example'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey(appOtherGroup)));
      await tester.pumpAndSettle();
      expect(
        fixture.requests
            .lastWhere((r) => r.url.path == '/chat/app/groups/profile')
            .body['conversation'],
        {'type': 'group', 'id': appOtherGroup},
      );
    },
  );
}
