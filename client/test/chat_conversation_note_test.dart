import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/mention_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/chat_ledger.dart';
import 'package:bb_client/services/conversation_access.dart';
import 'package:bb_client/services/group_service.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/services/presence_directory.dart';
import 'package:bb_client/ui/chat/chat_format.dart';
import 'package:bb_client/ui/chat/chat_page.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_gateway.dart';
import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';

/// DEA-494 through the real shared list widget: the current conversation is the
/// only row wrapped in the light-teal note (with its short left tail); the
/// avatar dot, unread number and selection stay independent; and the same
/// widget renders as the wide shell's left column without a second variant.
const AuthUser _self = AuthUser(account: '10000001', username: 'alice');
final DateTime _now = DateTime.now().toUtc();

const String _bob = '10000002';
const String _carol = '10000003';
const String _dave = '10000004';

ChatUser _user(
  String account,
  String username,
  Presence presence, {
  UserPreview? lastMessage,
  DateTime? lastContactAt,
}) {
  return ChatUser(
    account: account,
    username: username,
    avatarUrl: '/avatars/$account.png',
    avatarVersion: 'v1',
    presence: presence,
    lastMessage: lastMessage,
    lastContactAt: lastContactAt,
  );
}

ChatUser _bobUser() => _user(
  _bob,
  'bob',
  Presence.online,
  lastContactAt: _now.subtract(const Duration(minutes: 2)),
  lastMessage: const UserPreview(
    id: 'm-bob',
    senderAccount: _bob,
    senderUsername: 'bob',
    previewBody: '晚上见',
  ),
);

ChatUser _carolUser() => _user(
  _carol,
  'carol',
  Presence.offline,
  lastContactAt: _now.subtract(const Duration(minutes: 5)),
  lastMessage: const UserPreview(
    id: 'm-carol',
    senderAccount: _carol,
    senderUsername: 'carol',
    previewBody: '早点回',
  ),
);

ChatUser _daveUser() => _user(_dave, 'dave', Presence.online);

ChatMessage _message({
  required String id,
  required int position,
  required String sender,
  required String target,
}) {
  return ChatMessage(
    id: id,
    position: position,
    senderAccount: sender,
    targetAccount: target,
    createdAt: _now.subtract(Duration(minutes: 100 - position)),
    kind: ChatMessageKind.body,
    parts: const <MessagePart>[TextPart('hi')],
  );
}

const _groupId = 'group:11111111111141118111111111111111';
const _longGroupName = '夜间研究小组 👩‍🔬 Release coordination across time zones';

class _GroupDirectory extends SharedConversationService {
  _GroupDirectory(FakeChatService chat)
    : super(
        api: chat.api,
        session: chat.session,
        access: ConversationAccessController(),
      );

  @override
  Future<SharedConversationPage> listSharedConversations({
    String afterId = '',
    int limit = 50,
    AuthIdentity? captured,
  }) async => SharedConversationPage(
    nextCursor: null,
    items: [
      GroupConversationItem(
        conversation: ConversationRef.group(_groupId),
        groupNumber: '20000001',
        displayName: _longGroupName,
        lastMessage: null,
        lastActivityAt: _now,
        latestPosition: 105,
        historyThrough: 0,
        membershipRevision: 1,
        avatarUrl: '',
        avatarVersion: '',
      ),
    ],
  );

  @override
  Future<Map<String, int>> incomingUnreadByGroup({
    required Iterable<GroupConversationItem> groups,
    required ChatLedger ledger,
    AuthIdentity? captured,
  }) async => {_groupId: 105};

  @override
  Future<List<ClientAlertSummary>> listAllAlertSummaries({
    AuthIdentity? captured,
  }) async => [];
}

class _RowBuilds extends PresenceDirectory {
  _RowBuilds({required super.chat});

  final accounts = <String>{};

  @override
  Presence? valueFor(String account) {
    accounts.add(account);
    return super.valueFor(account);
  }
}

