import 'package:bb_client/app.dart';
import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/chat_service.dart';
import 'package:bb_client/services/profile_service.dart';
import 'package:bb_client/services/space_download_log.dart';
import 'package:bb_client/services/space_service.dart';
import 'package:bb_client/ui/chat/directory_name.dart';
import 'package:bb_client/ui/space/profile/space_profile_header.dart';
import 'package:bb_client/ui/space/space_avatars.dart';
import 'package:bb_client/ui/space/space_controller.dart';
import 'package:bb_client/ui/space/space_detail_controller.dart';
import 'package:bb_client/ui/space/space_detail_view.dart';
import 'package:bb_client/ui/space/space_follow_store.dart';
import 'package:bb_client/ui/space/space_gateway.dart';
import 'package:bb_client/ui/space/space_image_viewer.dart';
import 'package:bb_client/ui/space/space_layout.dart';
import 'package:bb_client/ui/space/space_lists_view.dart';
import 'package:bb_client/ui/space/space_local_store.dart';
import 'package:bb_client/ui/space/space_people_sheets.dart';
import 'package:bb_client/ui/space/space_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_space_gateway.dart';
import 'support/space_fixtures.dart';

final _home = FederationRef.fromJson({
  'instance_id': 'a' * 64,
  'user_id': 'c' * 32,
});
final _peer = FederationRef.fromJson({
  'instance_id': 'b' * 64,
  'user_id': 'd' * 32,
});
const _number = '12345678';
final _local = spaceAuthor(account: _number, username: '小林');
final _otherLocal = spaceAuthor(account: '12345679', username: '小海');
final _remote = spaceAuthor(
  account: spaceFederatedKey(_peer.instanceId, _peer.id),
  username: '小海',
);
final _legacyRemote = spaceAuthor(account: '10000000', username: '邻服朋友');

class _Directory extends Fake implements ChatService {
  _Directory(this.collision);

  final bool collision;

  @override
  Future<DirectoryResolution> directorySources(
    String number,
    ConversationType type,
  ) async {
    expect(number, anyOf(_local.account, _otherLocal.account));
    expect(type, ConversationType.direct);
    return DirectoryResolution(
      collision ? {_home: '青柠服', _peer: '海盐服'} : {},
      incomplete: collision,
    );
  }
}

class _Service extends Fake implements SpaceService {
  _Service(bool collision) : chat = _Directory(collision);

  @override
  final ChatService chat;
}

class _Profile extends Fake implements ProfileService {}

class _Gateway extends SpaceServiceGateway {
  _Gateway({bool collision = true}) : super(_Service(collision));

  @override
  String get scopeKey => 'space-source-test';

  @override
  Future<({String number, FederationRef reference})?> directoryAuthor(
    SpaceAuthor author,
    ProfileService profile,
  ) async {
    if (author.account == _legacyRemote.account && author.userRef == null) {
      return null;
    }
    return author.account == _remote.account || author.userRef == _peer
        ? (number: _number, reference: _peer)
        : (number: author.account, reference: _home);
  }
}

class _Loader extends Fake implements SpaceImageLoader {
  _Loader(this.gateway);

  @override
  final SpaceGateway gateway;
}

final _root = spaceComment(commentId: 'root', author: _local);
final _reply = spaceComment(
  commentId: 'reply',
  rootId: _root.commentId,
  replyToId: _root.commentId,
  replyToAuthor: _local,
  author: _otherLocal,
);

