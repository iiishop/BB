import 'dart:io';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/notification_preferences.dart';
import 'package:bb_client/services/notification_runtime.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/notifications/os_notification_settings.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

void main() {
  testWidgets(
    'row opens immediately and manages the same conversation preference',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const peer = ChatUser(
        account: '10000002',
        username: '同事',
        avatarUrl: '',
        avatarVersion: 'v1',
        presence: Presence.online,
      );
      final chat = FakeChatService(
        self: const AuthUser(account: '10000001', username: '我'),
        users: [peer],
      );
      addTearDown(chat.dispose);
      final directory = Directory.systemTemp.createTempSync(
        'bb-row-menu-test-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final ref = ConversationRef.direct(chat.selfAccount, peer.account);
      final remote = _MuteRemote(ref);
      final preferences = NotificationPreferences(
        session: chat.session,
        server: chat.api.baseUri,
        remote: remote,
        directory: directory,
      );
      addTearDown(preferences.dispose);
      var selected = 0;
      final filter = ValueNotifier(false);
      addTearDown(filter.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: NotificationScope(
            runtime: _NotificationRuntime(preferences),
            child: Scaffold(
              body: UsersListView(
                chat: chat,
                profile: FakeProfileGateway(),
                onlineFilter: filter,
                onOpenChat: (_) async => selected++,
                onSelect: (_) => selected++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(UsersListView.rowKey(peer.account));
      await tester.tap(row);
      expect(selected, 1);
      expect(find.text('消息免打扰'), findsNothing);
      await tester.tap(find.byKey(UsersListView.onlineOnlyKey));
      expect(filter.value, isTrue);
      await tester.pump();
      expect(find.text('消息免打扰'), findsNothing);

      await tester.tap(row, buttons: kSecondaryMouseButton);
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter ~/ 2);
      expect(find.text('查看资料'), findsOneWidget);
      expect(selected, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);
      expect(find.text('查看资料').hitTestable(), findsNothing);

      await tester.longPress(row);
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter);
      await tester.tap(find.text('消息免打扰').hitTestable());
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);
      expect(remote.writes, [true]);
      expect(preferences.muted(ref), isTrue);
      final mute = find.descendant(
        of: row,
        matching: find.byWidgetPredicate(
          (widget) => widget is Icon && widget.semanticLabel == '消息免打扰',
        ),
      );
      expect(mute.hitTestable(), findsOneWidget);
      expect(find.text('取消免打扰').hitTestable(), findsNothing);
      expect(selected, 1);
      expect(tester.takeException(), isNull);
    },
  );
}

class _NotificationRuntime extends Fake implements NotificationRuntime {
  _NotificationRuntime(this.preferences);
  @override
  final NotificationPreferences preferences;
}

class _MuteRemote implements NotificationPreferenceRemote {
  _MuteRemote(this.ref);
  final ConversationRef ref;
  final writes = <bool>[];

  @override
  Future<MutePreference> read(
    AuthIdentity identity,
    ConversationRef conversation,
  ) async {
    expect(conversation, ref);
    return (muted: false, revision: 1);
  }

  @override
  Future<MutePreference> write(
    AuthIdentity identity,
    ConversationRef conversation,
    MutePreference desired,
    String operationId,
  ) async {
    expect(conversation, ref);
    writes.add(desired.muted);
    return (muted: desired.muted, revision: desired.revision + 1);
  }
}
