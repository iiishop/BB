import 'dart:io';

import 'package:bb_client/app.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/services/auth_api_client.dart';
import 'package:bb_client/services/auth_service.dart';
import 'package:bb_client/services/chat_service.dart' show newOperationId;
import 'package:bb_client/services/profile_api_client.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/services/session_store.dart';
import 'package:bb_client/services/space_api_client.dart';
import 'package:bb_client/services/space_service.dart';
import 'package:bb_client/ui/space/space_avatars.dart';
import 'package:bb_client/ui/space/space_controller.dart';
import 'package:bb_client/ui/space/space_detail_controller.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_follow_store.dart';
import 'package:bb_client/ui/space/space_gateway.dart';
import 'package:bb_client/ui/space/space_layout.dart';
import 'package:bb_client/ui/space/space_lists_view.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:bb_client/ui/space/space_people_sheets.dart';
import 'package:bb_client/ui/space/space_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/live_application_chat.dart';

class _LiveHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..idleTimeout = Duration.zero
        ..findProxy = (_) => 'DIRECT';
}

// The --space-author-ui option of tool/probe_wave2_pair.py starts the two
// isolated servers. This test writes and reads through production clients.
void main() {
  final env = Platform.environment;
  final urlA = env['BB_LIVE_FEDERATION_A_URL'];
  final urlB = env['BB_LIVE_FEDERATION_B_URL'];
  final controlUrl = env['BB_LIVE_SPACE_CONTROL_URL'];
  final account = env['BB_LIVE_FEDERATION_SAME_ACCOUNT'] ?? '10000001';
  final password = env['BB_LIVE_FEDERATION_PASSWORD'] ?? 'SyntheticUser123';
  final source = env['BB_LIVE_SPACE_AUTHOR_SOURCE'] ?? 'alpha.bb.test';

  testWidgets(
    'live Space keeps remote authors across all views after peer disconnects',
    (tester) async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = _LiveHttp();
      addTearDown(() => HttpOverrides.global = previous);
      SpaceServiceGateway gateway(LiveApplicationChat client) =>
          SpaceServiceGateway(
            SpaceService(
              api: SpaceApiClient(baseUri: client.chat.api.baseUri),
              session: client.chat.session,
              chat: client.chat,
            ),
          );

      var now = DateTime.now().toUtc();
      final fixture = (await tester.runAsync(() async {
        final a = await LiveApplicationChat.connect(urlA!, account, password);
        addTearDown(a.close);
        final b = await LiveApplicationChat.connect(
          urlB!,
          account,
          password,
          clock: () => now,
        );
        addTearDown(b.close);
        final sender = gateway(a);
        final receiver = gateway(b);
        final draft = await receiver.service.createDraft(
          operationId: newOperationId('space-author-draft'),
          text: '双服来源回归',
        );
        final posted = await receiver.service.publishDraft(
          draftId: draft.resourceId!,
          operationId: newOperationId('space-author-publish'),
          expectedVersion: draft.resourceVersion!,
        );
        final postId = posted.resourceId!;
        final remote = (await sender.listPosts()).items.singleWhere(
          (post) => post.postId.endsWith('_$postId'),
        );
        Future<String> reply(
          SpaceServiceGateway client,
          String target,
          String text, {
          String? parent,
        }) async => (await client.createComment(
          target,
          text: text,
          operationId: newOperationId('space-author-comment'),
          replyToId: parent,
        )).resourceId!;
        final root = await reply(sender, remote.postId, 'A 服新评论');
        final child = await reply(
          sender,
          remote.postId,
          'A 服新回复',
          parent: root,
        );
        final local = await reply(receiver, postId, 'B 服回复', parent: root);
        final replyToB = await reply(
          sender,
          remote.postId,
          'A 服回复 B 服',
          parent: local,
        );
        await sender.setLike(
          remote.postId,
          liked: true,
          operationId: newOperationId('space-author-like'),
        );

        final remoteBranch = await sender.listComments(
          remote.postId,
          rootId: root,
        );
        final remoteChild = remoteBranch.items.singleWhere(
          (item) => item.commentId == child,
        );
        expect(remoteChild.author.userRef, isNotNull);
        expect(remoteChild.replyToAuthor?.userRef, remoteChild.author.userRef);
        final bAuthor = remoteBranch.items
            .singleWhere((item) => item.commentId == local)
            .author;
        final replyTarget = remoteBranch.items
            .singleWhere((item) => item.commentId == replyToB)
            .replyToAuthor;
        expect(bAuthor.userRef, isNotNull);
        expect(replyTarget?.userRef, bAuthor.userRef);
        expect(replyTarget?.userRef, isNot(remoteChild.author.userRef));
        final baseUri = b.chat.api.baseUri;
        final profile = ProfileService(
          api: ProfileApiClient(baseUri: baseUri),
          auth: AuthService(
            api: AuthApiClient(baseUri: baseUri),
            session: b.chat.session,
            store: SessionStore.atPath('${b.root.path}/session.json'),
          ),
        );
        final feed = (await receiver.listPosts()).items.singleWhere(
          (post) => post.postId == postId,
        );
        final timeline = (await receiver.listProfilePosts(
          targetAccount: account,
          timezoneOffsetMinutes: 0,
        )).items.singleWhere((post) => post.postId == postId);
        final store = SpaceLocalStore(scopeKey: receiver.scopeKey);
        final following = SpaceFollowStore(
          gateway: receiver,
          viewerAccount: account,
        );
        final detail = SpaceDetailController(
          gateway: receiver,
          store: store,
          postId: postId,
          visitId: newOperationId('space-author-visit'),
        );
        final space = SpaceController(
          gateway: receiver,
          store: store,
          followStore: following,
          autoPoll: false,
        );
        addTearDown(space.images.dispose);
        addTearDown(space.dispose);
        addTearDown(detail.dispose);
        addTearDown(following.dispose);
        await detail.load();
        await space.loadNotifications(reset: true);
        final likes = await receiver.listLikes(postId);
        return (
          receiver: receiver,
          profile: profile,
          feed: feed,
          timeline: timeline,
          detail: detail,
          space: space,
          following: following,
          likes: likes,
          postId: postId,
          root: root,
          child: child,
        );
      }))!;

      final avatars = SpaceAvatarStore(profile: fixture.profile);
      addTearDown(avatars.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Future<void> show(Widget widget) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(
              body: SpaceAvatarScope(store: avatars, child: widget),
            ),
          ),
        );
        await tester.pump();
      }

      Future<void> expectSource(Finder row, {int count = 1}) async {
        final badge = find.descendant(of: row, matching: find.text(source));
        for (var i = 0; i < 80 && badge.evaluate().length != count; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(badge, findsNWidgets(count));
        for (var i = 0; i < count; i++) {
          expect(tester.getCenter(badge.at(i)).isFinite, isTrue);
        }
        expect(tester.takeException(), isNull);
      }

      Future<void> checkAllViews() async {
        for (final (feedStyle, post) in [
          (true, fixture.feed),
          (false, fixture.timeline),
        ]) {
          await show(
            SingleChildScrollView(
              child: SpacePostCard(
                post: post,
                loader: fixture.space.images,
                feedStyle: feedStyle,
                onOpen: () {},
                onOpenReference: () {},
                onLike: () {},
                onComment: () {},
                onRepost: () {},
                onOpenImage: (_, _) {},
              ),
            ),
          );
          final rootKey = feedStyle
              ? 'space-feed-preview-comment-'
              : 'space-preview-root-';
          final replyKey = feedStyle
              ? 'space-feed-preview-comment-'
              : 'space-preview-reply-';
          await expectSource(find.byKey(Key('$rootKey${fixture.root}')));
          await expectSource(
            find.byKey(Key('$replyKey${fixture.child}')),
            count: 2,
          );
          final author = post.previewComments.single.root.author;
          expect(author.account, '10000000');
          expect(author.toJson()['user_ref'], isNotNull);
          expect(SpaceAuthor.fromJson(author.toJson()).userRef, author.userRef);
        }

        await show(
          Builder(
            builder: (context) => SpaceDetailView(
              controller: fixture.detail,
              images: fixture.space.images,
              downloads: fixture.space.downloads,
              layout: SpaceLayout.of(context),
              followStore: fixture.following,
              onClose: () {},
              onBack: () {},
              onOpenReference: (_) {},
            ),
          ),
        );
        await expectSource(find.byKey(Key('space-comment-${fixture.root}')));
        await expectSource(
          find.byKey(Key('space-comment-${fixture.child}')),
          count: 2,
        );

        await show(
          SpaceLikesSheet(
            gateway: fixture.receiver,
            load: ({cursor}) async => fixture.likes,
          ),
        );
        await expectSource(find.byType(ListTile));

        await show(SpaceNotificationsView(space: fixture.space));
        final notices = fixture.space.notifications.where(
          (notice) => notice.postId == fixture.postId,
        );
        for (final kind in ['like', 'comment', 'reply']) {
          final notice = notices.firstWhere((notice) => notice.kind == kind);
          await expectSource(
            find.byKey(SpaceNotificationsView.rowKey(notice.notificationId)),
          );
        }
      }

      await checkAllViews();
      await tester.pumpWidget(const SizedBox.shrink());
      final chat = fixture.receiver.service.chat;
      final author = fixture.feed.previewComments.single.root.author;
      final ref = author.userRef!;
      expect(chat.knownDirectoryNumber(ref), account);

      await tester.runAsync(() => control(controlUrl!, '/offline'));
      // Expire the short-lived label response to exercise the real stale
      // directory view, while retaining numbers observed in this login.
      now = now.add(const Duration(seconds: 31));
      await checkAllViews();
      await tester.pumpWidget(const SizedBox.shrink());

      await tester.runAsync(() async {
        final resolution = await chat.directorySources(
          account,
          ConversationType.direct,
        );
        expect(resolution.incomplete, isTrue);
        expect(resolution.labels[ref], source);

        // Re-authentication clears session observations. The home server's
        // stale exact-number directory can still recover this collision.
        final user = chat.session.user!;
        final token = chat.session.identity!.token;
        chat.session.establish(token: token, user: user);
        expect(chat.knownDirectoryNumber(ref), isNull);
        expect(
          await fixture.receiver.directoryAuthor(author, fixture.profile),
          (number: account, reference: ref),
        );
      });
    },
    skip: urlA == null || urlB == null || controlUrl == null,
  );
}