Future<void> _mount(
  WidgetTester tester,
  Widget body, {
  double width = 390,
  double scale = 1,
}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final avatars = SpaceAvatarStore(profile: _Profile());
  addTearDown(avatars.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: SpaceAvatarScope(store: avatars, child: body),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void _expectInline(
  WidgetTester tester,
  Finder row,
  String author,
  String source,
) {
  final name = find.descendant(of: row, matching: find.text(author));
  final badge = find.descendant(
    of: find.ancestor(of: name, matching: find.byType(DirectoryName)),
    matching: find.text(source),
  );
  expect(name, findsOneWidget);
  expect(badge, findsOneWidget);
  expect(tester.getCenter(badge).dy, closeTo(tester.getCenter(name).dy, 1));
  expect(
    tester.getTopLeft(badge).dx,
    greaterThanOrEqualTo(tester.getTopRight(name).dx),
  );
  expect(
    tester.getTopRight(badge).dx,
    lessThanOrEqualTo(tester.getTopRight(row).dx),
  );
}

void main() {
  for (final feed in [true, false]) {
    for (final collision in [true, false]) {
      testWidgets(
        'post and comment preview sources, feed=$feed collision=$collision',
        (tester) async {
          final deleted = spaceComment(
            commentId: 'deleted',
            author: _otherLocal,
            deleted: true,
            text: null,
          );
          final post = spacePost(
            author: _local,
            commentCount: 2,
            rootCount: 2,
            previewComments: [
              spaceBranch(root: _root, replies: [_reply]),
              spaceBranch(root: deleted),
            ],
          );
          await _mount(
            tester,
            SingleChildScrollView(
              child: SpacePostCard(
                post: post,
                loader: _Loader(_Gateway(collision: collision)),
                feedStyle: feed,
                onOpen: () {},
                onOpenReference: () {},
                onLike: () {},
                onComment: () {},
                onRepost: () {},
                onOpenImage: (_, _) {},
              ),
            ),
            width: 320,
            scale: 2,
          );
          final rootRow = find.byKey(
            Key(
              feed
                  ? 'space-feed-preview-comment-root'
                  : 'space-preview-root-root',
            ),
          );
          final replyRow = find.byKey(
            Key(
              feed
                  ? 'space-feed-preview-comment-reply'
                  : 'space-preview-reply-reply',
            ),
          );
          expect(rootRow, findsOneWidget);
          expect(find.text('青柠服'), collision ? findsNWidgets(4) : findsNothing);
          expect(find.text('海盐服'), findsNothing);
          if (collision) {
            _expectInline(tester, rootRow, _local.username, '青柠服');
            _expectInline(tester, replyRow, _otherLocal.username, '青柠服');
            _expectInline(tester, replyRow, _local.username, '青柠服');
          }
          final deletedRow = find.byKey(
            const Key('space-preview-root-deleted'),
          );
          expect(deletedRow, feed ? findsNothing : findsOneWidget);
          expect(find.text('该评论已删除'), feed ? findsNothing : findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final withGateway in [true, false]) {
    testWidgets(
      'detail reply renders the author and target, gateway=$withGateway',
      (tester) async {
        final gateway = FakeSpaceGateway();
        final store = SpaceLocalStore(scopeKey: gateway.scopeKey);
        final follow = SpaceFollowStore(
          gateway: gateway,
          viewerAccount: gateway.account,
        );
        final detail =
            SpaceDetailController(
                gateway: gateway,
                store: store,
                postId: 'post-1',
                visitId: 'visit-1',
              )
              ..phase = SpacePhase.ready
              ..post = spacePost(author: _local, commentCount: 2, rootCount: 1)
              ..roots.add(_root)
              ..replies[_root.commentId] = [_reply];
        addTearDown(detail.dispose);
        addTearDown(follow.dispose);
        await _mount(
          tester,
          Builder(
            builder: (context) => SpaceDetailView(
              controller: detail,
              images: _Loader(withGateway ? _Gateway() : gateway),
              downloads: SpaceDownloadLog(scopeKey: gateway.scopeKey),
              layout: SpaceLayout.of(context),
              followStore: follow,
              onClose: () {},
              onBack: () {},
              onOpenReference: (_) {},
            ),
          ),
        );
        final row = find.byKey(const Key('space-comment-reply'));
        expect(row, findsOneWidget);
        if (withGateway) {
          _expectInline(tester, row, _otherLocal.username, '青柠服');
          _expectInline(tester, row, _local.username, '青柠服');
        } else {
          expect(find.textContaining('小海 回复 小林'), findsOneWidget);
          expect(find.text('海盐服'), findsNothing);
        }
        await tester.tap(find.byKey(const Key('space-comment-reply-reply')));
        await tester.pumpAndSettle();
        final chip = find.byKey(SpaceDetailView.replyChipKey);
        expect(chip, findsOneWidget);
        if (withGateway) {
          _expectInline(tester, chip, _otherLocal.username, '青柠服');
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'profile, people sheets and notification actors share collision badges',
    (tester) async {
      final gateway = _Gateway();
      final store = SpaceLocalStore(scopeKey: gateway.scopeKey);
      final space =
          SpaceController(
              gateway: gateway,
              store: store,
              images: _Loader(gateway),
              autoPoll: false,
            )
            ..notificationsPhase = SpacePhase.ready
            ..notifications.add(
              spaceNotification(
                notificationId: 'likes',
                kind: 'like',
                actors: [_local, _legacyRemote],
                actorCount: 2,
              ),
            );
      addTearDown(space.dispose);
      const identityKey = Key('profile-identity');
      await _mount(
        tester,
        Column(
          children: [
            SpaceProfileHeader(
              cover: null,
              expandedCoverHeight: 80,
              timelineWidth: 320,
              timelineInset: 0,
              collapsed: true,
              author: _remote,
              signature: '',
              back: const SizedBox.shrink(),
              identityKey: identityKey,
              gateway: gateway,
            ),
            Expanded(child: SpaceNotificationsView(space: space)),
          ],
        ),
        width: 320,
      );
      expect(find.byKey(identityKey), findsOneWidget);
      expect(find.text('青柠服'), findsOneWidget);
      final row = find.byKey(SpaceNotificationsView.rowKey('likes'));
      _expectInline(tester, row, _local.username, '青柠服');
      expect(find.text(_legacyRemote.username), findsOneWidget);
      expect(find.text('海盐服'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _mount(
        tester,
        SpaceLikesSheet(
          gateway: gateway,
          load: ({cursor}) async => spacePageAuthor([_otherLocal]),
        ),
      );
      _expectInline(tester, find.byType(ListTile), _otherLocal.username, '青柠服');

      await _mount(
        tester,
        SpaceVisitorsSheet(
          gateway: gateway,
          postId: 'post-1',
          load: ({cursor}) async =>
              spacePageVisitor([spaceVisitor(author: _local)]),
        ),
      );
      _expectInline(tester, find.byType(ListTile), _local.username, '青柠服');
      expect(tester.takeException(), isNull);
    },
  );
}
