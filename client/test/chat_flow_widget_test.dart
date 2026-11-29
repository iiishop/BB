import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/ui/chat/chat_composer.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/media_save.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/profile/profile_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_gateway.dart';
import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

const AuthUser _self = AuthUser(account: '10000001', username: 'alice');
const MethodChannel _storage = MethodChannel('bb/media_gallery');
final TargetPlatformVariant _android = TargetPlatformVariant.only(
  TargetPlatform.android,
);
final ChatUser _bob = ChatUser(
  account: '10000002',
  username: 'bob',
  avatarUrl: '/avatars/10000002.png',
  avatarVersion: 'v1',
  presence: Presence.online,
  lastContactAt: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
  lastMessage: UserPreview(
    id: 'm9',
    senderAccount: '10000002',
    senderUsername: 'bob',
    previewBody: '晚上见',
  ),
);
const ChatUser _carol = ChatUser(
  account: '10000003',
  username: 'carol',
  avatarUrl: '/avatars/10000003.png',
  avatarVersion: 'v1',
  presence: Presence.offline,
);

ChatMessage _message({
  required int position,
  required String sender,
  required String target,
  required DateTime at,
  String kind = 'body',
  List<MessagePart> parts = const <MessagePart>[],
  Attachment? attachment,
}) {
  return ChatMessage(
    id: 'm$position',
    position: position,
    senderAccount: sender,
    targetAccount: target,
    createdAt: at,
    kind: kind == 'body' ? ChatMessageKind.body : ChatMessageKind.attachment,
    parts: parts,
    attachment: attachment,
  );
}

