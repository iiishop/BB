import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/ui/chat/chat_workspace.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/login_page.dart';
import 'package:bb_client/ui/profile/profile_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_gateway.dart';
import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const AuthUser _user = AuthUser(account: '40218765', username: 'muse.tester');

/// Heartbeat transport double: no real network inside widget tests.
class _ScriptedAuthApi extends AuthApiClient {
  _ScriptedAuthApi() : super(baseUri: Uri.parse('http://127.0.0.1:1'));

  int heartbeatStatus = 200;
  int heartbeatCalls = 0;
  int logoutCalls = 0;

  @override
  Future<LoginResult> login({
    required String account,
    required String password,
  }) async {
    return LoginResult(
      user: AuthUser(account: account, username: account),
      token: 'test-$account',
    );
  }

  @override
  Future<void> heartbeat(String token) async {
    heartbeatCalls += 1;
    if (heartbeatStatus == 401) {
      throw unauthenticated;
    }
    if (heartbeatStatus != 200) {
      throw const AuthFailure(
        status: 503,
        code: 'storage_unavailable',
        message: '存储暂不可用',
      );
    }
  }

  @override
  Future<void> logout(String token) async {
    logoutCalls += 1;
  }
}

void main() {
  late _ScriptedAuthApi api;
  late AuthService auth;
  late AuthSession session;

  setUp(() {
    api = _ScriptedAuthApi();
    session = AuthSession()..establish(token: 'widget-test-token', user: _user);
    auth = AuthService(api: api, session: session);
  });

  Widget home({
    required FakeProfileGateway profile,
    required FakeAuthGateway gateway,
    required HeartbeatController heartbeat,
    required VoidCallback onSignedOut,
    FakeChatService? chat,
  }) {
    return MaterialApp(
      theme: buildAppTheme(),
      home: HomeView(
        user: _user,
        profile: profile,
        auth: gateway,
        heartbeat: heartbeat,
        chat: chat,
        onSignedOut: (LogoutResult? _) => onSignedOut(),
        onSessionExpired: onSignedOut,
      ),
    );
  }

  testWidgets('three missed beats show the reconnect banner and keep login', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    api.heartbeatStatus = 503;
    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    addTearDown(heartbeat.dispose);
    final FakeProfileGateway profile = FakeProfileGateway();
    final FakeAuthGateway gateway = FakeAuthGateway();
    bool signedOut = false;

    await tester.pumpWidget(
      home(
        profile: profile,
        gateway: gateway,
        heartbeat: heartbeat,
        onSignedOut: () => signedOut = true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(HomeView.reconnectingBannerKey), findsNothing);

    for (int i = 0; i < 3; i++) {
      await heartbeat.beatNow();
    }
    await tester.pumpAndSettle();

    expect(find.byKey(HomeView.reconnectingBannerKey), findsOneWidget);
    expect(find.text('连接已断开，正在重连'), findsOneWidget);
    expect(signedOut, isFalse, reason: 'offline must not log the user out');
    expect(find.byKey(HomeView.avatarEntryKey), findsOneWidget);
    expect(session.hasToken, isTrue, reason: 'credentials are retained');

    api.heartbeatStatus = 200;
    await heartbeat.beatNow();
    await tester.pumpAndSettle();
    expect(find.byKey(HomeView.reconnectingBannerKey), findsNothing);
  });

  for (final double width in [390, 1080]) {
    testWidgets(
      'offline, recovery and offline preserve the list anchor at $width',
      (WidgetTester tester) async {
        tester.view.physicalSize = Size(width, 840);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final HeartbeatController heartbeat = HeartbeatController(
          auth: auth,
          missedThreshold: 1,
        );
        addTearDown(heartbeat.dispose);
        final FakeChatService chat = FakeChatService(
          self: _user,
          users: [
            for (int index = 0; index < 30; index++)
              ChatUser(
                account: '${10000002 + index}',
                username: '联系人 $index',
                presence: Presence.online,
                avatarUrl: '',
                avatarVersion: '',
              ),
          ],
        );
        await tester.pumpWidget(
          home(
            profile: FakeProfileGateway(),
            gateway: FakeAuthGateway(),
            heartbeat: heartbeat,
            onSignedOut: () => fail('the session expired'),
            chat: chat,
          ),
        );
        await tester.pumpAndSettle();
        final Finder list = find.byKey(UsersListView.listKey);
        final ScrollPosition scroll = tester
            .state<ScrollableState>(
              find.descendant(of: list, matching: find.byType(Scrollable)),
            )
            .position;
        scroll.jumpTo(610);
        await tester.pumpAndSettle();
        final double initialTop = tester.getTopLeft(list).dy;
        final double initialOffset = scroll.pixels;
        final Finder banner = find.byKey(HomeView.reconnectingBannerKey);
        for (final int status in [503, 200, 503]) {
          api.heartbeatStatus = status;
          await heartbeat.beatNow();
          await tester.pump();
          expect(scroll.pixels, initialOffset);
          if (status == 503) {
            expect(banner, findsOneWidget);
            expect(
              tester.getTopLeft(list).dy,
              closeTo(initialTop + tester.getSize(banner).height, 0.5),
            );
          } else {
            expect(banner, findsNothing);
            expect(tester.getTopLeft(list).dy, closeTo(initialTop, 0.5));
          }
        }
        expect(session.hasToken, isTrue);
      },
    );
  }

  testWidgets('the fold reverses from the rendered pane at 25%, 50% and 75%', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 840);
    tester.view.devicePixelRatio = 1;
    tester.view.displayFeatures = const [
      DisplayFeature(
        bounds: Rect.fromLTWH(500, 0, 0, 840),
        type: DisplayFeatureType.fold,
        state: DisplayFeatureState.postureFlat,
      ),
    ];
    addTearDown(tester.view.reset);
    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      home(
        profile: FakeProfileGateway(),
        gateway: FakeAuthGateway(),
        heartbeat: heartbeat,
        onSignedOut: () {},
        chat: FakeChatService(
          self: _user,
          users: const [
            ChatUser(
              account: '10000002',
              username: '星依 🌙',
              presence: Presence.online,
              avatarUrl: '',
              avatarVersion: '',
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final Finder pane = find.byKey(ChatWorkspace.chatPaneKey);
    final Finder list = find.byKey(ChatWorkspace.listPaneKey);
    final Finder grip = find.byKey(ChatWorkspace.toggleKey);
    final double openLeft = tester.getTopLeft(pane).dx;
    double left(Finder finder) => tester.getTopLeft(finder).dx;
    for (final int milliseconds in [90, 180, 270]) {
      await tester.tap(grip);
      await tester.pump();
      await tester.pump(Duration(milliseconds: milliseconds));
      final double paneBefore = left(pane);
      final double railBefore = left(list);
      // Dispatch the existing action directly to hit the exact frame even when
      // the grip is temporarily invisible between its endpoint positions.
      tester.widget<InkWell>(grip).onTap!();
      await tester.pump();
      expect(left(pane), closeTo(paneBefore, 0.5));
      expect(left(list), closeTo(railBefore, 0.5));
      await tester.pumpAndSettle();
      expect(left(pane), closeTo(openLeft, 0.5));
    }

    await tester.tap(grip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump();
    expect(left(pane), closeTo(0, 0.5));
    expect(left(list), closeTo(0, 0.5));
    await tester.pump();
    await tester.tap(grip);
    await tester.pump();
    expect(left(pane), closeTo(openLeft, 0.5));
    expect(left(list), closeTo(HomeView.railWidth, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the header avatar opens Profile in the phone layout', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      home(
        profile: FakeProfileGateway(),
        gateway: FakeAuthGateway(),
        heartbeat: heartbeat,
        onSignedOut: () {},
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(HomeView.avatarEntryKey));
    await tester.pumpAndSettle();

    final ProfilePanel panel = tester.widget<ProfilePanel>(
      find.byType(ProfilePanel),
    );
    expect(panel.mode, ProfilePanelMode.mobile);
    expect(find.byKey(ProfilePanel.accountValueKey), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(ProfilePanel.accountValueKey)).data,
      '40218765',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a 401 on profile load asks the auth flow to expire the session',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final HeartbeatController heartbeat = HeartbeatController(auth: auth);
      addTearDown(heartbeat.dispose);
      final FakeProfileGateway profile = FakeProfileGateway()
        ..failure = unauthenticated;
      bool expired = false;
      await tester.pumpWidget(
        home(
          profile: profile,
          gateway: FakeAuthGateway(),
          heartbeat: heartbeat,
          onSignedOut: () => expired = true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(expired, isTrue);
    },
  );

  testWidgets('heartbeat 401 returns the whole app to login', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final FakeAuthGateway gateway = FakeAuthGateway()..restoreResult = _user;
    final HeartbeatController heartbeat = HeartbeatController(auth: auth);
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      BbClientApp(
        authGateway: gateway,
        profile: FakeProfileGateway(),
        heartbeat: heartbeat,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(HomeView), findsOneWidget);

    api.heartbeatStatus = 401;
    await heartbeat.beatNow();
    await tester.pumpAndSettle();

    expect(find.byType(LoginPage), findsOneWidget);
    expect(find.text('登录已失效，请重新登录'), findsOneWidget);
    expect(gateway.signedOut, isTrue);
  });

  testWidgets(
    'logout from the panel returns to login and stops the heartbeat',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final FakeAuthGateway gateway = FakeAuthGateway()..restoreResult = _user;
      final HeartbeatController heartbeat = HeartbeatController(auth: auth);
      addTearDown(heartbeat.dispose);
      await tester.pumpWidget(
        BbClientApp(
          authGateway: gateway,
          profile: FakeProfileGateway(),
          heartbeat: heartbeat,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(HomeView.avatarEntryKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.logoutButtonKey));
      await tester.pumpAndSettle();

      expect(gateway.signedOut, isTrue);
      expect(find.byType(LoginPage), findsOneWidget);
      expect(heartbeat.phase, HeartbeatPhase.idle);
    },
  );
  testWidgets('a retired Home callback cannot expire a replacement login', (
    tester,
  ) async {
    final gateway = AuthService(api: api, session: AuthSession());
    final heartbeat = HeartbeatController(auth: gateway);
    addTearDown(heartbeat.dispose);
    await tester.pumpWidget(
      BbClientApp(
        authGateway: gateway,
        profile: FakeProfileGateway(),
        heartbeat: heartbeat,
      ),
    );
    await tester.pumpAndSettle();

    Future<void> signIn(String account) async {
      await tester.enterText(find.byKey(LoginPage.accountFieldKey), account);
      await tester.enterText(
        find.byKey(LoginPage.passwordFieldKey),
        'Secret42',
      );
      await tester.tap(find.byKey(LoginPage.submitButtonKey));
      await tester.pumpAndSettle();
    }

    await signIn(_user.account);
    final oldHome = tester.widget<HomeView>(find.byType(HomeView));
    await tester.tap(find.byKey(HomeView.avatarEntryKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ProfilePanel.logoutButtonKey));
    await tester.pumpAndSettle();

    const newAccount = '40218766';
    await signIn(newAccount);
    oldHome.onSessionExpired();
    await tester.pumpAndSettle();

    expect(gateway.session.identity?.account, newAccount);
    expect(
      tester.widget<HomeView>(find.byType(HomeView)).user.account,
      newAccount,
    );
    expect(find.byType(LoginPage), findsNothing);
    expect(heartbeat.isRunning, isTrue);
    heartbeat.stop();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
