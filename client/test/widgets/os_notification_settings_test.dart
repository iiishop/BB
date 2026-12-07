import 'dart:async';
import 'dart:io';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/os_notification.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/notification_preferences.dart';
import 'package:bb_client/ui/notifications/os_notification_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Remote implements NotificationPreferenceRemote {
  final pending = Completer<MutePreference>();
  MutePreference? requested;
  @override
  Future<MutePreference> read(
    AuthIdentity identity,
    ConversationRef conversation,
  ) async => (muted: false, revision: 3);
  @override
  Future<MutePreference> write(
    AuthIdentity identity,
    ConversationRef conversation,
    MutePreference desired,
    String operationId,
  ) {
    expect(operationId, isNotEmpty);
    requested = desired;
    return pending.future;
  }
}

void main() {
  testWidgets(
    'conversation switch applies optimistically and adopts CAS authority',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'bb-notice-widget-',
      );
      final session = AuthSession()
        ..establish(
          token: 'test',
          user: const AuthUser(account: '10000001', username: 'QA'),
        );
      final remote = _Remote();
      final preferences = NotificationPreferences(
        session: session,
        server: Uri.parse('http://localhost'),
        remote: remote,
        directory: directory,
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      addTearDown(preferences.dispose);
      final ref = ConversationRef.direct('10000001', '10000002');
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: ConversationMuteControl(
              preferences: preferences,
              conversation: ref,
            ),
          ),
        ),
      );
      await tester.pump();
      final control = find.byType(SwitchListTile);
      bool current() => tester.widget<SwitchListTile>(control).value;
      expect(current(), isFalse);
      await tester.tap(find.text('消息免打扰'));
      await tester.pump();
      expect(current(), isTrue);
      expect(remote.requested, (muted: true, revision: 3));
      expect(tester.widget<SwitchListTile>(control).onChanged, isNull);
      remote.pending.completeError(
        const NotificationRevisionConflict((muted: false, revision: 4)),
      );
      await tester.pumpAndSettle();
      expect(current(), isFalse);
      expect(find.text('其他设备已修改设置，已同步最新状态'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'settings controls preserve category preferences across overall switch',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var settings = const NotificationSettings();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) => SingleChildScrollView(
                child: NotificationSettingsControls(
                  settings: settings,
                  pending: false,
                  onChanged: (next) => setState(() => settings = next),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('私聊消息'));
      await tester.pumpAndSettle();
      expect(settings.disabled, {NotifyCategory.direct});
      await tester.tap(find.text('系统通知'));
      await tester.pumpAndSettle();
      expect(settings.enabled, isFalse);
      expect(
        tester
            .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '私聊消息'))
            .onChanged,
        isNull,
      );
      await tester.tap(find.text('系统通知'));
      await tester.pumpAndSettle();
      expect(settings.disabled, {NotifyCategory.direct});
      await tester.tap(find.text('隐藏通知详情'));
      await tester.pumpAndSettle();
      expect(settings.hideDetails, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