void main() {
  late FakeChatService chat;
  late HeartbeatController heartbeat;
  late FakeProfileGateway profile;

  setUp(() {
    final DateTime now = DateTime.now().toUtc();
    final List<ChatMessage> conversation = <ChatMessage>[
      _message(
        position: 1,
        sender: _bob.account,
        target: _self.account,
        at: now.subtract(const Duration(minutes: 10)),
        parts: const <MessagePart>[
          TextPart('文字A'),
          ImagePart('img1'),
          TextPart('文字B'),
        ],
      ),
      _message(
        position: 2,
        sender: _self.account,
        target: _bob.account,
        at: now.subtract(const Duration(minutes: 8)),
        parts: const <MessagePart>[TextPart('收到')],
      ),
      _message(
        position: 3,
        sender: _bob.account,
        target: _self.account,
        at: now.subtract(const Duration(minutes: 5)),
        kind: 'attachment',
        attachment: const Attachment(
          mediaId: 'video1',
          kind: AttachmentKind.video,
          filename: '旅行.mp4',
          mimeType: 'video/mp4',
          byteSize: 2048,
          coverMediaId: 'cover1',
        ),
      ),
    ];
    chat = FakeChatService(
      self: _self,
      users: <ChatUser>[_bob, _carol],
      conversations: <String, List<ChatMessage>>{_bob.account: conversation},
    );
    profile = FakeProfileGateway();
    heartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: AuthSession(),
      ),
    );
    addTearDown(heartbeat.dispose);
  });

  Widget app() {
    return MaterialApp(
      theme: buildAppTheme(),
      home: HomeView(
        user: _self,
        profile: profile,
        auth: FakeAuthGateway(),
        heartbeat: heartbeat,
        chat: chat,
        onSignedOut: (LogoutResult? _) {},
        onSessionExpired: () {},
      ),
    );
  }

  Future<void> pumpAt(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
  }

  Future<void> pumpAndroidAttachment(
    WidgetTester tester,
    Attachment attachment,
    Future<Object?> Function(MethodCall) storage,
  ) async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_storage, storage);
    addTearDown(() => messenger.setMockMethodCallHandler(_storage, null));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    chat = FakeChatService(
      self: _self,
      users: <ChatUser>[_bob],
      conversations: <String, List<ChatMessage>>{
        _bob.account: <ChatMessage>[
          _message(
            position: 1,
            sender: _bob.account,
            target: _self.account,
            at: DateTime.utc(2026, 11, 29),
            kind: 'attachment',
            attachment: attachment,
          ),
        ],
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: ChatPage(
          peer: _bob,
          chat: chat,
          profile: profile,
          saveService: MediaSaveService(
            chat: chat,
            useAndroidAttachmentStorage: true,
            stageGalleryFile: (_, String filename) async => GalleryStagedFile(
              path: '/staging/$filename',
              cleanup: () async {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  const Attachment pdf = Attachment(
    mediaId: 'attachment',
    kind: AttachmentKind.document,
    filename: '合同.pdf',
    mimeType: 'application/pdf',
    byteSize: 1024,
  );
  for (final (Attachment attachment, String relativeDir)
      in <(Attachment, String)>[
        (pdf, 'Download'),
        (
          Attachment(
            mediaId: 'attachment',
            kind: AttachmentKind.document,
            filename: '说明.txt',
            mimeType: 'text/plain',
            byteSize: 1024,
          ),
          'Download',
        ),
        (
          Attachment(
            mediaId: 'attachment',
            kind: AttachmentKind.image,
            filename: '照片.png',
            mimeType: 'image/png',
            byteSize: 1024,
          ),
          'Pictures',
        ),
        (
          Attachment(
            mediaId: 'attachment',
            kind: AttachmentKind.video,
            filename: '旅行.mp4',
            mimeType: 'video/mp4',
            byteSize: 1024,
          ),
          'Movies',
        ),
      ]) {
    testWidgets('Android downloads and saves as ${attachment.filename}', (
      WidgetTester tester,
    ) async {
      final String location =
          '$relativeDir/BB/published-${attachment.filename}';
      const String contentUri = 'content://media/external/file/123';
      final List<MethodCall> calls = <MethodCall>[];
      await pumpAndroidAttachment(tester, attachment, (MethodCall call) async {
        calls.add(call);
        return switch (call.method) {
          'downloadAttachment' => <String, String>{
            'location': location,
            'uri': contentUri,
          },
          'openAttachment' => null,
          'saveAttachmentAs' => <String, String>{
            'location': 'chosen-${attachment.filename}',
          },
          _ => throw MissingPluginException(call.method),
        };
      });

      Future<void> tapAction(String label) async {
        if (attachment.kind == AttachmentKind.video) {
          await tester.longPress(find.text(attachment.filename));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tapAction('下载');
      expect(calls.map((MethodCall call) => call.method), <String>[
        'downloadAttachment',
      ]);
      expect(calls.first.arguments, <String, Object>{
        'path': '/staging/${attachment.filename}',
        'filename': attachment.filename,
        'mime_type': attachment.mimeType,
        'kind': attachment.kind.wire,
      });
      expect(find.text('已保存到 $location'), findsOneWidget);
      await tester.tap(find.text('打开').hitTestable());
      await tester.pumpAndSettle();
      expect(calls[1].method, 'openAttachment');
      expect(calls[1].arguments, <String, String>{
        'uri': contentUri,
        'mime_type': attachment.mimeType,
      });

      await tapAction('另存为');
      expect(calls[2].method, 'saveAttachmentAs');
      expect(calls[2].arguments, calls.first.arguments);
      expect(
        find.text('已保存到所选位置：chosen-${attachment.filename}'),
        findsOneWidget,
      );
      expect(chat.originalCalls, <String>[
        attachment.mediaId,
        attachment.mediaId,
      ]);
      expect(chat.savedPaths, isEmpty);
    }, variant: _android);
  }

  for (final (String code, String message) in <(String, String)>[
    ('permission_denied', '保存失败：没有目标位置的写入权限'),
    ('storage_full', '保存失败：目标存储空间不足'),
    ('path_not_writable', '保存失败：无法写入目标位置'),
    ('file_missing', '保存失败：下载文件已不存在'),
  ]) {
    testWidgets('Android save as reports $code', (WidgetTester tester) async {
      await pumpAndroidAttachment(tester, pdf, (MethodCall call) async {
        expect(call.method, 'saveAttachmentAs');
        throw PlatformException(code: code);
      });
      await tester.tap(find.text('另存为'));
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
    }, variant: _android);
  }

  testWidgets('Android save as can be cancelled and reopened', (
    WidgetTester tester,
  ) async {
    int calls = 0;
    await pumpAndroidAttachment(tester, pdf, (MethodCall call) async {
      expect(call.method, 'saveAttachmentAs');
      calls += 1;
      return calls == 1 ? null : <String, String>{'location': '合同.pdf'};
    });
    await tester.tap(find.text('另存为'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('另存为'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('已保存到所选位置：合同.pdf'), findsOneWidget);
  }, variant: _android);

  testWidgets('Android reports a missing PDF viewer after download', (
    WidgetTester tester,
  ) async {
    await pumpAndroidAttachment(tester, pdf, (MethodCall call) async {
      if (call.method == 'downloadAttachment') {
        return <String, String>{
          'location': 'Download/BB/合同.pdf',
          'uri': 'content://media/external/file/123',
        };
      }
      expect(call.method, 'openAttachment');
      throw PlatformException(code: 'no_viewer');
    });
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('已保存到 Download/BB/合同.pdf'), findsOneWidget);
    await tester.tap(find.text('打开').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('没有可打开此文件的应用'), findsOneWidget);
  }, variant: _android);

  testWidgets('home lists all registered users, not just contacts', (
    WidgetTester tester,
  ) async {
    await pumpAt(tester, const Size(390, 844));

    expect(find.byKey(UsersListView.rowKey(_bob.account)), findsOneWidget);
    expect(find.byKey(UsersListView.rowKey(_carol.account)), findsOneWidget);
    expect(find.byKey(UsersListView.rowKey(_self.account)), findsNothing);
    expect(find.text('bob'), findsOneWidget);
    expect(find.text('bob：晚上见'), findsOneWidget);
    expect(find.text('尚未联系'), findsOneWidget);
    expect(find.text('暂无消息'), findsOneWidget);
    // Presence is the dot on the avatar; the row no longer carries a text label.
    expect(
      find.byKey(UsersListView.presenceDotKey(_bob.account)),
      findsOneWidget,
    );
    expect(
      find.byKey(UsersListView.presenceDotKey(_carol.account)),
      findsNothing,
    );
    expect(find.byKey(HomeView.avatarEntryKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the narrow header avatar replaces BB on the account row, opens Profile, '
    'and conversation rows still open chat',
    (WidgetTester tester) async {
      await pumpAt(tester, const Size(390, 844));

      final Rect avatar = tester.getRect(find.byKey(HomeView.avatarEntryKey));
      final Rect title = tester.getRect(find.text('消息'));
      final Rect account = tester.getRect(find.text(_self.account));
      expect(
        avatar.top,
        lessThan(title.top),
        reason: 'the entry moved above the 消息 title',
      );
      expect(
        (avatar.center.dy - account.center.dy).abs(),
        lessThan(2),
        reason: 'the avatar shares the header row with the account',
      );
      expect(avatar.left, lessThan(account.left));
      expect(find.text('BB'), findsNothing, reason: 'the badge is replaced');
      expect(
        find.byKey(HomeView.avatarEntryKey),
        findsOneWidget,
        reason: 'the old bottom-left floating copy is gone',
      );

      // Click 1: the migrated entry still opens the same Profile panel.
      await tester.tap(find.byKey(HomeView.avatarEntryKey));
      await tester.pumpAndSettle();
      expect(find.byType(ProfilePanel), findsOneWidget);
      await tester.tap(find.byKey(ProfilePanel.closeButtonKey));
      await tester.pumpAndSettle();
      expect(find.byType(ProfilePanel), findsNothing);

      // Click 2: conversation rows still open chat.
      await tester.tap(find.byKey(UsersListView.rowKey(_bob.account)));
      await tester.pumpAndSettle();
      expect(find.byType(ChatPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the old floating profile area now belongs to primary navigation',
    (tester) async {
      await pumpAt(tester, const Size(390, 844));
      const oldEntryPoint = Offset(54, 790);
      expect(
        tester
            .getRect(find.byKey(HomeView.bottomNavKey))
            .contains(oldEntryPoint),
        isTrue,
      );
      await tester.tap(find.byKey(HomeView.navNotificationsKey));
      await tester.pumpAndSettle();
      await tester.tapAt(oldEntryPoint);
      await tester.pumpAndSettle();
      expect(find.text('消息'), findsOneWidget);
      expect(find.byType(ProfilePanel), findsNothing);
      expect(find.byType(ChatPage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('tapping a user opens ordered chat and the composer sends', (
    WidgetTester tester,
  ) async {
    await pumpAt(tester, const Size(390, 844));
    await tester.tap(find.byKey(UsersListView.rowKey(_bob.account)));
    await tester.pumpAndSettle();

    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.byKey(ChatPage.listKey), findsOneWidget);

    final List<String> texts = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .map((SelectableText text) => text.data ?? '')
        .toList();
    expect(texts, containsAllInOrder(<String>['文字A', '文字B']));
    expect(find.byType(Image), findsWidgets, reason: 'body image rendered');
    expect(find.text('旅行.mp4'), findsOneWidget);
    // The video is picture-first: the three actions moved from a permanent
    // row under the cover into the message's long-press / right-click menu.
    expect(find.text('另存为'), findsNothing);
    expect(find.text('下载'), findsNothing);
    expect(find.text('播放'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('chat-media-video1')),
      findsOneWidget,
      reason: 'the whole preview remains the opener',
    );
    expect(tester.takeException(), isNull);

    await tester.enterText(find.byKey(ChatComposer.inputKey), '这是新消息');
    await tester.tap(find.byKey(ChatComposer.sendKey));
    await tester.pumpAndSettle();

    expect(find.text('这是新消息'), findsOneWidget);
    expect(chat.sentTexts, contains('这是新消息'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('attachment long-press menu offers 另存为', (
    WidgetTester tester,
  ) async {
    await pumpAt(tester, const Size(390, 844));
    await tester.tap(find.byKey(UsersListView.rowKey(_bob.account)));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('旅行.mp4'));
    await tester.pumpAndSettle();
    expect(find.text('另存为'), findsWidgets);
    expect(find.text('下载'), findsWidgets);
    expect(find.text('播放'), findsWidgets);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide and compact layouts render without overflow', (
    WidgetTester tester,
  ) async {
    await pumpAt(tester, const Size(1280, 900));
    expect(find.byKey(UsersListView.listKey), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(UsersListView.rowKey(_bob.account)));
    await tester.pumpAndSettle();
    expect(find.byType(ChatPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
