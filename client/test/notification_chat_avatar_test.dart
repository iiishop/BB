import 'dart:async';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/os_notification.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/notification_runtime.dart';
import 'package:bb_client/services/notification_preferences.dart';
import 'package:bb_client/ui/chat/chat_header.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/notifications/os_notification_settings.dart';
import 'package:bb_client/ui/widgets/profile_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/application_chat_fixture.dart';
import 'support/avatar_fixtures.dart';

class _Preferences extends Fake
    with ChangeNotifier
    implements NotificationPreferences {
  @override
  bool muted(ConversationRef ref) => false;
}

class _Clicks extends Fake implements NotificationRuntime {
  @override
  final preferences = _Preferences();
  final clicks = StreamController<NotifyEvent>.broadcast();
  bool pending = false;
  @override
  Stream<NotifyEvent> get activations => clicks.stream;
  @override
  Stream<(AuthIdentity, ServerEvent)> get events => const Stream.empty();
  @override
  Future<bool> Function(NotifyEvent)? validateNotice;
  @override
  final permissionChanges = ValueNotifier(0);
  @override
  Map<String, bool>? get permissionState => null;
  @override
  void openPending() {
    if (pending) open(appDirect);
    pending = false;
  }

  void open(String id) => clicks.add(
    NotifyEvent(
      category: NotifyCategory.direct,
      entityId: id,
      revision: 1,
      occurredAt: DateTime.utc(2026),
      conversation: ConversationRef.parseId(id),
    ),
  );
}

void main() {
  late ApplicationChatFixture fixture;
  late _Clicks runtime;
  Future<void> mount(WidgetTester tester, {bool cold = false}) async {
    fixture = ApplicationChatFixture(includeSameNumberLocal: true)
      ..includeDirect = true;
    runtime = _Clicks()..pending = cold;
    final auth = fixture.profile.auth;
    final heartbeat = HeartbeatController(auth: auth);
    addTearDown(heartbeat.dispose);
    addTearDown(runtime.clicks.close);
    addTearDown(fixture.chat.dispose);
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: NotificationScope(
          runtime: runtime,
          child: HomeView(
            user: auth.session.user!,
            profile: fixture.profile,
            auth: auth,
            heartbeat: heartbeat,
            chat: fixture.chat,
            onSignedOut: (_) {},
            onSessionExpired: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final mode in ['cold', 'resumed', 'foreground']) {
    testWidgets(
      '$mode notification loads one peer thumbnail for header and bubble',
      (tester) async {
        await mount(tester, cold: mode == 'cold');
        if (mode != 'cold') {
          if (mode == 'resumed') {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.paused,
            );
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          } else {
            await tester.tap(find.byKey(HomeView.navNotificationsKey));
            await tester.pumpAndSettle();
          }
          runtime.open(appDirect);
          await tester.pumpAndSettle();
        }
        expect(
          tester.widget<ChatPage>(find.byType(ChatPage)).peer.userId,
          appOtherUser,
        );
        for (final type in [ChatHeader, MessageBubble]) {
          final avatar = tester.widget<ProfileAvatar>(
            find.descendant(
              of: find.byType(type),
              matching: find.byType(ProfileAvatar),
            ),
          );
          expect(avatar.bytes, isNotNull);
          expect(avatar.bytes, peerIdenticon);
        }
        expect(
          fixture.requests.where(
            (r) =>
                r.url.path == '/chat/app/users/$appOtherUser/avatar' &&
                r.url.queryParameters['variant'] == 'thumb',
          ),
          hasLength(1),
        );
      },
    );
  }
  testWidgets('late thumbnail cannot replace a same-number peer', (
    tester,
  ) async {
    await mount(tester);
    final delayed = Completer<void>();
    fixture.beforeAvatar = (id) async {
      if (id == appOtherUser) await delayed.future;
    };
    runtime.open(appDirect);
    // A pending thumbnail keeps the loading indicator animating.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    ChatHeader header() => tester.widget<ChatHeader>(find.byType(ChatHeader));
    expect(header().avatarLoading, isTrue);
    expect(header().avatarBytes, isNull);
    runtime.open(appLocalDirect);
    await tester.pumpAndSettle();
    expect(header().avatarBytes, peerReplacedAvatar);
    delayed.complete();
    await tester.pumpAndSettle();
    expect(header().avatarBytes, peerReplacedAvatar);
    runtime.open(appDirect);
    await tester.pumpAndSettle();
    expect(header().avatarBytes, peerIdenticon);
  });

  testWidgets('older conversation result cannot reopen the previous peer', (
    tester,
  ) async {
    await mount(tester);
    final delayed = Completer<void>();
    fixture.beforeConversations = () {
      fixture.beforeConversations = null;
      return delayed.future;
    };
    runtime.open(appDirect);
    await tester.pump();
    expect(fixture.beforeConversations, isNull);
    runtime.open(appLocalDirect);
    await tester.pumpAndSettle();
    delayed.complete();
    await tester.pumpAndSettle();
    expect(
      tester.widget<ChatPage>(find.byType(ChatPage)).peer.userId,
      appLocalUser,
    );
  });
}