void main() {
  late FakeChatService chat;
  late FakeProfileGateway profile;

  setUp(() {
    chat = FakeChatService(
      self: _self,
      users: <ChatUser>[_bobUser(), _carolUser(), _daveUser()],
      conversations: <String, List<ChatMessage>>{
        _bob: <ChatMessage>[
          _message(id: 'b1', position: 1, sender: _bob, target: _self.account),
          _message(id: 'b2', position: 2, sender: _bob, target: _self.account),
        ],
        _carol: <ChatMessage>[
          _message(
            id: 'c1',
            position: 1,
            sender: _carol,
            target: _self.account,
          ),
        ],
      },
    );
    profile = FakeProfileGateway();
  });

  Widget listOnly({
    String? selected,
    required double width,
    double textScale = 1,
    PresenceDirectory? presence,
  }) {
    return MaterialApp(
      theme: buildAppTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        backgroundColor: AppColors.paper,
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            height: 844,
            child: UsersListView(
              chat: chat,
              profile: profile,
              selectedAccount: selected,
              presence: presence,
              onOpenChat: (ChatUser user) async {},
            ),
          ),
        ),
      ),
    );
  }

  Future<void> pumpList(
    WidgetTester tester, {
    String? selected,
    double width = 390,
    double textScale = 1,
    PresenceDirectory? presence,
  }) async {
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      listOnly(
        selected: selected,
        width: width,
        textScale: textScale,
        presence: presence,
      ),
    );
    await tester.pumpAndSettle();
  }

  String? unreadText(WidgetTester tester, String account) {
    final Finder finder = find.byKey(UsersListView.unreadKey(account));
    if (finder.evaluate().isEmpty) {
      return null;
    }
    return tester.widget<Text>(finder).data;
  }

  testWidgets(
    'a 188 dp hinge pane keeps the group identity and unread count at 200%',
    (WidgetTester tester) async {
      final groups = _GroupDirectory(chat);
      addTearDown(groups.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 188,
                child: UsersListView(
                  chat: chat,
                  profile: profile,
                  shared: groups,
                  onOpenChat: (_) async {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final Finder row = find.byKey(UsersListView.groupRowKey(_groupId));
      final Finder count = find.byKey(UsersListView.unreadKey(_groupId));
      expect(find.text(_longGroupName), findsOneWidget);
      expect(find.text('群聊'), findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text(formatContactTime(_now))),
        findsOneWidget,
      );
      expect(tester.widget<Text>(count).data, '99+');
      expect(
        tester.getRect(count).right,
        lessThanOrEqualTo(tester.getRect(row).right),
      );
      final Text countText = tester.widget<Text>(count);
      final textPainter = TextPainter(
        text: TextSpan(text: countText.data, style: countText.style),
        textDirection: TextDirection.ltr,
        textScaler: const TextScaler.linear(2),
      )..layout();
      addTearDown(textPainter.dispose);
      expect(
        tester.getSize(count).width,
        greaterThanOrEqualTo(textPainter.width),
      );
    },
  );

  for (final (count, name) in [
    (1, 'a conversation promoted above the viewport keeps the visible row'),
    (
      19,
      'a batch of conversations promoted above the viewport keeps the visible row',
    ),
    (60, 'a distant batch with different row heights preserves an active drag'),
  ]) {
    testWidgets(name, (WidgetTester tester) async {
      final bool dragging = count == 60;
      final int end = dragging ? 122 : 40;
      chat.users
        ..clear()
        ..addAll([
          for (var index = 2; index < end; index++)
            _user(
              '${10000000 + index}',
              '测试联系人 $index 🌿',
              Presence.online,
              lastContactAt: _now.subtract(
                Duration(
                  days: dragging ? (index ~/ 4) * 120 : 0,
                  minutes: index,
                ),
              ),
            ),
        ]);
      await pumpList(
        tester,
        width: dragging ? 188 : 390,
        textScale: dragging ? 2 : 1,
      );
      final Finder list = find.byKey(UsersListView.listKey);
      final ScrollPosition scroll = tester
          .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)),
          )
          .position;
      scroll.jumpTo(560);
      await tester.pumpAndSettle();

      final TestGesture? gesture;
      if (dragging) {
        gesture = await tester.startGesture(tester.getCenter(list));
        await gesture.moveBy(const Offset(0, -45));
        await tester.pump();
        expect(scroll.isScrollingNotifier.value, isTrue);
      } else {
        gesture = null;
      }
      final double viewportTop = tester.getTopLeft(list).dy;
      final Key anchor =
          [
            for (var index = 2; index < end; index++)
              UsersListView.rowKey('${10000000 + index}'),
          ].firstWhere((key) {
            final Finder row = find.byKey(key);
            return row.evaluate().isNotEmpty &&
                tester.getRect(row).bottom > viewportTop;
          });
      final Finder anchorRow = find.byKey(anchor);
      final double offset = tester.getTopLeft(anchorRow).dy - viewportTop;
      final Element rowElement = tester.element(anchorRow);

      final List<ChatUser> original = List.of(chat.users);
      final int start = dragging ? 50 : 18;
      final List<int> promoted = count == 1
          ? [30]
          : [for (var index = start; index < start + count; index++) index];
      for (final int index in promoted) {
        final ChatUser user = chat.users[index];
        chat.users[index] = _user(
          user.account,
          user.username,
          user.presence,
          lastContactAt: _now.add(Duration(seconds: index)),
        );
      }
      await tester.pump(const Duration(seconds: 31));
      await tester.pump();

      expect(anchorRow, findsOneWidget);
      expect(tester.element(anchorRow), same(rowElement));
      expect(
        tester.getTopLeft(anchorRow).dy - viewportTop,
        closeTo(offset, 0.5),
      );

      if (gesture != null) {
        expect(scroll.isScrollingNotifier.value, isTrue);
        await gesture.cancel();
        await tester.pumpAndSettle();
      }
      final Finder newest = find.byKey(
        UsersListView.rowKey(chat.users[promoted.last].account),
      );
      final double anchoredScroll = scroll.pixels;
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(newest, findsOneWidget);
      expect(
        tester.getTopLeft(newest).dy,
        closeTo(viewportTop + AppSpacing.xs, 0.5),
      );
      if (count > 1) {
        final Finder second = find.byKey(
          UsersListView.rowKey(
            chat.users[promoted[promoted.length - 2]].account,
          ),
        );
        expect(
          tester.getTopLeft(second).dy,
          greaterThan(tester.getTopLeft(newest).dy),
        );

        scroll.jumpTo(anchoredScroll);
        await tester.pumpAndSettle();
        final Element anchoredElement = tester.element(anchorRow);
        chat.users
          ..clear()
          ..addAll(original);
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        expect(tester.element(anchorRow), same(anchoredElement));
        expect(
          tester.getTopLeft(anchorRow).dy - viewportTop,
          closeTo(offset, 0.5),
        );
        scroll.jumpTo(0);
        await tester.pumpAndSettle();
        expect(
          tester
              .getTopLeft(
                find.byKey(UsersListView.rowKey(original.first.account)),
              )
              .dy,
          closeTo(viewportTop + AppSpacing.xs, 0.5),
        );
      }
    });
  }

  for (final bool removeFirst in [false, true]) {
    testWidgets(
      removeFirst
          ? 'a distant promotion anchors the next visible row if the first disappears'
          : 'a distant promotion reuses measured offscreen row heights',
      (WidgetTester tester) async {
        final rowBuilds = _RowBuilds(chat: chat);
        addTearDown(rowBuilds.dispose);
        final DateTime activityTime = DateTime.utc(2020, 6, 1, 12);
        chat.users
          ..clear()
          ..addAll([
            for (var index = 2; index < 340; index++)
              _user(
                '${10000000 + index}',
                '测试联系人 $index 🌿',
                Presence.online,
                lastContactAt: activityTime.subtract(Duration(minutes: index)),
              ),
          ]);
        await pumpList(tester, presence: rowBuilds);
        final Finder list = find.byKey(UsersListView.listKey);
        final ScrollPosition scroll = tester
            .state<ScrollableState>(
              find.descendant(of: list, matching: find.byType(Scrollable)),
            )
            .position;
        scroll.jumpTo(11900);
        await tester.pumpAndSettle();

        final Rect viewport = tester.getRect(list);
        final visible =
            [
                  for (final ChatUser user in chat.users)
                    find.byKey(UsersListView.rowKey(user.account)),
                ]
                .where(
                  (row) =>
                      row.evaluate().isNotEmpty &&
                      tester.getRect(row).overlaps(viewport),
                )
                .toList();
        final Finder anchor = visible[removeFirst ? 1 : 0];
        final Element anchorElement = tester.element(anchor);
        final double anchorY = tester.getTopLeft(anchor).dy;
        final sampled = {
          for (var index = 50; index < 120; index++) '${10000000 + index}',
        };
        expect(rowBuilds.accounts, containsAll(sampled));
        rowBuilds.accounts.clear();

        for (var index = 308; index < 327; index++) {
          final ChatUser user = chat.users[index];
          chat.users[index] = _user(
            user.account,
            user.username,
            user.presence,
            lastContactAt: activityTime.add(Duration(seconds: index)),
          );
        }
        // Presence and a single-line preview can change without changing height.
        final ChatUser unchangedHeight = chat.users[70];
        chat.users[70] = _user(
          unchangedHeight.account,
          unchangedHeight.username,
          Presence.offline,
          lastContactAt: unchangedHeight.lastContactAt,
          lastMessage: UserPreview(
            id: 'new-preview',
            senderAccount: unchangedHeight.account,
            senderUsername: unchangedHeight.username,
            previewBody: '一行摘要',
          ),
        );
        if (removeFirst) {
          final Key? removed = tester.widget(visible.first).key;
          chat.users.removeWhere(
            (user) => UsersListView.rowKey(user.account) == removed,
          );
        }
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();

        expect(anchor, findsOneWidget);
        expect(tester.element(anchor), same(anchorElement));
        expect(tester.getTopLeft(anchor).dy, closeTo(anchorY, 0.5));
        if (removeFirst) {
          expect(visible.first, findsNothing);
        } else {
          expect(rowBuilds.accounts.intersection(sampled), isEmpty);
        }
      },
    );
  }

  testWidgets('only the current conversation is wrapped in the note', (
    WidgetTester tester,
  ) async {
    await pumpList(tester, selected: _bob);

    expect(find.byKey(UsersListView.noteKey(_bob)), findsOneWidget);
    expect(find.byKey(UsersListView.noteKey(_carol)), findsNothing);
    expect(find.byKey(UsersListView.noteKey(_dave)), findsNothing);

    final Rect avatar = tester.getRect(
      find.byKey(UsersListView.avatarKey(_bob)),
    );
    final Rect note = tester.getRect(find.byKey(UsersListView.noteKey(_bob)));
    final Rect row = tester.getRect(find.byKey(UsersListView.rowKey(_bob)));
    // The avatar stays outside the note, and the note's left tail points back
    // across the gap instead of being painted under the avatar.
    expect(note.left, greaterThan(avatar.right));
    expect(note.right, lessThanOrEqualTo(row.right));
    expect(note.top, lessThan(row.center.dy));
    expect(note.bottom, greaterThan(row.center.dy));

    // A row with no selection keeps the paper background: no note at all.
    final Finder carolRow = find.byKey(UsersListView.rowKey(_carol));
    expect(
      find.descendant(of: carolRow, matching: find.byType(Ink)),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('online dot, unread number and the note are independent', (
    WidgetTester tester,
  ) async {
    await pumpList(tester, selected: _bob);

    // Selected, online and unread all together: three separate facts.
    expect(find.byKey(UsersListView.noteKey(_bob)), findsOneWidget);
    expect(find.byKey(UsersListView.presenceDotKey(_bob)), findsOneWidget);
    expect(unreadText(tester, _bob), '2');
    expect(find.byKey(UsersListView.presenceDotKey(_carol)), findsNothing);
    expect(unreadText(tester, _carol), '1');
    expect(find.byKey(UsersListView.presenceDotKey(_dave)), findsOneWidget);
    expect(unreadText(tester, _dave), isNull);

    // Move the selection to an offline peer: the note follows, the dot stays
    // absent and the unread count is unchanged.
    await tester.pumpWidget(listOnly(selected: _carol, width: 390));
    await tester.pumpAndSettle();
    expect(find.byKey(UsersListView.noteKey(_bob)), findsNothing);
    expect(find.byKey(UsersListView.noteKey(_carol)), findsOneWidget);
    expect(find.byKey(UsersListView.presenceDotKey(_carol)), findsNothing);
    expect(unreadText(tester, _carol), '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection is stored by account and survives a reorder', (
    WidgetTester tester,
  ) async {
    await pumpList(tester, selected: _bob);
    expect(
      tester.getTopLeft(find.byKey(UsersListView.rowKey(_bob))).dy,
      lessThan(tester.getTopLeft(find.byKey(UsersListView.rowKey(_carol))).dy),
    );

    // A newer message for carol puts her first; the selected conversation is
    // still bob, addressed by account rather than the old row number.
    chat.users[1] = _user(
      _carol,
      'carol',
      Presence.offline,
      lastContactAt: _now.subtract(const Duration(minutes: 1)),
      lastMessage: const UserPreview(
        id: 'm-carol-new',
        senderAccount: _carol,
        senderUsername: 'carol',
        previewBody: '刚发的消息',
      ),
    );
    chat.users[0] = _user(
      _bob,
      'bob',
      Presence.online,
      lastContactAt: _now.subtract(const Duration(minutes: 30)),
      lastMessage: const UserPreview(
        id: 'm-bob',
        senderAccount: _bob,
        senderUsername: 'bob',
        previewBody: '晚上见',
      ),
    );
    await tester.pump(const Duration(seconds: 31));
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.byKey(UsersListView.rowKey(_carol))).dy,
      lessThan(tester.getTopLeft(find.byKey(UsersListView.rowKey(_bob))).dy),
    );
    expect(
      find.descendant(
        of: find.byKey(UsersListView.rowKey(_bob)),
        matching: find.byKey(UsersListView.noteKey(_bob)),
      ),
      findsOneWidget,
    );
    expect(find.byKey(UsersListView.noteKey(_carol)), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the phone list keeps the note on the conversation just opened', (
    WidgetTester tester,
  ) async {
    final HeartbeatController heartbeat = HeartbeatController(
      auth: AuthService(
        api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
        session: AuthSession(),
      ),
    );
    addTearDown(heartbeat.dispose);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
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
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(UsersListView.noteKey(_bob)), findsNothing);
    await tester.tap(find.byKey(UsersListView.rowKey(_bob)));
    await tester.pumpAndSettle();
    expect(find.byType(ChatPage), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(UsersListView.noteKey(_bob)), findsOneWidget);
    expect(find.byKey(UsersListView.noteKey(_carol)), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the shared list renders as a narrow left column without overflow',
    (WidgetTester tester) async {
      chat.users[0] = _user(
        _bob,
        'bob-a-very-long-display-name-that-must-not-push-the-time',
        Presence.online,
        lastContactAt: _now.subtract(const Duration(minutes: 2)),
        lastMessage: const UserPreview(
          id: 'm-bob',
          senderAccount: _bob,
          senderUsername: 'bob',
          previewBody:
              '这是一条很长的最后消息预览，用来确认左栏在窄宽度下仍然保持单行省略，'
              '不会把时间或未读数字挤出可见区域。',
        ),
      );
      await pumpList(tester, selected: _bob, width: 380);

      final Finder note = find.byKey(UsersListView.noteKey(_bob));
      expect(note, findsOneWidget);
      expect(tester.getRect(note).right, lessThanOrEqualTo(380));
      expect(tester.takeException(), isNull);

      final Finder name = find.text(
        'bob-a-very-long-display-name-that-must-not-push-the-time',
      );
      expect(tester.widget<Text>(name).overflow, TextOverflow.ellipsis);

      // An even tighter pane still keeps the note, unread badge and dot inside.
      await tester.pumpWidget(listOnly(selected: _bob, width: 320));
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.noteKey(_bob)), findsOneWidget);
      expect(
        tester.getRect(find.byKey(UsersListView.noteKey(_bob))).right,
        lessThanOrEqualTo(320),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'filtering hides and restores the selected row without losing it',
    (WidgetTester tester) async {
      await pumpList(tester, selected: _carol);
      expect(find.byKey(UsersListView.noteKey(_carol)), findsOneWidget);

      await tester.tap(find.byKey(UsersListView.onlineOnlyKey));
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey(_carol)), findsNothing);
      expect(find.byKey(UsersListView.noteKey(_carol)), findsNothing);
      expect(unreadText(tester, _carol), isNull);

      await tester.tap(find.byKey(UsersListView.onlineOnlyKey));
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey(_carol)), findsOneWidget);
      expect(find.byKey(UsersListView.noteKey(_carol)), findsOneWidget);
      expect(unreadText(tester, _carol), '1');
      expect(tester.takeException(), isNull);
    },
  );
}
