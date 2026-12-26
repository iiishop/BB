import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:ui'
    show
        DisplayFeature,
        DisplayFeatureState,
        DisplayFeatureType,
        ImageByteFormat;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_media.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/avatar_cache.dart';
import 'package:bb_client/services/chat_api_client.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/group_mention_controller.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/profile_api_client.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/services/voice_media.dart';
import 'package:bb_client/services/webrtc_peer.dart';
import 'package:bb_client/ui/auth_shell.dart';
import 'package:bb_client/ui/chat/bubble_text.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/clipboard_paste.dart';
import 'package:bb_client/ui/chat/media_actions.dart';
import 'package:bb_client/ui/chat/media_save.dart';
import 'package:bb_client/ui/chat/media_viewer.dart';
import 'package:bb_client/ui/chat/mention_widgets.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/chat_system_entry.dart';
import 'package:bb_client/ui/chat/chat_workspace.dart';
import 'package:bb_client/ui/chat/message_bubble.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/profile_panel.dart';
import 'package:bb_client/ui/profile/profile_artwork.dart';
import 'package:bb_client/ui/profile/profile_details.dart';
import 'package:bb_client/ui/login_page.dart';
import 'package:bb_client/ui/register_page.dart';
import 'package:bb_client/ui/signed_in_view.dart';
import 'package:bb_client/ui/widgets/profile_avatar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:video_player/video_player.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/fake_auth_backend.dart';
import '../test/support/fake_auth_gateway.dart';
import '../test/support/fake_chat_backend.dart';
import '../test/support/fake_chat_service.dart';
import '../test/support/fake_profile_gateway.dart';
import '../test/support/fake_space_gateway.dart';
import 'chat_markdown_probe.dart';
import 'application_chat_probe.dart';
import 'conversation_recovery_probe.dart';
import 'desktop_notification_probe.dart';

