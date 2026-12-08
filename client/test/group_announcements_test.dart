import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/ui/chat/group_announcements.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';

void main() {
  testWidgets('announcement renders the Markdown heading once in the reader', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _AnnouncementApi();
    final chat = FakeChatService(
      self: const AuthUser(account: '10000001', username: 'reader'),
      users: [],
      api: api,
    );
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => openGroupAnnouncements(
                context,
                chat: chat,
                conversation: ConversationRef.group(
                  'group:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
                ),
                owner: true,
              ),
              child: const Text('打开公告'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开公告'));
    await tester.pumpAndSettle();
    expect(find.text('周末骑行', findRichText: true), findsOneWidget);
    expect(find.text('请带好雨衣。', findRichText: true), findsOneWidget);
    final trigger = find.byKey(const Key('group-announcement-actions'));
    await tester.tap(trigger);
    await tester.pump();
    await tester.pump(AppMotion.popoverEnter);
    expect(find.text('编辑'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(AppMotion.local ~/ 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(AppMotion.local + const Duration(milliseconds: 16));
    expect(find.text('编辑').hitTestable(), findsOneWidget);
    expect(api.deleted, isFalse);
    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump(AppMotion.local);
    expect(find.byType(AlertDialog), findsNothing);
    final confirm = find.widgetWithText(FilledButton, '删除');
    await tester.tap(confirm.hitTestable());
    await tester.pump();
    await tester.pump(AppMotion.popoverExit + const Duration(milliseconds: 16));
    expect(api.deleted, isTrue);
    expect(find.text('暂无公告'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _AnnouncementApi extends ChatApiClient {
  _AnnouncementApi() : super(baseUri: Uri.parse('http://127.0.0.1:1'));

  bool deleted = false;

  @override
  Future<Map<String, dynamic>> groupAnnouncementCommand({
    required String token,
    required ConversationRef conversation,
    required Map<String, dynamic> command,
  }) async {
    if (command['action'] == 'delete') {
      expect(command, {
        'action': 'delete',
        'announcement_id': 'a-one',
        'operation_id': 'announcement-delete-a-one',
      });
      expect(deleted, isFalse);
      deleted = true;
      return {'type': 'deleted'};
    }
    expect(command, {'action': 'list', 'limit': 30});
    return {
      'type': 'page',
      'items': [
        if (!deleted)
          {
            'id': 'a-one',
            'markdown': '# 周末骑行\n\n请带好雨衣。',
            'created_at': '2026-12-06T00:00:00Z',
            'updated_at': '2026-12-06T00:00:00Z',
            'images': [],
          },
      ],
      'next_cursor': null,
    };
  }
}
