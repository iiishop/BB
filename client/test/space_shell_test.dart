import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:bb_client/app.dart';
import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/models/profile_models.dart';
import 'package:bb_client/models/space_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/heartbeat_controller.dart';
import 'package:bb_client/ui/chat/chat_workspace.dart';
import 'package:bb_client/ui/chat/users_view.dart';
import 'package:bb_client/ui/home_navigation.dart';
import 'package:bb_client/ui/home_view.dart';
import 'package:bb_client/ui/space/profile/space_profile_page.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_layout.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:bb_client/ui/space/space_page.dart';
import 'package:bb_client/ui/space/space_visibility.dart';
import 'package:bb_client/ui/profile/profile_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth_gateway.dart';
import 'support/fake_chat_service.dart';
import 'support/fake_profile_gateway.dart';
import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';
import 'support/space_test_harness.dart';

const AuthUser _self = AuthUser(account: spaceSelfAccount, username: 'alice');

FakeSpaceGateway shellGateway() {
  final FakeSpaceGateway gateway = FakeSpaceGateway();
  final SpacePost post = spacePost(postId: 'post-1', text: '外壳里的说说');
  gateway.posts['post-1'] = post;
  gateway.postPages[''] = spacePagePost(<SpacePost>[post]);
  return gateway;
}