/// Linux desktop end-to-end coverage of STEP-1 against a real HTTP upstream.
///
/// Run with: `flutter test integration_test -d linux`.
///
/// The Linux device can only launch one app per `flutter test` invocation, so
/// every desktop integration case lives in this single `*_test.dart` file.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerDesktopNotificationProbe();
  testWidgets(
    'DEA-661 conversation previews, viewed missed call and weak network',
    runConversationRecoveryProbe,
  );
  testWidgets('WebRTC desktop plugin creates a peer without media capture', (
    WidgetTester tester,
  ) async {
    if (Platform.isLinux) {
      expect(
        DynamicLibrary.process().providesSymbol(
          'flutter_web_r_t_c_plugin_register_with_registrar',
        ),
        isTrue,
      );
      if (!await isWebRtcAudioBackendAvailable()) {
        await expectLater(
          createWebRtcPeer({'iceServers': <Object>[]}),
          throwsA(isA<WebRtcAudioUnavailable>()),
        );
        debugPrint(
          'WebRTC plugin loaded; peer creation guarded (no usable Pulse server)',
        );
        return;
      }
    }
    final peer = await createWebRtcPeer({'iceServers': <Object>[]})
        .timeout(const Duration(seconds: 15));
    try {
      expect(
        await peer.getSignalingState().timeout(const Duration(seconds: 15)),
        webrtc.RTCSignalingState.RTCSignalingStateStable,
      );
      final devices = await webrtc.navigator.mediaDevices
          .enumerateDevices()
          .timeout(const Duration(seconds: 15));
      final inputs = devices
          .where((device) => device.kind == 'audioinput')
          .length;
      final outputs = devices
          .where((device) => device.kind == 'audiooutput')
          .length;
      debugPrint(
        'WebRTC device count: audioinput=$inputs audiooutput=$outputs',
      );
    } finally {
      await peer.dispose().timeout(const Duration(seconds: 15));
    }
  });
  testWidgets('Voice offers negotiate only DTLS-SRTP audio', (_) async {
    final available = await isWebRtcAudioBackendAvailable();
    final operation = WebRtcVoiceMedia.open(
      {'sdpSemantics': 'unified-plan', 'iceServers': <Object>[]},
      (_) {},
      (_) {},
    );
    if (!available) {
      await expectLater(operation, throwsA(isA<WebRtcAudioUnavailable>()));
      debugPrint('Voice SDP smoke used the unavailable audio guard');
      return;
    }
    final media = await operation.timeout(const Duration(seconds: 15));
    try {
      final sdp = await media
          .describe(offer: true)
          .timeout(const Duration(seconds: 15));
      final mediaLines = const LineSplitter()
          .convert(sdp)
          .where((line) => line.startsWith('m='))
          .toList();
      expect(mediaLines, hasLength(1));
      expect(
        mediaLines.single,
        matches(r'^m=audio \d+ (UDP|TCP)/TLS/RTP/SAVPF '),
      );
      expect(sdp, contains('a=fingerprint:'));
    } finally {
      await media.close().timeout(const Duration(seconds: 15));
    }
  });
  const MethodChannel badge = MethodChannel('bb/desktop_badge');
  testWidgets('DEA-548 Linux has no application icon badge channel', (
    WidgetTester tester,
  ) async {
    await expectLater(
      badge.invokeMethod<void>('setCount', 1),
      throwsA(isA<MissingPluginException>()),
    );
  }, skip: !Platform.isLinux);
  testWidgets(
    'DEA-548 desktop runner accepts pending counts and clears at zero',
    (WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      addTearDown(() => badge.invokeMethod<void>('setCount', 0));
      for (final int count in <int>[1, 12, 100, 1 << 32, 0]) {
        await badge.invokeMethod<void>('setCount', count);
      }
      for (final Object invalid in <Object>[-1, 1.0, true, '1']) {
        await expectLater(
          badge.invokeMethod<void>('setCount', invalid),
          throwsA(
            isA<PlatformException>().having(
              (PlatformException error) => error.code,
              'code',
              'invalid_count',
            ),
          ),
        );
      }
    },
    skip: !Platform.isWindows && !Platform.isMacOS,
  );
  testWidgets(
    'DEA-546 unified group rows, history and readonly composer',
    runApplicationChatProbe,
  );
  testWidgets(
    'DEA-531 real Markdown editor, history, viewer and drag arbitration',
    runMarkdownProbe,
    skip: markdownProbeUrl.isEmpty,
  );

  late FakeAuthBackend backend;
  late Uri backendBaseUri;
  late Directory directory;
  late SessionStore store;

  setUpAll(() async {
    backend = await FakeAuthBackend.start();
    backendBaseUri = backend.baseUri;
  });

  tearDownAll(() async {
    await backend.close();
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bb-integration-');
    store = SessionStore.atPath('${directory.path}/session.json');
  });

  tearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  AuthService newService() {
    return AuthService(
      api: AuthApiClient(baseUri: backendBaseUri),
      session: AuthSession(),
      store: SessionStore.atPath(store.file.path),
    );
  }

  Finder editable(Key key) =>
      find.descendant(of: find.byKey(key), matching: find.byType(EditableText));

  Future<void> pumpApp(
    WidgetTester tester,
    AuthGateway gateway, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(BbClientApp(authGateway: gateway));
    await tester.pumpAndSettle();
  }

  testWidgets('real HTTP: register → account → copy → login → signed in', (
    WidgetTester tester,
  ) async {
    final List<String> clipboard = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (
          MethodCall call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            final Map<dynamic, dynamic> arguments =
                call.arguments as Map<dynamic, dynamic>;
            clipboard.add(arguments['text'] as String);
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final AuthService service = newService();
    await pumpApp(tester, service);

    await tester.tap(find.byKey(LoginPage.registerLinkKey));
    await tester.pumpAndSettle();
    await tester.enterText(editable(RegisterPage.usernameFieldKey), '桌面用户');
    await tester.enterText(editable(RegisterPage.passwordFieldKey), 'Secret42');
    await tester.enterText(editable(RegisterPage.confirmFieldKey), 'Secret42');
    await tester.tap(find.byKey(RegisterPage.submitButtonKey));
    await tester.pumpAndSettle();

    expect(find.byKey(RegisterPage.accountValueKey), findsOneWidget);
    expect(find.text('87654321'), findsOneWidget);
    expect(backend.requests.last['password'], 'Secret42');
    expect(await store.read(), isNull, reason: 'register does not sign in');

    await tester.tap(find.byKey(RegisterPage.copyAccountButtonKey));
    await tester.pump();
    expect(clipboard, <String>['87654321']);
    expect(find.text('账号已复制'), findsOneWidget);

    await tester.tap(find.byKey(RegisterPage.goToLoginButtonKey));
    await tester.pumpAndSettle();
    expect(find.text('87654321'), findsOneWidget);

    await tester.enterText(editable(LoginPage.accountFieldKey), '40218765');
    await tester.enterText(editable(LoginPage.passwordFieldKey), 'Secret42');
    await tester.tap(find.byKey(LoginPage.submitButtonKey));
    await tester.pumpAndSettle();

    expect(find.byKey(SignedInView.accountValueKey), findsOneWidget);
    expect(service.session.hasToken, isTrue);
    expect(find.textContaining(backend.issuedToken), findsNothing);

    final PersistedSession? stored = await store.read();
    expect(stored?.account, '40218765');
    expect(stored?.token, backend.issuedToken);
    expect(
      (await store.file.readAsString()).contains('Secret42'),
      isFalse,
      reason: 'never persist the password',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('real HTTP: wrong password shows the shared 401 message', (
    WidgetTester tester,
  ) async {
    final AuthService service = newService();
    await pumpApp(tester, service);

    await tester.enterText(editable(LoginPage.accountFieldKey), '40218765');
    await tester.enterText(editable(LoginPage.passwordFieldKey), 'Nope1234');
    await tester.tap(find.byKey(LoginPage.submitButtonKey));
    await tester.pumpAndSettle();

    expect(find.byKey(LoginPage.errorBannerKey), findsOneWidget);
    expect(find.text('账号或密码错误'), findsOneWidget);
    expect(service.session.hasToken, isFalse);
    expect(await store.read(), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restart: a persisted credential restores the session', (
    WidgetTester tester,
  ) async {
    await newService().login(account: '40218765', password: 'Secret42');
    expect(await store.read(), isNotNull);

    // New process model: fresh session object, same credential file.
    final AuthService restarted = newService();
    await pumpApp(tester, restarted);

    expect(find.byKey(SignedInView.accountValueKey), findsOneWidget);
    expect(find.text('40218765'), findsOneWidget);
    expect(find.byKey(LoginPage.submitButtonKey), findsNothing);
    expect(restarted.session.hasToken, isTrue);
    expect(backend.log.last.path, '/auth/session');
    expect(backend.log.last.authorization, 'Bearer ${backend.issuedToken}');
    expect(find.textContaining(backend.issuedToken), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'restart: an expired credential is cleared and returns to login',
    (WidgetTester tester) async {
      await store.write(
        const PersistedSession(
          account: '40218765',
          username: 'muse.tester',
          token: 'expired-token',
        ),
      );

      final AuthService restarted = newService();
      await pumpApp(tester, restarted);

      expect(find.byKey(LoginPage.noticeKey), findsOneWidget);
      expect(find.text('登录已失效，请重新登录'), findsOneWidget);
      expect(find.byKey(SignedInView.accountValueKey), findsNothing);
      expect(await store.read(), isNull, reason: 'invalid credential removed');
      expect(restarted.session.hasToken, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('wide and compact viewports switch layout without overflow', (
    WidgetTester tester,
  ) async {
    await pumpApp(tester, newService(), size: const Size(1280, 900));
    expect(find.byKey(AuthShell.brandPanelKey), findsOneWidget);

    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    await tester.pumpAndSettle();

    expect(find.byKey(AuthShell.brandPanelKey), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('a storage failure after a real server login is not success', (
    WidgetTester tester,
  ) async {
    final AuthService failing = AuthService(
      api: AuthApiClient(baseUri: backendBaseUri),
      session: AuthSession(),
      store: SessionStore.atPath(
        '${directory.path}/failing.json',
        replace: (File temporary, File target) async {
          throw FileSystemException('injected replace failure', temporary.path);
        },
      ),
    );
    await pumpApp(tester, failing);

    await tester.enterText(editable(LoginPage.accountFieldKey), '40218765');
    await tester.enterText(editable(LoginPage.passwordFieldKey), 'Secret42');
    await tester.tap(find.byKey(LoginPage.submitButtonKey));
    await tester.pumpAndSettle();

    expect(backend.log.any((record) => record.path == '/auth/login'), isTrue);
    expect(find.text('会话存储不可用'), findsOneWidget);
    expect(find.byKey(SignedInView.accountValueKey), findsNothing);
    expect(failing.session.hasToken, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'real HTTP + Linux render: Profile edit, avatar upload and logout',
    (WidgetTester tester) async {
      final AuthService service = newService();
      await service.login(account: '40218765', password: 'Secret42');
      final ProfileService profile = ProfileService(
        api: ProfileApiClient(baseUri: backendBaseUri),
        auth: service,
        cache: AvatarCache(),
      );
      final HeartbeatController heartbeat = HeartbeatController(auth: service);
      addTearDown(heartbeat.dispose);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        BbClientApp(
          authGateway: service,
          profile: profile,
          heartbeat: heartbeat,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(HomeView), findsOneWidget);
      expect(find.byKey(HomeView.greetingKey), findsOneWidget);
      expect(find.textContaining(backend.issuedToken), findsNothing);

      await tester.tap(find.byKey(HomeView.avatarEntryKey));
      await tester.pumpAndSettle();
      expect(find.byType(ProfilePanel), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(ProfilePanel.accountValueKey)).data,
        '40218765',
      );

      // Phone layout: nickname/signature and avatar actions live in the
      // 编辑资料 sheet, so the real user path opens it first.
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.editNicknameKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('profile-edit-field')),
        '桌面昵称',
      );
      await tester.tap(find.byKey(const Key('profile-edit-save')));
      await tester.pumpAndSettle();
      expect(backend.username, '桌面昵称');
      expect(find.text('桌面昵称'), findsWidgets);

      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('更换头像').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Base64'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('avatar-source-field')),
        'data:image/png;base64,'
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
      );
      await tester.tap(find.byKey(const Key('avatar-source-apply')));
      await tester.pumpAndSettle();
      expect(backend.avatarUploaded, isTrue);
      expect(find.text('头像已更新'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(ProfilePanel.logoutButtonKey));
      await tester.pumpAndSettle();
      expect(find.byKey(LoginPage.submitButtonKey), findsOneWidget);
      await backend.logoutCompleted.future.timeout(const Duration(seconds: 4));
      expect(backend.tokenValid, isFalse, reason: 'server session deleted');
      expect(service.session.hasToken, isFalse);
      expect(await store.read(), isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'real HTTP + Linux: STEP-2 Profile edits, live reflow, avatar path and logout',
    (WidgetTester tester) async {
      final AuthService service = newService();
      await service.login(account: '40218765', password: 'Secret42');
      final ProfileService profile = ProfileService(
        api: ProfileApiClient(baseUri: backendBaseUri),
        auth: service,
        cache: AvatarCache(),
      );
      final HeartbeatController heartbeat = HeartbeatController(auth: service);
      addTearDown(heartbeat.dispose);

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        BbClientApp(
          authGateway: service,
          profile: profile,
          heartbeat: heartbeat,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(HomeView.avatarEntryKey));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.desktop,
      );

      // QA-465-03 on the real Linux renderer: shrink while the panel is open.
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.mobile,
      );
      expect(
        tester.getSize(find.byKey(ProfilePanel.panelKey)).width,
        closeTo(390, 0.1),
      );

      // After the reflow to phone the panel keeps the same state, but edits
      // are reached through the 编辑资料 sheet like a real phone user.
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('profile-edit-field')),
        '集成签名',
      );
      await tester.tap(find.byKey(const Key('profile-edit-save')));
      await tester.pumpAndSettle();
      expect(backend.signature, '集成签名');
      expect(find.text('集成签名'), findsWidgets);

      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.editNicknameKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('profile-edit-field')),
        '集成昵称',
      );
      await tester.tap(find.byKey(const Key('profile-edit-save')));
      await tester.pumpAndSettle();
      expect(backend.username, '集成昵称');

      final String versionBefore = backend.avatarVersion;
      final File avatarFile = File('${directory.path}/linux-avatar.png');
      await avatarFile.writeAsBytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
        ),
      );
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('更换头像').first);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('avatar-source-field')),
        avatarFile.path,
      );
      await tester.tap(find.byKey(const Key('avatar-source-apply')));
      await tester.pumpAndSettle();
      expect(backend.avatarVersion, isNot(versionBefore));
      expect(find.text('头像已更新'), findsOneWidget);

      backend.knownAccounts.add('87654321');
      await tester.tap(find.byKey(ProfilePanel.otherProfileKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('account-lookup-field')),
        '87654321',
      );
      await tester.tap(find.byKey(const Key('account-lookup-submit')));
      await tester.pumpAndSettle();
      expect(find.text('87654321'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      final held = Completer<void>();
      backend.holdLogout = held;
      addTearDown(() {
        backend.holdLogout = null;
        if (!held.isCompleted) held.complete();
      });
      await tester.tap(find.byKey(ProfilePanel.logoutButtonKey));
      await tester.pumpAndSettle();
      expect(find.byKey(LoginPage.submitButtonKey), findsOneWidget);
      expect(service.session.hasToken, isFalse);
      expect(await store.read(), isNull);
      expect(held.isCompleted, isFalse);
      expect(find.textContaining('服务器暂时无法确认'), findsNothing);
      held.complete();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'real HTTP + Linux: heartbeat failures keep the session and banner',
    (WidgetTester tester) async {
      final AuthService service = newService();
      await service.login(account: '40218765', password: 'Secret42');
      final ProfileService profile = ProfileService(
        api: ProfileApiClient(baseUri: backendBaseUri),
        auth: service,
        cache: AvatarCache(),
      );
      final HeartbeatController heartbeat = HeartbeatController(auth: service);
      addTearDown(heartbeat.dispose);
      addTearDown(() => backend.heartbeatStatus = 200);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        BbClientApp(
          authGateway: service,
          profile: profile,
          heartbeat: heartbeat,
        ),
      );
      await tester.pumpAndSettle();

      backend.heartbeatStatus = 503;
      for (int i = 0; i < 3; i++) {
        await heartbeat.beatNow();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(HomeView.reconnectingBannerKey), findsOneWidget);
      expect(find.text('连接已断开，正在重连'), findsOneWidget);
      expect(service.session.hasToken, isTrue);
      expect(await store.read(), isNotNull);

      backend.heartbeatStatus = 200;
      await heartbeat.beatNow();
      await tester.pumpAndSettle();
      expect(find.byKey(HomeView.reconnectingBannerKey), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'real HTTP login + Linux: unfold uses shared Profile and safe divider',
    (WidgetTester tester) async {
      // The final takeException() loses the render object's diagnostics.
      // Print them when Flutter reports the failure, and keep the assertion.
      final previousErrorHandler = FlutterError.onError;
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.dumpErrorToConsole(details, forceReport: true);
        previousErrorHandler?.call(details);
      };
      addTearDown(() => FlutterError.onError = previousErrorHandler);

      final AuthService service = newService();
      final ProfileService profile = ProfileService(
        api: ProfileApiClient(baseUri: backendBaseUri),
        auth: service,
        cache: AvatarCache(),
      );
      final HeartbeatController heartbeat = HeartbeatController(auth: service);
      addTearDown(heartbeat.dispose);
      final FakeChatService chat = FakeChatService(
        self: const AuthUser(account: '40218765', username: 'muse.tester'),
        users: <ChatUser>[
          ChatUser(
            account: '10000002',
            username: 'bob',
            avatarUrl: '/avatars/10000002.png',
            avatarVersion: 'v1',
            presence: Presence.online,
          ),
        ],
      );
      addTearDown(chat.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        BbClientApp(
          authGateway: service,
          profile: profile,
          heartbeat: heartbeat,
          chat: chat,
          space: FakeSpaceGateway(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(editable(LoginPage.accountFieldKey), '40218765');
      await tester.enterText(editable(LoginPage.passwordFieldKey), 'Secret42');
      await tester.tap(find.byKey(LoginPage.submitButtonKey));
      await tester.pumpAndSettle();
      expect(find.byType(HomeView), findsOneWidget);
      tester.view.physicalSize = const Size(1024, 768);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(HomeView.railAvatarKey));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.desktop,
      );
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      tester.view.displayFeatures = <DisplayFeature>[
        DisplayFeature(
          bounds: const Rect.fromLTWH(512, 0, 0, 768),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ];
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.folded,
      );
      await tester.tap(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('profile-edit-field')),
        '菜单展开后保存',
      );
      await tester.tap(find.byKey(const Key('profile-edit-save')));
      await tester.pumpAndSettle();
      expect(backend.signature, '菜单展开后保存');
      expect(find.text('菜单展开后保存'), findsOneWidget);
      await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(800, 840);
      tester.view.displayFeatures = <DisplayFeature>[
        DisplayFeature(
          bounds: const Rect.fromLTWH(400, 0, 0, 840),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ];
      tester.view.padding = const FakeViewPadding(
        left: 24,
        top: 20,
        right: 12,
        bottom: 16,
      );
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(ChatWorkspace.chatPaneKey)).left,
        closeTo(400, .5),
      );
      expect(
        tester.getRect(find.byKey(ChatWorkspace.toggleKey)).center.dx,
        closeTo(400, .5),
      );
      await tester.tap(find.byKey(ChatWorkspace.toggleKey));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(ChatWorkspace.chatPaneKey)).left,
        closeTo(24, .5),
      );
      await tester.tap(find.byKey(ChatWorkspace.toggleKey));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(ChatWorkspace.chatPaneKey)).left,
        closeTo(400, .5),
      );
      await tester.tap(find.byKey(HomeView.railAvatarKey));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.folded,
      );
      expect(find.byKey(ProfileSeaCover.coverKey), findsOneWidget);
      expect(find.byKey(ScallopedAvatar.photoKey), findsOneWidget);
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.changeCoverKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Base64'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('avatar-source-field')),
        _chatPng,
      );
      await tester.tap(find.byKey(const Key('avatar-source-apply')));
      await tester.pumpAndSettle();
      expect(find.textContaining('封面已更新'), findsOneWidget);
      expect(backend.coverUploadSizes.single, greaterThan(0));
      expect(backend.coverIsDefault, isFalse);
      await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.byType(ChatWorkspace), findsOneWidget);
      tester.view.displayFeatures = <DisplayFeature>[
        DisplayFeature(
          bounds: const Rect.fromLTWH(280, 0, 8, 768),
          type: DisplayFeatureType.hinge,
          state: DisplayFeatureState.postureFlat,
        ),
      ];
      tester.view.padding = FakeViewPadding.zero;
      tester.view.physicalSize = const Size(1024, 768);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(HomeView.railAvatarKey));
      await tester.pumpAndSettle();
      expect(
        tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
        ProfilePanelMode.folded,
      );
      expect(
        tester.getRect(find.byKey(ProfilePanel.panelKey)),
        const Rect.fromLTWH(0, 0, 280, 768),
      );
      await tester.ensureVisible(find.byKey(ProfilePanel.editProfileKey));
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      final String avatarBefore = backend.avatarVersion;
      final Finder remove = find.byKey(ProfilePanel.removeAvatarKey);
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      expect(remove.hitTestable(), findsOneWidget);
      expect(tester.getRect(remove).right, lessThanOrEqualTo(280));
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(backend.avatarVersion, isNot(avatarBefore));
      expect(backend.avatarUploaded, isFalse);
      expect(find.text('已恢复默认头像'), findsOneWidget);
      await tester.ensureVisible(find.byKey(ProfilePanel.closeButtonKey));
      await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      tester.view.displayFeatures = <DisplayFeature>[];
      tester.view.physicalSize = const Size(1024, 480);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(HomeView.railAvatarKey));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(ProfilePanel.editProfileKey));
      await tester.tap(find.byKey(ProfilePanel.editProfileKey));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      expect(
        find.byKey(ProfilePanel.editSignatureKey).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byKey(ProfilePanel.editSignatureKey));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('profile-edit-field')),
        '矮窗口保存',
      );
      await tester.tap(find.byKey(const Key('profile-edit-save')));
      await tester.pumpAndSettle();
      expect(backend.signature, '矮窗口保存');
      expect(find.text('矮窗口保存'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('real HTTP + Linux: resized Profile panel exits to the left', (
    WidgetTester tester,
  ) async {
    final AuthService service = newService();
    await service.login(account: '40218765', password: 'Secret42');
    final ProfileService profile = ProfileService(
      api: ProfileApiClient(baseUri: backendBaseUri),
      auth: service,
      cache: AvatarCache(),
    );
    final HeartbeatController heartbeat = HeartbeatController(auth: service);
    addTearDown(heartbeat.dispose);

    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      BbClientApp(authGateway: service, profile: profile, heartbeat: heartbeat),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(HomeView.avatarEntryKey));
    await tester.pumpAndSettle();
    expect(
      tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
      ProfilePanelMode.desktop,
    );

    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(
      tester.widget<ProfilePanel>(find.byType(ProfilePanel)).mode,
      ProfilePanelMode.mobile,
    );
    final double before = tester
        .getTopLeft(find.byKey(ProfilePanel.panelKey))
        .dx;
    Navigator.of(tester.element(find.byType(ProfilePanel))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final double during = tester
        .getTopLeft(find.byKey(ProfilePanel.panelKey))
        .dx;
    expect(
      during,
      lessThan(before - 1),
      reason: 'resized mobile panel must slide left, not fade in place',
    );
    await tester.pumpAndSettle();
    expect(find.byType(ProfilePanel), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restart: an unreachable server keeps the credential and warns', (
    WidgetTester tester,
  ) async {
    await newService().login(account: '40218765', password: 'Secret42');
    await backend.close();

    final AuthService restarted = newService();
    await pumpApp(tester, restarted);

    expect(find.byKey(LoginPage.noticeKey), findsOneWidget);
    expect(find.text('暂时无法验证登录状态，请检查网络后重试'), findsOneWidget);
    expect(find.byKey(SignedInView.accountValueKey), findsNothing);
    final PersistedSession? kept = await store.read();
    expect(kept?.token, backend.issuedToken, reason: 'credential kept');
    expect(restarted.session.hasToken, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('real HTTP: users home opens chat, image renders, text sends', (
    WidgetTester tester,
  ) async {
    final FakeChatBackend chatBackend = await FakeChatBackend.start(
      users: <String, String>{'10000001': 'alice', '10000002': 'bob'},
    );
    final Directory chatRoot = await Directory.systemTemp.createTemp(
      'bb-chat-integration-',
    );
    final AuthSession chatSession = AuthSession()
      ..establish(
        token: chatBackend.tokenFor('10000001'),
        user: const AuthUser(account: '10000001', username: 'alice'),
      );
    final ChatService chatService = ChatService(
      api: ChatApiClient(baseUri: chatBackend.baseUri),
      session: chatSession,
      ledger: ChatLedger.atPath('${chatRoot.path}/ledger.json'),
      cacheRoot: Directory('${chatRoot.path}/cache'),
      webSocketHints: false,
    );
    final String imageId = await chatBackend.addImage(
      owner: '10000002',
      peer: '10000001',
      bytes: base64Decode(_chatPng),
      filename: 'photo.png',
    );
    await chatBackend.seedMessage(
      sender: '10000002',
      target: '10000001',
      text: '你好，图片在下面',
      mediaId: imageId,
    );
    final HeartbeatController chatHeartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: chatBackend.baseUri),
        session: chatSession,
      ),
    );
    addTearDown(chatHeartbeat.dispose);
    addTearDown(chatService.dispose);
    addTearDown(chatBackend.close);
    addTearDown(() async {
      if (await chatRoot.exists()) {
        await chatRoot.delete(recursive: true);
      }
    });

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final FakeAuthGateway chatAuth = FakeAuthGateway()
      ..restoreResult = const AuthUser(account: '10000001', username: 'alice');
    await tester.pumpWidget(
      BbClientApp(
        authGateway: chatAuth,
        profile: FakeProfileGateway(),
        heartbeat: chatHeartbeat,
        chat: chatService,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(UsersListView.rowKey('10000002')), findsOneWidget);
    await tester.tap(find.byKey(UsersListView.rowKey('10000002')));
    await tester.pumpAndSettle();
    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.text('你好，图片在下面'), findsOneWidget);
    expect(find.byType(Image), findsWidgets);

    // DEA-471: the rendered body image opens the full-screen viewer.
    await tester.tap(find.byKey(ValueKey<String>('chat-media-$imageId')));
    await tester.pumpAndSettle();
    expect(find.byType(MediaViewer), findsOneWidget);
    expect(find.text('第 1 / 共 1'), findsOneWidget);
    await tester.tap(find.byKey(MediaViewer.closeKey));
    await tester.pumpAndSettle();
    expect(find.byType(MediaViewer), findsNothing);

    await tester.enterText(find.byKey(ChatComposer.inputKey), 'Linux 集成发送');
    await tester.tap(find.byKey(ChatComposer.sendKey));
    await tester.pumpAndSettle();
    expect(find.text('Linux 集成发送'), findsOneWidget);

    final MessagePage page = await chatService.loadConversation(
      peerAccount: '10000002',
    );
    expect(
      page.items.any(
        (ChatMessage message) => message.parts.any(
          (MessagePart part) => part is TextPart && part.text == 'Linux 集成发送',
        ),
      ),
      isTrue,
    );

    // DEA-494 in the real Linux embedder: coming back to the phone list keeps
    // the note on the conversation just opened, and the avatar stays outside.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(UsersListView.noteKey('10000002')), findsOneWidget);
    final Rect avatar = tester.getRect(
      find.byKey(UsersListView.avatarKey('10000002')),
    );
    final Rect note = tester.getRect(
      find.byKey(UsersListView.noteKey('10000002')),
    );
    expect(note.left, greaterThan(avatar.right));
    expect(tester.takeException(), isNull);
  });

  const mentionProbe = String.fromEnvironment('BB_GROUP_MENTION_PROBE');
  if (mentionProbe.isNotEmpty) {
    final fixture = jsonDecode(
      File(mentionProbe).readAsStringSync(),
    ) as Map<String, dynamic>;
    final origin = Uri.parse(fixture['origin'] as String);
    final sameAccounts = (fixture['same_accounts'] as List).cast<String>();
    final orders = [sameAccounts, sameAccounts.reversed.toList()];
    final screenshotDir = fixture['screenshots'] as String?;
    const sameNameText = '🙂 @小林 / @小林 / @小林';

    ProfileService mentionProfiles(AuthSession session) => ProfileService(
      api: ProfileApiClient(baseUri: origin),
      auth: AuthService(
        api: AuthApiClient(baseUri: origin),
        session: session,
        store: store,
      ),
    );

    Finder mentionBubble(String id) => find.byWidgetPredicate(
      (widget) => widget is MessageBubble && widget.message.id == id,
      description: 'message bubble $id',
    );
    Finder transcript() => find.byKey(ChatPage.listKey);
    ScrollController transcriptScroll(WidgetTester tester) =>
        tester.widget<ListView>(transcript()).controller!;

    Future<void> waitFor(
      WidgetTester tester,
      bool Function() ready,
      String description,
    ) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: description);
      await tester.pumpAndSettle();
    }

    Future<Finder> reveal(WidgetTester tester, String messageId) async {
      final bubble = mentionBubble(messageId);
      final scroll = transcriptScroll(tester);
      if (bubble.evaluate().isEmpty) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
      }
      await tester.scrollUntilVisible(
        bubble,
        -160,
        scrollable: find.byWidgetPredicate(
          (widget) => widget is Scrollable && widget.controller == scroll,
        ),
      );
      await tester.pumpAndSettle();
      expect(bubble, findsOneWidget);
      return bubble;
    }

    Future<void> captureMentionView(GlobalKey boundary, String name) async {
      if (screenshotDir == null) {
        return;
      }
      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await render.toImage();
      try {
        final png = (await image.toByteData(format: ImageByteFormat.png))!;
        await File('$screenshotDir/$name.png')
            .writeAsBytes(png.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    }

    Future<void> clickSameNameMentions(
      WidgetTester tester,
      String messageId,
      List<String> accounts, {
      GlobalKey? captureBoundary,
      bool verifyGestures = false,
    }) async {
      final bubble = await reveal(tester, messageId);
      final message = tester.widget<MessageBubble>(bubble).message;
      final List<Key> keys;
      if (message.bodyFormat == 'markdown') {
        expect(
          message.parts
              .whereType<TextPart>()
              .map((part) => part.text)
              .join()
              .trimLeft(),
          sameNameText,
        );
        expect(
          message.parts.whereType<MentionPart>().map((part) => part.account),
          accounts,
        );
        expect((message.parts.last as TextPart).mentions, isEmpty);
        keys = [
          for (final (index, part) in message.parts.indexed)
            if (part is MentionPart)
              MessageBubble.mentionKeyFor(message.identity, index, 0),
        ];
      } else {
        final part = message.parts.single as TextPart;
        expect(part.text, sameNameText);
        expect(
          part.mentions.map((span) => (span.start, span.end, span.account)),
          [(3, 6, accounts.first), (9, 12, accounts.last)],
        );
        keys = [
          for (final start in [3, 9])
            MessageBubble.mentionKeyFor(message.identity, 0, start),
        ];
        expect(
          find.byKey(
            MessageBubble.mentionKeyFor(
              message.identity,
              0,
              part.text.lastIndexOf('@'),
            ),
          ),
          findsNothing,
        );
      }
      final scroll = transcriptScroll(tester);
      final double historyOffset = scroll.position.maxScrollExtent - 10;
      if (scroll.offset > historyOffset) {
        // Keep the recent message visible while exercising a return in history.
        scroll.jumpTo(historyOffset);
        await tester.pumpAndSettle();
      }
      final offset = scroll.offset;
      expect(offset, lessThan(scroll.position.maxScrollExtent));
      for (final (index, key) in keys.indexed) {
        final pill = find.byKey(key);
        final avatar = find.descendant(
          of: pill,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is ProfileAvatar && widget.bytes?.isNotEmpty == true,
          ),
        );
        await waitFor(
          tester,
          () => avatar.evaluate().length == 1,
          'mention avatar bytes',
        );
        expect(tester.getSize(avatar), const Size(16, 16));
        expect(pill.hitTestable(), findsOneWidget);
        final pillPosition = tester.getTopLeft(pill);
        if (index == 0 && captureBoundary != null) {
          await captureMentionView(captureBoundary, 'flutter-chat');
        }
        await tester.tap(pill);
        await tester.pumpAndSettle();
        final accountLabel = find.text('BB号 ${accounts[index]}');
        await waitFor(
          tester,
          () => accountLabel.evaluate().length == 1,
          'profile for ${accounts[index]}',
        );
        expect(find.byType(PersonProfilePanel), findsOneWidget);
        if (index == 0 && captureBoundary != null) {
          await captureMentionView(captureBoundary, 'flutter-profile');
        }
        await tester.tap(find.byType(CloseButton).hitTestable());
        await tester.pumpAndSettle();
        expect(find.byType(PersonProfilePanel), findsNothing);
        expect(scroll.offset, moreOrLessEquals(offset, epsilon: 0.5));
        expect(tester.getTopLeft(pill), pillPosition);
      }
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: bubble,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is RichText &&
                widget.text.toPlainText().endsWith('/ @小林'),
          ),
        ),
      );
      final start = paragraph.text.toPlainText().lastIndexOf('@');
      final plain = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + '@小林'.length),
      );
      expect(plain, isNotEmpty);
      await tester.tapAt(paragraph.localToGlobal(plain.first.toRect().center));
      await tester.pumpAndSettle();
      expect(find.byType(PersonProfilePanel), findsNothing);
      expect(scroll.offset, moreOrLessEquals(offset, epsilon: 0.5));

      if (verifyGestures) {
        final pill = find.byKey(keys.first);
        final compact = tester.view.physicalSize.width < 600;
        if (compact) {
          await tester.longPress(pill);
        } else {
          await tester.tapAt(
            tester.getCenter(pill),
            buttons: kSecondaryMouseButton,
            kind: PointerDeviceKind.mouse,
          );
        }
        await tester.pumpAndSettle();
        expect(find.byKey(MessageBubble.replyActionKey), findsOneWidget);
        expect(find.byType(PersonProfilePanel), findsNothing);
        if (compact) {
          await tester.tap(find.byKey(MessageBubble.sheetCancelKey));
          await tester.pumpAndSettle();
          await tester.drag(pill, const Offset(-88, 0));
          await tester.pumpAndSettle();
          expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
          expect(find.byType(PersonProfilePanel), findsNothing);
          await tester.tap(find.byKey(ChatComposer.replyCancelKey));
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        }
        await tester.pumpAndSettle();
      }
    }

    testWidgets('DEA-527 real MCP group bubble', (tester) async {
      final auth = AuthSession()
        ..establish(
          token: fixture['token'] as String,
          user: AuthUser(account: fixture['viewer'] as String, username: '小林'),
        );
      final chat = ChatService(
        api: ChatApiClient(baseUri: origin),
        session: auth,
        ledger: ChatLedger.inMemory(),
        cacheRoot: directory,
        webSocketHints: false,
      );
      addTearDown(chat.dispose);
      final shared = chat.sharedConversations;
      final group = (await shared.listSharedConversations()).items
          .whereType<GroupConversationItem>()
          .singleWhere((item) => item.conversation.id == fixture['group']);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final profile = mentionProfiles(auth);
      final camera = GlobalKey();
      List<String> sameNameIds = [];
      for (int opening = 0; opening < 2; opening++) {
        await tester.pumpWidget(
          RepaintBoundary(
            key: camera,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: buildAppTheme(),
              home: ChatPage(
                group: group,
                chat: chat,
                shared: shared,
                groups: chat.groups,
                profile: profile,
              ),
            ),
          ),
        );
        await waitFor(
          tester,
          () => transcript().evaluate().isNotEmpty,
          'group chat',
        );
        final first = await reveal(tester, fixture['first'] as String);
        expect(first, findsOneWidget);
        final firstMessage = tester.widget<MessageBubble>(first).message;
        expect(
          (firstMessage.parts.single as TextPart).text,
          '请 @小林 看图，@小陈 回一下',
        );
        expect(
          find.byKey(MessageBubble.mentionKeyFor(firstMessage.identity, 0, 2)),
          findsOneWidget,
        );

        final mixed = mentionBubble(fixture['mixed'] as String);
        expect(mixed, findsOneWidget);
        final mixedMessage = tester.widget<MessageBubble>(mixed).message;
        expect((mixedMessage.parts.first as TextPart).text, '@小陈@小林 纯文本@小林');
        expect((mixedMessage.parts.last as TextPart).text, '末尾 @小林');
        final before = find.byKey(
          MessageBubble.mentionKeyFor(mixedMessage.identity, 0, 0),
        );
        final image = find.descendant(
          of: mixed,
          matching: find.byKey(
            ValueKey<String>('chat-media-${fixture['image']}'),
          ),
        );
        final after = find.byKey(
          MessageBubble.mentionKeyFor(mixedMessage.identity, 2, 3),
        );
        expect(before.hitTestable(), findsOneWidget);
        expect(image.hitTestable(), findsOneWidget);
        expect(after.hitTestable(), findsOneWidget);
        expect(
          find.descendant(
            of: image,
            matching: find.byWidgetPredicate(
              (widget) => widget is RawImage && widget.image != null,
            ),
          ),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(first).dy,
          lessThan(tester.getTopLeft(mixed).dy),
        );
        expect(
          tester.getTopLeft(before).dy,
          lessThan(tester.getTopLeft(image).dy),
        );
        expect(
          tester.getTopLeft(image).dy,
          lessThan(tester.getTopLeft(after).dy),
        );
        final imageOffset = transcriptScroll(tester).offset;
        await tester.tap(image);
        await tester.pumpAndSettle();
        expect(find.byType(MediaViewer), findsOneWidget);
        expect(find.byType(PersonProfilePanel), findsNothing);
        await tester.tap(find.byKey(MediaViewer.closeKey));
        await tester.pumpAndSettle();
        expect(find.byType(MediaViewer), findsNothing);
        expect(
          transcriptScroll(tester).offset,
          moreOrLessEquals(imageOffset, epsilon: 0.5),
        );

        if (opening == 0) {
          File(fixture['ready'] as String).createSync();
          final sent = File(fixture['sent'] as String);
          await waitFor(
            tester,
            sent.existsSync,
            'MCP send while the group is open',
          );
          sameNameIds = (jsonDecode(sent.readAsStringSync()) as List)
              .cast<String>();
          await waitFor(tester, () {
            final scroll = transcriptScroll(tester);
            scroll.jumpTo(scroll.position.maxScrollExtent);
            return mentionBubble(sameNameIds.last).evaluate().isNotEmpty;
          }, 'live MCP messages arrive in the transcript');
        }
        for (final (index, id) in sameNameIds.indexed) {
          await clickSameNameMentions(
            tester,
            id,
            orders[index],
            captureBoundary: opening == 0 && index == 0 ? camera : null,
            verifyGestures: opening == 0 && index == 0,
          );
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });

    testWidgets('DEA-528 real manual group mention', (tester) async {
      final token = fixture['sender_token'] as String;
      final conversation = ConversationRef.group(fixture['group'] as String);
      final auth = AuthSession()
        ..establish(
          token: token,
          user: AuthUser(
            account: fixture['sender'] as String,
            username: 'Sender',
          ),
        );
      final chat = ChatService(
        api: ChatApiClient(baseUri: origin),
        session: auth,
        ledger: ChatLedger.inMemory(),
        cacheRoot: directory,
        webSocketHints: false,
      );
      addTearDown(chat.dispose);
      tester.view.physicalSize = const Size(900, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final shared = chat.sharedConversations;
      final group = (await shared.listSharedConversations()).items
          .whereType<GroupConversationItem>()
          .singleWhere((item) => item.conversation == conversation);
      final profile = mentionProfiles(auth);
      List<ChatMessage> displayed = [];
      Future<void> openChat() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: ChatPage(
              group: group,
              chat: chat,
              shared: shared,
              groups: chat.groups,
              profile: profile,
              onMessagesChanged: (messages) => displayed = messages,
            ),
          ),
        );
        await waitFor(
          tester,
          () => transcript().evaluate().isNotEmpty,
          'group chat',
        );
      }

      await openChat();
      final known = displayed.map((message) => message.id).toSet();
      final sent = <String>[];
      final input = find.byKey(ChatComposer.inputKey);
      final editable = tester.state<EditableTextState>(
        find.descendant(of: input, matching: find.byType(EditableText)),
      );

      Future<void> append(String suffix) async {
        final text = editable.textEditingValue.text + suffix;
        editable.userUpdateTextEditingValue(
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          ),
          SelectionChangedCause.keyboard,
        );
        await tester.pumpAndSettle();
      }

      Future<void> pick(String account) async {
        final row = find.byKey(MentionMemberPickerOverlay.rowKey(account));
        await waitFor(
          tester,
          () => row.hitTestable().evaluate().length == 1,
          'mention picker row',
        );
        await tester.tap(row);
        await tester.pumpAndSettle();
      }

      for (final (index, order) in orders.indexed) {
        await tester.tap(input);
        await append(index == 0 ? '  @小林' : '  🙂 @小林');
        await pick(order.first);
        await append('/ @小林');
        await pick(order.last);
        await append('/ @小林');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        if (index == 0) {
          // The first send commits an active IME edit before both selected names.
          final draft = editable.textEditingValue;
          const prefix = '  🙂 ';
          final composing = TextRange(start: 2, end: prefix.length);
          editable.userUpdateTextEditingValue(
            TextEditingValue(
              text: prefix + draft.text.substring(2),
              selection: TextSelection.collapsed(offset: prefix.length),
              composing: composing,
            ),
            SelectionChangedCause.keyboard,
          );
          await tester.pumpAndSettle();
          expect(editable.textEditingValue.composing, composing);
        }
        await tester.tap(find.byKey(ChatComposer.sendKey));
        await waitFor(
          tester,
          () => displayed.any((message) => !known.contains(message.id)),
          'manual send committed in the transcript',
        );
        final id = displayed
            .singleWhere((message) => !known.contains(message.id))
            .id;
        known.add(id);
        sent.add(id);
        await clickSameNameMentions(
          tester,
          id,
          order,
          verifyGestures: index == 0,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await openChat();
      for (final (index, id) in sent.indexed) {
        await clickSameNameMentions(tester, id, orders[index]);
      }
      expect(tester.takeException(), isNull);
    });
  }

  // The opt-in server must use a fresh database. This case seeds synthetic accounts.
  const replyTestApi = String.fromEnvironment('BB_REPLY_TEST_API');
  testWidgets('DEA-519 real FastAPI: mixed alert, quotes and reply', (
    WidgetTester tester,
  ) async {
    final Uri base = Uri.parse(replyTestApi);
    expect(base.scheme, 'http');
    expect(base.host, '127.0.0.1');
    final HttpClient http = HttpClient();
    addTearDown(() => http.close(force: true));
    Future<Map<String, dynamic>> post(
      String path,
      Map<String, dynamic> body, {
      String? token,
      int code = 200,
    }) async {
      final HttpClientRequest request = await http.postUrl(base.resolve(path));
      request.headers.contentType = ContentType.json;
      if (token != null) request.headers.set('Authorization', 'Bearer $token');
      request.write(jsonEncode(body));
      final HttpClientResponse response = await request.close();
      final value = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      expect(
        response.statusCode,
        code,
        reason: '$path ${value['error']?['code']}',
      );
      return value;
    }

    Future<({String account, String token})> register(String name) async {
      final user = await post('/auth/register', {
        'username': name,
        'password': 'Abc123',
      }, code: 201);
      final String account = user['account'] as String;
      final login = await post('/auth/login', {
        'account': account,
        'password': 'Abc123',
      });
      return (account: account, token: login['token'] as String);
    }

    final alice = await register('Reply Alice');
    final bob = await register('Reply Bob');
    final created = await post('/chat/groups/create', {
      'name': 'Reply integration',
      'operation_id': 'reply-group',
      'invitees': [bob.account],
    }, token: alice.token);
    final conversation = created['conversation'] as Map<String, dynamic>;
    final String groupId = conversation['id'] as String;
    final notices = await post('/chat/notices/list', {
      'filter': 'pending',
    }, token: bob.token);
    final invitation =
        (notices['items'] as List).single as Map<String, dynamic>;
    await post('/chat/notices/execute_action', {
      'notification_id': invitation['id'],
      'action_id': 'accept',
    }, token: bob.token);
    final ChatApiClient api = ChatApiClient(baseUri: base);
    final history = await api.conversationHistory(
      token: bob.token,
      conversation: ConversationRef.group(groupId),
    );
    final ChatMessage systemOriginal = history.items.firstWhere(
      (message) => message.isSystem,
    );
    Future<Map<String, dynamic>> send(
      String text,
      String token, [
      Map<String, dynamic> extras = const {},
    ]) => post('/messages', {
      'conversation': conversation,
      'client_nonce': text,
      'content': [
        {'type': 'text', 'text': text},
      ],
      ...extras,
    }, token: token);
    final original = await send('old-authored-anchor', alice.token);
    final olderReply = await send('older-sibling-reply', bob.token, {
      'reply_to_message_id': original['id'],
    });
    for (int i = 0; i < 35; i += 1) {
      await send('between-anchor-and-reply-$i', bob.token);
    }
    final mixed = await send('mixed-inbound-reply', bob.token, {
      'reply_to_message_id': original['id'],
      'mentioned_accounts': [alice.account],
    });
    for (int i = 0; i < 105; i += 1) {
      await send('plain-entry-$i', bob.token);
    }
    final ChatMessage systemReply = ChatMessage.fromJson(
      await send('reply-to-group-event', bob.token, {
        'reply_to_message_id': systemOriginal.id,
      }),
    );
    expect(systemReply.replyTo?.messageId, systemOriginal.id);
    expect(systemReply.replyTo?.preview, systemOriginal.systemText);
    final context = await api.messageContext(
      token: alice.token,
      messageId: systemOriginal.id,
    );
    expect(
      context?.items.any((row) => row.id == systemOriginal.id && row.isSystem),
      isTrue,
    );
    Future<List<dynamic>> unread() async =>
        (await post('/chat/alerts/list', {
              'conversation_id': groupId,
            }, token: alice.token))['items']
            as List<dynamic>;

    final AuthSession auth = AuthSession()
      ..establish(
        token: alice.token,
        user: AuthUser(account: alice.account, username: 'Reply Alice'),
      );
    final ChatService chat = ChatService(
      api: api,
      session: auth,
      ledger: ChatLedger.atPath('${directory.path}/reply-ledger.json'),
      cacheRoot: Directory('${directory.path}/reply-cache'),
      webSocketHints: false,
    );
    final shared = chat.sharedConversations;
    final MentionRecipientController alerts = MentionRecipientController(
      shared: shared,
    );
    addTearDown(chat.dispose);
    addTearDown(alerts.dispose);
    final group = (await shared.listSharedConversations()).items
        .whereType<GroupConversationItem>()
        .single;
    await alerts.refreshSummary();
    tester.view.physicalSize = const Size(1000, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> openGroup() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: ChatPage(
            group: group,
            chat: chat,
            shared: shared,
            groups: chat.groups,
            profile: FakeProfileGateway(),
            alerts: alerts,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await openGroup();
    expect((await unread()).map((row) => row['message_id']), [
      mixed['id'],
      olderReply['id'],
    ]);
    final Finder originalBubble = find.byWidgetPredicate(
      (widget) =>
          widget is MessageBubble && widget.message.id == original['id'],
    );
    expect(originalBubble, findsNothing);
    expect(find.text('跳到回复 + @'), findsOneWidget);
    await tester.tap(find.byKey(ChatPage.alertJumpKey));
    await tester.pumpAndSettle();
    Finder selectableBody(String text) =>
        find.ancestor(of: find.text(text), matching: find.byType(BubbleText));
    final Finder received = selectableBody('mixed-inbound-reply');
    expect(received.hitTestable(), findsOneWidget);
    expect((await unread()).single['message_id'], olderReply['id']);
    expect(find.text('跳到回复'), findsOneWidget);
    await tester.tapAt(
      tester.getCenter(received),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(MessageBubble.replyActionKey));
    await tester.pumpAndSettle();
    expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
    await tester.enterText(find.byKey(ChatComposer.inputKey), 'linux-ui-reply');
    expect(originalBubble, findsNothing);
    final Finder quote = find.byKey(
      MessageBubble.quoteKeyFor(ChatMessage.fromJson(mixed).identity),
    );
    await tester.tap(quote);
    await tester.pumpAndSettle();
    expect(
      find
          .descendant(
            of: originalBubble,
            matching: selectableBody('old-authored-anchor'),
          )
          .hitTestable(),
      findsOneWidget,
    );
    expect((await unread()).single['message_id'], olderReply['id']);
    expect(find.byKey(ChatComposer.replyBarKey), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(ChatComposer.inputKey))
          .controller!
          .text,
      'linux-ui-reply',
    );
    await tester.tap(find.byKey(ChatComposer.sendKey));
    // A quiet Flutter frame can precede the remote commit and its local ledger write.
    final Stopwatch waitForCommit = Stopwatch()..start();
    List<dynamic> replies = [];
    do {
      await tester.pump(const Duration(milliseconds: 100));
      final direct = await post('/chat/replies/direct', {
        'original_message_id': mixed['id'],
      }, token: bob.token);
      replies = direct['items'] as List;
    } while (replies.isEmpty &&
        waitForCommit.elapsed < const Duration(seconds: 6));
    expect(replies, hasLength(1));
    expect(replies.single['content'].single['text'], 'linux-ui-reply');
    await tester.pumpWidget(const SizedBox.shrink());

    // Reopen so the system message starts outside the loaded history again.
    await openGroup();
    final Finder systemRow = find.byKey(
      ValueKey<String>('chat-system-${systemOriginal.identity}'),
    );
    expect(systemRow, findsNothing);
    final Finder systemQuote = find.byKey(
      MessageBubble.quoteKeyFor(systemReply.identity),
    );
    expect(systemQuote.hitTestable(), findsOneWidget);
    await tester.tap(systemQuote);
    await tester.pumpAndSettle();
    expect(find.textContaining('原消息定位失败'), findsNothing);
    expect(
      find
          .descendant(
            of: systemRow,
            matching: find.text(systemOriginal.systemText!),
          )
          .hitTestable(),
      findsOneWidget,
    );
    expect(tester.widget<ChatSystemEntry>(systemRow).highlighted, isTrue);
    expect((await unread()).single['message_id'], olderReply['id']);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: replyTestApi.isEmpty);

  testWidgets(
    'real ffmpeg: pasted video gets a real cover and mixes with text',
    (WidgetTester tester) async {
      final Directory root = await Directory.systemTemp.createTemp(
        'bb-integration-video-',
      );
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });
      final String videoPath = '${root.path}/clip.mp4';
      final ProcessResult generated = await Process.run('ffmpeg', <String>[
        '-y',
        '-f',
        'lavfi',
        '-i',
        'color=c=teal:s=64x64:d=1',
        '-pix_fmt',
        'yuv420p',
        '-movflags',
        '+faststart',
        videoPath,
      ]);
      expect(generated.exitCode, 0, reason: '${generated.stderr}');
      final Uint8List videoBytes = await File(videoPath).readAsBytes();
      final FakeChatService chat = FakeChatService(
        self: const AuthUser(account: '10000001', username: 'alice'),
        users: const <ChatUser>[],
      );
      final _IntegrationClipboard clipboard = _IntegrationClipboard(
        PickedMedia(
          bytes: videoBytes,
          filename: 'clip.mp4',
          mimeType: 'video/mp4',
          path: videoPath,
        ),
      );

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatComposer(
              chat: chat,
              peerAccount: '10000002',
              clipboard: clipboard,
              onSent: (List<ChatMessage> _, Map<String, Uint8List> _) {},
            ),
          ),
        ),
      );
      await tester.enterText(find.byKey(ChatComposer.inputKey), '真实视频混排');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(seconds: 1));
      });
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ChatComposer.sendKey));
      await tester.pumpAndSettle();

      expect(chat.lastSentBody, hasLength(1));
      expect(chat.lastSentAttachments, hasLength(1));
      expect(chat.lastSentAttachments.single.cover, isNotNull);
      expect(chat.lastSentAttachments.single.cover!.mimeType, 'image/png');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('real FVP Linux: click plays frames, Range and releases', (
    WidgetTester tester,
  ) async {
    final FakeChatBackend backend = await FakeChatBackend.start(
      users: <String, String>{'10000001': 'alice', '10000002': 'bob'},
    );
    final Directory root = await Directory.systemTemp.createTemp(
      'bb-integration-live-video-',
    );
    addTearDown(backend.close);
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });
    final String videoPath = '${root.path}/clip.mp4';
    final ProcessResult generated = await Process.run('ffmpeg', <String>[
      '-y',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x240:rate=30:duration=4',
      '-pix_fmt',
      'yuv420p',
      '-movflags',
      '+faststart',
      videoPath,
    ]);
    expect(generated.exitCode, 0, reason: '${generated.stderr}');
    final Uint8List videoBytes = await File(videoPath).readAsBytes();
    final String coverId = await backend.addImage(
      owner: '10000002',
      peer: '10000001',
      bytes: base64Decode(_chatPng),
    );
    final String videoId = await backend.addMedia(
      owner: '10000002',
      peer: '10000001',
      bytes: videoBytes,
      mime: 'video/mp4',
      kind: 'video',
      filename: 'clip.mp4',
      coverId: coverId,
    );
    final AuthSession session = AuthSession()
      ..establish(
        token: backend.tokenFor('10000001'),
        user: const AuthUser(account: '10000001', username: 'alice'),
      );
    final ChatService chat = ChatService(
      api: ChatApiClient(baseUri: backend.baseUri),
      session: session,
      ledger: ChatLedger.inMemory(),
      cacheRoot: Directory('${root.path}/cache'),
      webSocketHints: false,
    );
    addTearDown(chat.dispose);
    final ChatMessage message = ChatMessage(
      id: 'live-video',
      position: 1,
      senderAccount: '10000002',
      targetAccount: '10000001',
      createdAt: DateTime.now().toUtc(),
      kind: ChatMessageKind.attachment,
      attachment: Attachment(
        mediaId: videoId,
        kind: AttachmentKind.video,
        filename: 'clip.mp4',
        mimeType: 'video/mp4',
        byteSize: videoBytes.length,
        coverMediaId: coverId,
      ),
    );
    final ChatMediaItem item = ChatMediaItem(
      message: message,
      kind: ChatMediaKind.video,
      mediaId: videoId,
      senderLabel: 'bob',
      coverMediaId: coverId,
      byteSize: videoBytes.length,
      filename: 'clip.mp4',
      mimeType: 'video/mp4',
    );
    final ChatMessage imageMessage = ChatMessage(
      id: 'live-image',
      position: 2,
      senderAccount: '10000002',
      targetAccount: '10000001',
      createdAt: DateTime.now().toUtc(),
      kind: ChatMessageKind.body,
      parts: <MessagePart>[ImagePart(coverId)],
    );
    final ChatMediaItem imageItem = ChatMediaItem(
      message: imageMessage,
      kind: ChatMediaKind.image,
      mediaId: coverId,
      senderLabel: 'bob',
      partIndex: 0,
    );
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (BuildContext context) => MediaViewer(
                    items: <ChatMediaItem>[item, imageItem],
                    initialIndex: 0,
                    chat: chat,
                    saveService: MediaSaveService(chat: chat),
                  ),
                ),
              ),
              child: const Text('打开视频'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开视频'));
    await tester.pumpAndSettle();
    expect(
      backend.mediaRequests.where(
        (({String mediaId, String? range}) request) =>
            request.mediaId == videoId,
      ),
      isEmpty,
      reason: 'opening the viewer must not request the video original',
    );

    await tester.tap(
      find.byKey(ValueKey<String>('media-viewer-play-$videoId')),
    );
    await tester.pump();
    for (int attempt = 0; attempt < 80; attempt += 1) {
      if (find.byType(VideoPlayer).evaluate().isNotEmpty) {
        break;
      }
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();
    }
    expect(
      find.byType(VideoPlayer),
      findsOneWidget,
      reason: 'FVP/video_player must render a real video surface on Linux',
    );
    expect(find.text('视频播放失败'), findsNothing);

    String? positionText;
    for (int attempt = 0; attempt < 40; attempt += 1) {
      final Finder position = find.descendant(
        of: find.byKey(const Key('media-viewer-video-position')),
        matching: find.byType(Text),
      );
      if (position.evaluate().isNotEmpty) {
        positionText = tester.widget<Text>(position).data;
        if (positionText != '播放中 00:00') {
          break;
        }
      }
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();
    }
    expect(positionText, isNotNull);
    expect(
      positionText,
      isNot('播放中 00:00'),
      reason: 'playback position must advance from a real decoded stream',
    );

    final List<({String mediaId, String? range})> videoRequests = backend
        .mediaRequests
        .where(
          (({String mediaId, String? range}) request) =>
              request.mediaId == videoId,
        )
        .toList();
    expect(videoRequests, isNotEmpty);
    expect(
      videoRequests.any(
        (({String mediaId, String? range}) request) =>
            request.range != null && request.range != 'bytes=0-0',
      ),
      isTrue,
      reason: 'playback must use a real media Range, not just the 1-byte probe',
    );
    expect(
      find.byKey(const Key('media-viewer-video-buffered')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(MediaViewer.closeKey));
    await tester.pumpAndSettle();
    expect(find.byType(MediaViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _IntegrationClipboard implements ClipboardMediaReader {
  _IntegrationClipboard(this.media);

  final PickedMedia media;

  @override
  Future<ClipboardPaste> read() async {
    return ClipboardPaste(files: <PickedMedia>[media]);
  }
}

const String _chatPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGP8z8Dwn4GBgYGJAQoAHxcCAk+Uzr4AAAAASUVORK5CYII=';