Future<void> pumpHome(
  WidgetTester tester, {
  required FakeSpaceGateway gateway,
  Size size = spacePhone,
  List<DisplayFeature> features = const <DisplayFeature>[],
  FakeViewPadding padding = const FakeViewPadding(),
  TextScaler? textScaler,
  bool remount = true,
  List<ChatUser> users = const <ChatUser>[],
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.padding = padding;
  tester.view.viewPadding = padding;
  addTearDown(tester.view.reset);
  final FakeChatService chat = FakeChatService(self: _self, users: users);
  final FakeProfileGateway profile = FakeProfileGateway(
    profile: const Profile(
      account: spaceSelfAccount,
      username: 'alice',
      signature: null,
      avatarUrl: '',
      avatarVersion: 'v1',
    ),
  );
  final HeartbeatController heartbeat = HeartbeatController(
    auth: AuthService(
      api: AuthApiClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      session: AuthSession(),
    ),
  );
  addTearDown(heartbeat.dispose);
  if (remount) {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          size: size,
          displayFeatures: features,
          textScaler: textScaler,
        ),
        child: child!,
      ),
      home: HomeView(
        user: _self,
        profile: profile,
        auth: FakeAuthGateway(),
        heartbeat: heartbeat,
        chat: chat,
        space: gateway,
        onSignedOut: (LogoutResult? result) {},
        onSessionExpired: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _verifyDetailRail(
  WidgetTester tester, {
  required Size size,
  List<DisplayFeature> features = const <DisplayFeature>[],
  double feedWidth = 720,
  double railWidth = HomeView.railWidth,
  required double articleLeft,
  required double articleWidth,
  required double discussionWidth,
}) async {
  await pumpHome(
    tester,
    gateway: shellGateway(),
    size: size,
    features: features,
  );
  final Finder rail = find.byType(HomeDesktopNavRail);
  final Finder feed = find.byKey(SpacePage.feedListKey);
  final Finder detail = find.byKey(SpaceDetailView.detailKey);
  final Finder open = find.byKey(const Key('space-post-body-post-1'));
  expect(tester.getSize(rail).width, railWidth);

  await tester.tap(find.byKey(HomeView.navSpaceKey));
  await tester.pumpAndSettle();
  expect(tester.getSize(rail).width, railWidth);
  final Rect sourceRect = tester.getRect(feed);
  expect(sourceRect.width, feedWidth);

  for (final bool systemBack in <bool>[false, true]) {
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(feed, findsNothing);
    expect(tester.getRect(rail).right, 72);
    expect(tester.getRect(detail).left, 72);
    final Finder discussionPane = find.byKey(SpaceDetailView.discussionPaneKey);
    expect(discussionPane, findsOneWidget);
    final Rect article = tester.getRect(
      find.byKey(SpaceDetailView.articleScrollKey),
    );
    final Rect discussion = tester.getRect(discussionPane);
    expect(article.left, articleLeft);
    expect(article.width, articleWidth);
    expect(article.right, discussion.left);
    expect(discussion.width, discussionWidth);
    expect(
      tester.getTopLeft(find.byKey(SpaceDetailView.composerKey)).dx,
      greaterThanOrEqualTo(discussion.left),
    );

    if (systemBack) {
      await tester.binding.handlePopRoute();
    } else {
      await tester.tap(find.byKey(SpaceDetailView.closeKey));
    }
    await tester.pumpAndSettle();
    expect(detail, findsNothing);
    expect(tester.getSize(rail).width, railWidth);
    expect(tester.getRect(feed), sourceRect);
  }

  await tester.tap(open);
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(HomeView.navChatKey));
  await tester.pumpAndSettle();
  expect(tester.getSize(rail).width, railWidth);
  await tester.tap(find.byKey(HomeView.navNotificationsKey));
  await tester.pumpAndSettle();
  expect(tester.getSize(rail).width, railWidth);
  await tester.tap(find.byKey(HomeView.navSpaceKey));
  await tester.pumpAndSettle();
  expect(tester.getSize(rail).width, railWidth);
  expect(tester.getRect(feed), sourceRect);
  expect(tester.takeException(), isNull);
}

void main() {
  setUp(SpaceLocalStore.resetForTest);

  testWidgets(
    'feed menu changes author visibility and guards inline deletion',
    (tester) async {
      final gateway = FakeSpaceGateway();
      final own = spacePost(postId: 'own', text: '我的说说', canDelete: true);
      final peer = spacePost(
        postId: 'peer',
        author: spaceAuthor(account: spacePeerAccount, username: '朋友'),
        text: '朋友的说说',
      );
      gateway.posts.addAll({'own': own, 'peer': peer});
      gateway.postPages[''] = spacePagePost([own, peer]);
      await pumpHome(tester, gateway: gateway);
      await tester.tap(find.byKey(HomeView.navSpaceKey));
      await tester.pumpAndSettle();

      final more = find.byKey(const Key('space-post-more-own'));
      final badge = find.descendant(
        of: find.byKey(const Key('space-post-own')),
        matching: find.byType(SpaceVisibilityBadge),
      );
      final repost = find.byKey(const Key('space-post-repost-own'));
      expect(tester.widget<SpaceVisibilityBadge>(badge).value, 'public');
      expect(repost, findsOneWidget);

      Future<void> open(Finder trigger) async {
        await tester.tap(trigger);
        await tester.pump();
        await tester.pump(AppMotion.popoverEnter);
      }

      Future<void> change(String label) async {
        await open(more);
        await tester.tap(find.text('切换可见范围'));
        await tester.pump();
        await tester.pump(AppMotion.local ~/ 2);
        expect(find.text('可见范围'), findsOneWidget);
        await tester.pump(AppMotion.local ~/ 2);
        await tester.tap(find.text(label));
        await tester.pump();
        await tester.pump(AppMotion.popoverExit);
      }

      await change('仅粉丝');
      expect(gateway.posts['own']!.visibility, 'followers');
      expect(tester.widget<SpaceVisibilityBadge>(badge).value, 'followers');
      expect(repost, findsNothing);
      await open(more);
      expect(find.text('转发'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);

      await change('公开');
      expect(gateway.posts['own']!.visibility, 'public');
      expect(tester.widget<SpaceVisibilityBadge>(badge).value, 'public');
      expect(repost, findsOneWidget);

      await open(find.byKey(const Key('space-post-more-peer')));
      expect(find.text('查看详情'), findsOneWidget);
      expect(find.text('切换可见范围'), findsNothing);
      expect(find.text('删除说说'), findsNothing);
      await tester.tap(find.text('查看详情'));
      await tester.pumpAndSettle();
      expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      await open(more);
      await tester.tap(find.text('删除说说'));
      await tester.pump();
      await tester.pump(AppMotion.local);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('删除后无法恢复'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(AppMotion.local);
      expect(find.text('确认删除').hitTestable(), findsNothing);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('确认删除'), findsNothing);
      expect(gateway.calls, isNot(contains('delete_post')));

      await tester.tap(find.text('删除说说'));
      await tester.pump();
      await tester.pump(AppMotion.local);
      await tester.tap(find.text('确认删除'));
      await tester.pump();
      await tester.pump(AppMotion.popoverExit);
      expect(
        gateway.calls.where((call) => call == 'delete_post'),
        hasLength(1),
      );
      expect(find.byKey(const Key('space-post-own')), findsNothing);
      expect(find.byKey(const Key('space-post-peer')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '390 dp at 2× keeps the menu title and current visibility readable',
    (tester) async {
      final gateway = FakeSpaceGateway();
      final post = spacePost(postId: 'own', canDelete: true);
      gateway.posts[post.postId] = post;
      gateway.postPages[''] = spacePagePost([post]);
      await pumpHome(
        tester,
        gateway: gateway,
        textScaler: TextScaler.linear(2),
      );
      await tester.tap(find.byKey(HomeView.navSpaceKey));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('space-post-more-own')));
      await tester.pump();
      await tester.pump(AppMotion.popoverEnter);
      final panel = find.byType(AnimatedSize).first;
      final title = find.text('切换可见范围');
      final current = find.descendant(of: panel, matching: find.text('公开'));
      expect(title.hitTestable(), findsOneWidget);
      expect(current.hitTestable(), findsOneWidget);
      final bounds = tester.getRect(panel);
      expect(bounds.contains(tester.getTopLeft(title)), isTrue);
      expect(tester.getBottomRight(current).dx, lessThan(bounds.right));
      expect(tester.takeException(), isNull);

      await tester.tap(title);
      await tester.pump();
      await tester.pump(AppMotion.local);
      final private = find.text('仅自己');
      await tester.ensureVisible(private);
      await tester.pump();
      expect(private.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('phone uses the bottom chat/space bar and keeps both states', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(tester, gateway: gateway);
    expect(find.byKey(HomeView.bottomNavKey), findsOneWidget);
    expect(find.byKey(HomeView.navChatKey), findsOneWidget);
    expect(find.byKey(HomeView.navSpaceKey), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);

    await tester.tap(find.text('BB空间'));
    await tester.pumpAndSettle();
    expect(find.byKey(SpacePage.pageKey), findsOneWidget);
    expect(find.text('外壳里的说说'), findsOneWidget);

    await tester.tap(find.text('聊天'));
    await tester.pumpAndSettle();
    expect(find.text('当前服务器的注册用户都在这里，点一行开始聊天。'), findsNothing);
    expect(find.byKey(HomeView.groupMenuKey), findsOneWidget);

    await tester.tap(find.text('BB空间'));
    await tester.pumpAndSettle();
    expect(find.text('外壳里的说说'), findsOneWidget);
  });

  for (final (name, size, padding, cutout, foldX) in const [
    (
      'portrait top',
      spacePhone,
      FakeViewPadding(top: 30),
      Rect.fromLTWH(144, 4, 48, 20),
      null,
    ),
    (
      'portrait translated top',
      Size(412, 915),
      FakeViewPadding(top: 30),
      Rect.fromLTWH(176, -26, 52, 20),
      null,
    ),
    (
      'landscape side',
      Size(844, 390),
      FakeViewPadding(left: 30),
      Rect.fromLTWH(4, 104, 20, 64),
      null,
    ),
    (
      'unfolded with a right cutout',
      Size(638, 719),
      FakeViewPadding(top: 30),
      Rect.fromLTWH(588, 4, 24, 14),
      319.0,
    ),
    ('638 dp unfolded', Size(638, 719), FakeViewPadding(), null, 319.0),
    ('710 dp unfolded', Size(710, 800), FakeViewPadding(), null, 355.0),
    (
      'wide with a narrow flat-fold pane',
      Size(900, 760),
      FakeViewPadding(),
      null,
      260.0,
    ),
  ]) {
    testWidgets('Space display features preserve the full feed in $name', (
      WidgetTester tester,
    ) async {
      final FakeSpaceGateway gateway = shellGateway();
      final Finder page = find.byKey(SpacePage.pageKey);
      final Finder feed = find.byKey(SpacePage.feedListKey);
      final Finder card = find.byKey(const Key('space-post-post-1'));

      Future<void> openSpace(List<DisplayFeature> features) async {
        await pumpHome(
          tester,
          gateway: gateway,
          size: size,
          padding: padding,
          features: features,
        );
        await tester.tap(find.byKey(HomeView.navSpaceKey));
        await tester.pumpAndSettle();
      }

      await openSpace(const <DisplayFeature>[]);
      final (Rect, Rect, Rect) normal = (
        tester.getRect(page),
        tester.getRect(feed),
        tester.getRect(card),
      );

      await openSpace(<DisplayFeature>[
        if (foldX != null)
          DisplayFeature(
            bounds: Rect.fromLTWH(foldX, 0, 0, size.height),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureFlat,
          ),
        if (cutout != null)
          DisplayFeature(
            bounds: cutout,
            type: DisplayFeatureType.cutout,
            state: DisplayFeatureState.unknown,
          ),
      ]);
      final BuildContext context = tester.element(page);
      expect(MediaQuery.paddingOf(context), EdgeInsets.zero);
      if (cutout != null) {
        final DisplayFeature feature = MediaQuery.displayFeaturesOf(context)
            .last;
        expect(feature.type, DisplayFeatureType.cutout);
        expect(feature.bounds.top, cutout.top);
      }
      final SpaceLayout layout = SpaceLayout.of(context);
      expect(
        (
          layout.singleFoldPane,
          layout.masterDetail,
          layout.verticalHingeX,
          layout.horizontalHingeY,
          tester.getRect(page),
          tester.getRect(feed),
          tester.getRect(card),
        ),
        (false, false, null, null, normal.$1, normal.$2, normal.$3),
        reason: 'Space must keep the ordinary SafeArea layout',
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('resizing phone/PC/fold keeps the open detail and its input', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(tester, gateway: gateway, size: spaceWide);
    await tester.tap(find.byKey(HomeView.navSpaceKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('space-post-body-post-1')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('space-detail-input')),
      '还没发出去',
    );
    await tester.pump();

    await pumpHome(tester, gateway: gateway, size: spacePhone, remount: false);
    expect(find.byKey(HomeView.bottomNavKey), findsOneWidget);
    expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('space-detail-input')))
          .controller!
          .text,
      '还没发出去',
    );
    expect(find.text('外壳里的说说'), findsWidgets);

    await pumpHome(
      tester,
      gateway: gateway,
      size: spaceFold,
      features: <DisplayFeature>[verticalHinge(512, 768)],
      remount: false,
    );
    expect(find.byKey(HomeView.bottomNavKey), findsNothing);
    expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('space-detail-input')))
          .controller!
          .text,
      '还没发出去',
    );
  });

  testWidgets('wide screen uses the narrow rail, not the phone bar', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(tester, gateway: gateway, size: spaceWide);
    expect(find.byKey(HomeView.bottomNavKey), findsNothing);
    expect(find.byKey(HomeView.navChatKey), findsOneWidget);
    expect(find.byKey(HomeView.navSpaceKey), findsOneWidget);
    expect(find.byKey(HomeView.railAvatarKey), findsOneWidget);

    await tester.tap(find.byKey(HomeView.navSpaceKey));
    await tester.pumpAndSettle();
    expect(find.byKey(SpacePage.pageKey), findsOneWidget);
  });

  testWidgets('wide shell keeps the rail profile entry, not a header avatar', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(tester, gateway: gateway, size: spaceWide);

    // The rail owns the profile entry on wide layouts, so the message header
    // keeps its brand badge and does not duplicate the avatar.
    expect(find.byKey(HomeView.railAvatarKey), findsOneWidget);
    expect(find.byKey(HomeView.avatarEntryKey), findsNothing);
  });

  testWidgets('phone puts the profile entry in the message header, no rail', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(tester, gateway: gateway);

    expect(find.byKey(HomeView.railAvatarKey), findsNothing);
    expect(find.byKey(HomeView.avatarEntryKey), findsOneWidget);
    // The avatar and account share the toolbar.
    final Rect avatar = tester.getRect(find.byKey(HomeView.avatarEntryKey));
    final Rect account = tester.getRect(find.text(spaceSelfAccount));
    expect(
      (avatar.center.dy - account.center.dy).abs(),
      lessThan(2),
      reason: 'avatar shares the header row with the account on the right',
    );
    expect(avatar.left, lessThan(account.left));
  });

  const List<ChatUser> filterUsers = <ChatUser>[
    ChatUser(
      account: '10000002',
      username: 'bob',
      avatarUrl: '',
      avatarVersion: 'v1',
      presence: Presence.online,
    ),
    ChatUser(
      account: '10000003',
      username: 'carol',
      avatarUrl: '',
      avatarVersion: 'v1',
      presence: Presence.offline,
    ),
  ];

  testWidgets(
    'wide message page exposes the filter and manual off restores the list',
    (WidgetTester tester) async {
      final FakeSpaceGateway gateway = shellGateway();
      await pumpHome(
        tester,
        gateway: gateway,
        size: spaceWide,
        users: filterUsers,
      );
      expect(find.byKey(HomeView.railAvatarKey), findsOneWidget);
      final Finder toggle = find.byKey(UsersListView.onlineOnlyKey);
      expect(toggle, findsOneWidget);
      expect(find.text('只看在线'), findsOneWidget);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey('10000002')), findsOneWidget);
      expect(find.byKey(UsersListView.rowKey('10000003')), findsNothing);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey('10000003')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a phone filter stays on across the wide shell and manual off restores',
    (WidgetTester tester) async {
      final FakeSpaceGateway gateway = shellGateway();
      await pumpHome(tester, gateway: gateway, users: filterUsers);
      final Finder toggle = find.byKey(UsersListView.onlineOnlyKey);
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey('10000003')), findsNothing);

      await pumpHome(
        tester,
        gateway: gateway,
        users: filterUsers,
        size: spaceWide,
        remount: false,
      );
      expect(find.byKey(HomeView.railAvatarKey), findsOneWidget);
      expect(toggle, findsOneWidget);
      expect(tester.widget<Switch>(toggle).value, isTrue);
      expect(find.byKey(UsersListView.rowKey('10000002')), findsOneWidget);
      expect(find.byKey(UsersListView.rowKey('10000003')), findsNothing);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(UsersListView.rowKey('10000003')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('folded message page exposes the filter and filters the list', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(
      tester,
      gateway: gateway,
      size: spaceFold,
      features: <DisplayFeature>[verticalHinge(512, 768)],
      users: filterUsers,
    );
    final Finder toggle = find.byKey(UsersListView.onlineOnlyKey);
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(UsersListView.rowKey('10000002')), findsOneWidget);
    expect(find.byKey(UsersListView.rowKey('10000003')), findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.byKey(UsersListView.rowKey('10000003')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // The rail appears when the shell decides the window is wide. The filter must
  // stay on across that layout change; only a manual toggle restores offline
  // peers.
  for (final double width in <double>[720, 811, 812]) {
    testWidgets(
      'resizing to the rail layout at ${width.toInt()}px keeps the filter on '
      'and manual off restores the offline peer',
      (WidgetTester tester) async {
        final FakeSpaceGateway gateway = shellGateway();
        const ChatUser offline = ChatUser(
          account: '10000003',
          username: 'carol',
          avatarUrl: '',
          avatarVersion: 'v1',
          presence: Presence.offline,
        );
        await pumpHome(
          tester,
          gateway: gateway,
          size: const Size(719, 900),
          users: <ChatUser>[offline],
        );
        final Finder toggle = find.byKey(UsersListView.onlineOnlyKey);
        final Finder peer = find.byKey(UsersListView.rowKey(offline.account));
        expect(peer, findsOneWidget);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(peer, findsNothing);

        tester.view.physicalSize = Size(width, 900);
        await tester.pumpAndSettle();
        expect(find.byKey(HomeView.railAvatarKey), findsOneWidget);
        expect(toggle, findsOneWidget);
        expect(tester.widget<Switch>(toggle).value, isTrue);
        expect(peer, findsNothing);

        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(peer, findsOneWidget);
        expect(find.text('只看在线'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('wide detail covers its source and restores the single feed', (
    WidgetTester tester,
  ) async {
    await _verifyDetailRail(
      tester,
      size: spaceWide,
      railWidth: HomeRailFrame.expandedWidth,
      articleLeft: 236,
      articleWidth: 640,
      discussionWidth: 400,
    );
    expect(find.byKey(SpaceDetailView.detailKey), findsNothing);
    expect(find.byKey(SpacePage.feedListKey), findsOneWidget);
  });

  for (final viewport in [
    (
      name: 'phone',
      size: spacePhone,
      features: <DisplayFeature>[],
      photoTail: false,
    ),
    (
      name: 'unfolded',
      size: spaceFold,
      features: [verticalHinge(512, 768)],
      photoTail: false,
    ),
    (
      name: 'desktop',
      size: spaceWide,
      features: <DisplayFeature>[],
      photoTail: false,
    ),
    (
      name: 'desktop at the end of a photo-heavy feed',
      size: spaceWide,
      features: <DisplayFeature>[],
      photoTail: true,
    ),
  ]) {
    testWidgets('${viewport.name} Space returns to the fifth feed post', (
      WidgetTester tester,
    ) async {
      final FakeSpaceGateway gateway = FakeSpaceGateway();
      final SpaceAuthor author = spaceAuthor(
        account: spacePeerAccount,
        username: '山坡来信',
      );
      final List<SpacePost> posts = List<SpacePost>.generate(
        viewport.photoTail ? 5 : 12,
        (int index) {
          final int i = index + 1;
          final int imageCount = viewport.photoTail
              ? 9
              : (i == 1 || i == 5 ? 2 : 0);
          return spacePost(
            postId: 'post-$i',
            author: author,
            text: !viewport.photoTail && i == 3
                ? '书店楼梯拐角的旧书。' * 20
                : '第 $i 条说说',
            images: <SpaceImage>[
              for (int n = 0; n < imageCount; n++)
                spaceImage(imageId: 'photo-$i-$n'),
            ],
          );
        },
      );
      for (final SpacePost post in posts) {
        gateway.posts[post.postId] = post;
      }
      gateway.postPages[''] = spacePagePost(posts);
      await pumpHome(
        tester,
        gateway: gateway,
        size: viewport.size,
        features: viewport.features,
      );
      await tester.tap(
        viewport.size == spacePhone
            ? find.text('BB空间')
            : find.byKey(HomeView.navSpaceKey),
      );
      await tester.pumpAndSettle();

      final Finder feed = find.byKey(SpacePage.feedListKey);
      final Finder scrollable = find.descendant(
        of: feed,
        matching: find.byType(Scrollable),
      );
      final Finder card = find.byKey(const Key('space-post-post-5'));
      final Finder detailEntry = find.byKey(
        viewport.photoTail
            ? const Key('space-post-comment-post-5')
            : const Key('space-post-body-post-5'),
      );
      final Finder authorLink = find.byKey(
        const Key('space-post-author-post-5'),
      );
      double offset() => tester.widget<ListView>(feed).controller!.offset;

      await tester.scrollUntilVisible(card, 220, scrollable: scrollable.first);
      if (viewport.photoTail) {
        // Verify the lower scroll boundary as well as a mid-list return.
        await tester.drag(feed, const Offset(0, -2000));
      } else {
        await Scrollable.ensureVisible(tester.element(card), alignment: 0.15);
      }
      await tester.pumpAndSettle();
      final double initialOffset = offset();
      final double initialTop = tester.getTopLeft(card).dy;
      expect(initialOffset, greaterThan(0));
      expect(detailEntry.hitTestable(), findsOneWidget);

      await tester.tap(detailEntry);
      await tester.pumpAndSettle();
      expect(find.byKey(SpaceDetailView.detailKey), findsOneWidget);
      expect(gateway.getPostCalls.last.postId, 'post-5');
      await tester.tap(find.byKey(SpaceDetailView.closeKey));
      await tester.pumpAndSettle();
      expect(find.byKey(SpaceDetailView.detailKey), findsNothing);
      expect(
        offset(),
        closeTo(initialOffset, 0.5),
        reason: 'after closing detail',
      );
      expect(detailEntry.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(card).dy, closeTo(initialTop, 0.5));

      if (!viewport.photoTail) {
        await tester.tap(authorLink);
        await tester.pumpAndSettle();
        expect(find.byKey(SpaceProfilePage.identityKey), findsOneWidget);
        expect(gateway.profileCalls.last.target, author.account);
        await tester.tap(find.byKey(SpaceProfilePage.backKey));
        await tester.pumpAndSettle();
        expect(find.byKey(SpaceProfilePage.pageKey), findsNothing);
        expect(
          offset(),
          closeTo(initialOffset, 0.5),
          reason: 'after profile back',
        );
        expect(authorLink.hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(card).dy, closeTo(initialTop, 0.5));
      }
    });
  }

  testWidgets('vertical hinge becomes the pane boundary', (
    WidgetTester tester,
  ) async {
    await _verifyDetailRail(
      tester,
      size: spaceFold,
      features: <DisplayFeature>[verticalHinge(512, 768)],
      articleLeft: 72,
      articleWidth: 440,
      discussionWidth: 512,
    );
  });

  testWidgets('wide flat fold becomes the pane boundary', (
    WidgetTester tester,
  ) async {
    await _verifyDetailRail(
      tester,
      size: spaceFold,
      features: const <DisplayFeature>[
        DisplayFeature(
          bounds: Rect.fromLTWH(512, 0, 0, 768),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
      articleLeft: 72,
      articleWidth: 440,
      discussionWidth: 512,
    );
  });

  testWidgets('790 dp unfolded Home keeps the Space detail split', (
    WidgetTester tester,
  ) async {
    await _verifyDetailRail(
      tester,
      size: const Size(790, 880),
      features: const <DisplayFeature>[
        DisplayFeature(
          bounds: Rect.fromLTWH(400, 0, 0, 880),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
      feedWidth: 698,
      articleLeft: 72,
      articleWidth: 328,
      discussionWidth: 390,
    );
  });

  testWidgets('a narrow physical hinge still selects the larger pane', (
    WidgetTester tester,
  ) async {
    await pumpHome(
      tester,
      gateway: shellGateway(),
      features: const <DisplayFeature>[
        DisplayFeature(
          bounds: Rect.fromLTWH(95, 0, 4, 844),
          type: DisplayFeatureType.hinge,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
    );
    await tester.tap(find.byKey(HomeView.navSpaceKey));
    await tester.pumpAndSettle();

    final SpaceLayout layout = SpaceLayout.of(
      tester.element(find.byKey(SpacePage.pageKey)),
    );
    expect(layout.singleFoldPane, isTrue);
    expect(layout.verticalHingeX, isNull);
    final Rect feed = tester.getRect(find.byKey(SpacePage.feedListKey));
    expect(feed.left, 107);
    expect(feed.right, 390);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'the author detail rail navigates through the existing Home shell',
    (WidgetTester tester) async {
      final FakeSpaceGateway gateway = shellGateway();
      gateway.profilePages['$spaceSelfAccount|latest|'] =
          gateway.postPages['']!;
      await pumpHome(tester, gateway: gateway, size: spaceWide);
      final Finder authorHome = find.byKey(SpaceProfilePage.pageKey);
      final Finder detail = find.byKey(SpaceDetailView.detailKey);
      final Finder rail = find.byType(HomeDesktopNavRail);
      final Finder post = find.byKey(const Key('space-post-body-post-1'));

      await tester.tap(find.byKey(HomeView.navSpaceKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('space-post-author-post-1')));
      await tester.pumpAndSettle();
      expect(authorHome, findsOneWidget);
      await tester.tap(post);
      await tester.pumpAndSettle();
      expect(tester.getSize(rail).width, 72);
      await tester.tap(find.byKey(HomeView.navSpaceKey));
      await tester.pumpAndSettle();
      expect(detail, findsOneWidget);

      await tester.tap(find.byKey(HomeView.navChatKey));
      await tester.pumpAndSettle();
      expect(detail, findsNothing);
      expect(authorHome, findsNothing);
      expect(find.text('当前服务器的注册用户都在这里，点一行开始聊天。'), findsNothing);
      expect(find.byKey(HomeView.groupMenuKey), findsOneWidget);
      expect(tester.getSize(rail).width, HomeRailFrame.expandedWidth);

      await tester.tap(find.byKey(HomeView.railAvatarKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ProfilePanel.homeButtonKey));
      await tester.pumpAndSettle();
      expect(authorHome, findsOneWidget);
      await tester.tap(post);
      await tester.pumpAndSettle();
      expect(detail, findsOneWidget);
      expect(tester.getSize(rail).width, 72);

      await tester.tap(find.byKey(HomeView.navNotificationsKey));
      await tester.pumpAndSettle();
      expect(detail, findsNothing);
      expect(authorHome, findsNothing);
      expect(tester.widget<HomeDesktopNavRail>(rail).selectedIndex, 2);
      expect(tester.getSize(rail).width, HomeRailFrame.expandedWidth);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('DEA-609 horizontal flat crease leaves Space at full height', (
    WidgetTester tester,
  ) async {
    final Finder page = find.byKey(SpacePage.pageKey);
    final Finder feed = find.byKey(SpacePage.feedListKey);
    for (final Size size in <Size>[
      const Size(763, 677),
      const Size(844, 760),
    ]) {
      Future<void> openSpace(List<DisplayFeature> features) async {
        await pumpHome(
          tester,
          gateway: shellGateway(),
          size: size,
          features: features,
        );
        await tester.tap(find.byKey(HomeView.navSpaceKey));
        await tester.pumpAndSettle();
      }

      await openSpace(const <DisplayFeature>[]);
      final Rect fullFeed = tester.getRect(feed);
      await openSpace(<DisplayFeature>[
        DisplayFeature(
          bounds: Rect.fromLTWH(0, size.height / 2, size.width, 0),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ]);
      final SpaceLayout layout = SpaceLayout.of(
        tester.element(page),
        shellWidth: size.width,
      );
      expect(
        layout.horizontalHingeY,
        isNull,
        reason: 'flat crease is passable',
      );
      expect(layout.singleFoldPane, isFalse);
      expect(layout.contentRect.height, size.height);
      expect(tester.getRect(page).top, 0);
      expect(tester.getRect(page).bottom, size.height);
      expect(tester.getRect(feed), fullFeed);
      expect(tester.getRect(feed).bottom, size.height);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('DEA-609 rail marker tracks the border with a left safe inset', (
    WidgetTester tester,
  ) async {
    const Size size = Size(1024, 768);
    final Finder rail = find.byType(HomeDesktopNavRail);
    final Finder mark = find.byKey(HomeRailSpineMark.markKey);
    final Finder chat = find.byKey(HomeView.navChatKey);
    final Finder space = find.byKey(HomeView.navSpaceKey);
    final Finder grip = find.byKey(ChatWorkspace.toggleKey);
    final Finder detail = find.byKey(SpaceDetailView.detailKey);

    void expectMark(Finder selectedItem) {
      final Offset center = tester.getCenter(mark);
      final double right = tester.getRect(rail).right;
      expect(
        center.dx,
        right - 0.5,
        reason: 'mark must bisect the rail border',
      );
      expect(center.dy, tester.getCenter(selectedItem).dy);
    }

    for (final double left in <double>[30, 0]) {
      await pumpHome(
        tester,
        gateway: shellGateway(),
        size: size,
        padding: FakeViewPadding(left: left, top: 12),
        features: <DisplayFeature>[verticalHinge(512, size.height)],
      );
      expect(tester.getSize(rail).width, HomeView.railWidth);
      expectMark(chat);

      await tester.tap(grip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final double cover = tester
          .widget<HomeRailFrame>(find.byType(HomeRailFrame))
          .cover;
      expect(cover, allOf(greaterThan(0), lessThan(0.5)));
      expectMark(chat);
      await tester.pumpAndSettle();
      expect(mark, findsNothing);
      await tester.tap(grip);
      await tester.pumpAndSettle();
      expectMark(chat);

      await tester.tap(space);
      await tester.pumpAndSettle();
      expectMark(space);

      await tester.tap(find.byKey(const Key('space-post-body-post-1')));
      await tester.pumpAndSettle();
      final Rect railRect = tester.getRect(rail);
      expect(railRect.width, HomeRailFrame.spaceDetailWidth);
      expect(tester.getRect(detail).left, greaterThanOrEqualTo(railRect.right));
      expectMark(space);

      final Rect target = tester.getRect(space);
      final Rect icon = tester.getRect(
        find.descendant(of: space, matching: find.byType(HomeSpaceNavIcon)),
      );
      expect(target.left, greaterThanOrEqualTo(railRect.left + left));
      expect(target.right, lessThan(railRect.right));
      expect(target.width, greaterThanOrEqualTo(left == 30 ? 41 : 48));
      expect(icon.center.dx, target.center.dx);
      expect(icon.right, lessThan(tester.getRect(mark).left));

      final Rect chatTarget = tester.getRect(chat);
      await tester.tapAt(Offset(chatTarget.right - 1, chatTarget.center.dy));
      await tester.pumpAndSettle();
      expect(detail, findsNothing);
      expect(tester.getSize(rail).width, HomeView.railWidth);
      expectMark(chat);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('horizontal occlusion confines content to the larger band', (
    WidgetTester tester,
  ) async {
    final FakeSpaceGateway gateway = shellGateway();
    await pumpHome(
      tester,
      gateway: gateway,
      size: const Size(900, 700),
      features: <DisplayFeature>[horizontalHinge(350, 900)],
    );
    await tester.tap(find.byKey(HomeView.navSpaceKey));
    await tester.pumpAndSettle();
    final Rect feed = tester.getRect(find.byKey(SpacePage.feedListKey));
    // The lower band is slightly taller, so all content stays below the hinge.
    expect(feed.top, greaterThanOrEqualTo(350));
  });
}
